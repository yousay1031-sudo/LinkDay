/**
 * 月の通数・送った記録・push の送り方（段3-0。2026-12-09）
 *
 *  - facilities/{f}/lineUsage/{YYYY-MM}: その月（日本時間）に push した数。
 *    上限（設定の monthlyLimit。既定 4,500）を超える push は送らずに止め、stoppedAt を書く
 *    （アプリはこれを見て職員に知らせる）。reply（応答）は通数に数えられないので数えない。
 *    送れなかった push（LINE が 2xx 以外を返した）は数を戻す（LINE も数えない）。
 *    ※ 1 つの LINE チャネルを 1 つの事業所で使う前提で、事業所ごとに数える。
 *  - facilities/{f}/lineMessageLog/{自動}: 送ったものと返事の記録。連絡先は伏せた印（contactId）だけ。
 *    生の LINE の ID・文面・トークンは書かない。
 */
import * as logger from 'firebase-functions/logger';
import type {Firestore, Transaction} from 'firebase-admin/firestore';

import {
  FACILITY_LINE_COLLECTIONS,
  SETTINGS_DOC,
  facilityCol,
} from '../config';
import {sanitizeLineAutomation} from './automationSettings';
import {lineApi, maskUserId, type PushResult} from './client';

const JST_OFFSET_MS = 9 * 3600 * 1000;

/** 日本時間の月（"YYYY-MM"） */
export function monthKeyJst(now: Date): string {
  const j = new Date(now.getTime() + JST_OFFSET_MS);
  return `${j.getUTCFullYear()}-${String(j.getUTCMonth() + 1).padStart(2, '0')}`;
}

const usageRef = (db: Firestore, f: string, now: Date) =>
  db.collection(facilityCol(f, FACILITY_LINE_COLLECTIONS.lineUsage)).doc(monthKeyJst(now));

/** 設定の月の上限（丸めた値） */
export async function readMonthlyLimit(db: Firestore, facilityId: string): Promise<number> {
  const [col, id] = splitDoc(SETTINGS_DOC(facilityId));
  const s = await db.collection(col).doc(id).get();
  const d = (s.exists ? s.data() : {}) as Record<string, unknown>;
  return sanitizeLineAutomation(d.lineAutomation).monthlyLimit;
}

function splitDoc(path: string): [string, string] {
  const i = path.lastIndexOf('/');
  return [path.slice(0, i), path.slice(i + 1)];
}

export interface QuotaResult {
  ok: boolean;
  count: number;
  limit: number;
}

/**
 * n 通ぶんを先に数える。上限を超えるなら数えずに止めた印を書き、ok=false。
 */
export async function reserveLineQuota(
  db: Firestore,
  p: {facilityId: string; n: number; now: Date; limit: number}
): Promise<QuotaResult> {
  const ref = usageRef(db, p.facilityId, p.now);
  return db.runTransaction(async (tx: Transaction) => {
    const s = await tx.get(ref);
    const d = (s.exists ? s.data() : {}) as Record<string, unknown>;
    const count = typeof d.count === 'number' ? d.count : 0;
    if (count + p.n > p.limit) {
      tx.set(ref, {
        ...d,
        month: monthKeyJst(p.now),
        count,
        limit: p.limit,
        stoppedAt: p.now,
        stoppedCount: (typeof d.stoppedCount === 'number' ? d.stoppedCount : 0) + p.n,
        updatedAt: p.now,
      });
      return {ok: false, count, limit: p.limit};
    }
    tx.set(ref, {
      ...d,
      month: monthKeyJst(p.now),
      count: count + p.n,
      limit: p.limit,
      updatedAt: p.now,
    });
    return {ok: true, count: count + p.n, limit: p.limit};
  });
}

/** 送れなかった push の数を戻す */
export async function releaseLineQuota(
  db: Firestore,
  p: {facilityId: string; n: number; now: Date}
): Promise<void> {
  const ref = usageRef(db, p.facilityId, p.now);
  await db.runTransaction(async (tx: Transaction) => {
    const s = await tx.get(ref);
    if (!s.exists) return;
    const d = s.data() as Record<string, unknown>;
    const count = typeof d.count === 'number' ? d.count : 0;
    tx.set(ref, {...d, count: Math.max(0, count - p.n), updatedAt: p.now});
  });
}

/** 記録の種類 */
export type LineLogKind =
  | 'vacancy' // 空き枠のお知らせ
  | 'claimed' // 応募が確定した人への取り消しボタン
  | 'filled' // 「埋まりました」
  | 'admin' // 管理者への知らせ
  | 'postback' // 保護者がボタンを押した（返事）
  | 'link' // 連携した
  | 'unlink' // 連携を外した
  | 'follow'
  | 'unfollow'
  | 'tick' // 定時の処理（送るものがあったか）
  | 'dayConfirm' // 段3-C: 当日の確認（push）
  | 'dayConfirmResend' // 段3-C: 当日の確認の再送（push）
  | 'dayConfirmAnswer' // 段3-C: 当日の確認への返事（はい・いいえ・中止）
  | 'weeklyRequest' // 段3-A: 週の依頼（push）
  | 'weeklyReminder' // 段3-A: 週の依頼の再送（push。定時）
  | 'weeklyResend' // 段3-A: 職員が一覧から手で送り直した（push）
  | 'weeklySubmit' // 段3-A: 保護者が入力ページから出した
  | 'weeklyResult'; // 段3-B: 承認の結果（見送り・直し）の知らせ（push）

export interface LineLogEntry {
  direction: 'out' | 'in' | 'system';
  kind: LineLogKind;
  customerIds: string[];
  contactId: string | null;
  /** sent / failed / stopped_quota / 返事の結果（claimed・released など） */
  status: string;
  httpStatus?: number | null;
  dateKey?: string | null;
  /** 関係する文書（空き枠の ID など） */
  ref?: string | null;
  at: Date;
}

let seq = 0;

/** 記録を 1 件書く（失敗しても本体は止めない） */
export async function writeLineLog(
  db: Firestore,
  facilityId: string | null,
  e: LineLogEntry
): Promise<void> {
  if (facilityId === null) return;
  try {
    seq = (seq + 1) % 100000;
    const id = `${e.at.getTime()}_${String(seq).padStart(5, '0')}_${Math.random()
      .toString(36)
      .slice(2, 8)}`;
    await db
      .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineMessageLog))
      .doc(id)
      .set({
        direction: e.direction,
        kind: e.kind,
        customerIds: e.customerIds,
        contactId: e.contactId,
        status: e.status,
        httpStatus: e.httpStatus ?? null,
        dateKey: e.dateKey ?? null,
        ref: e.ref ?? null,
        at: e.at,
      });
  } catch (err) {
    logger.warn('[lineLog] write failed', {
      kind: e.kind,
      error: err instanceof Error ? err.message : String(err),
    });
  }
}

export interface PushOutcome extends PushResult {
  /** 月の上限で止めた（送っていない） */
  quotaStopped: boolean;
}

/**
 * push を 1 通送る（月の通数を数え、記録を書く）。
 * 事業所が分からない（古い空き枠など）ときは数えず・記録もしない（今までどおり送る）。
 */
export async function pushCounted(
  db: Firestore,
  p: {
    facilityId: string | null;
    accessToken: string;
    lineUserId: string;
    contactId: string | null;
    customerIds: string[];
    kind: LineLogKind;
    /** 文字だけ（text）か、Flex などのメッセージ（message） */
    text?: string;
    message?: unknown;
    now?: Date;
    dateKey?: string | null;
    ref?: string | null;
  }
): Promise<PushOutcome> {
  const now = p.now ?? new Date();
  if (p.facilityId !== null) {
    const limit = await readMonthlyLimit(db, p.facilityId);
    const q = await reserveLineQuota(db, {facilityId: p.facilityId, n: 1, now, limit});
    if (!q.ok) {
      logger.warn('[line] monthly limit reached; push stopped', {
        kind: p.kind,
        count: q.count,
        limit: q.limit,
      });
      await writeLineLog(db, p.facilityId, {
        direction: 'out',
        kind: p.kind,
        customerIds: p.customerIds,
        contactId: p.contactId,
        status: 'stopped_quota',
        at: now,
        dateKey: p.dateKey,
        ref: p.ref,
      });
      return {
        lineUserId: p.lineUserId,
        ok: false,
        httpStatus: 0,
        error: '月の通数の上限に達したため送りませんでした。',
        quotaStopped: true,
      };
    }
  }
  const api = lineApi();
  const r =
    p.message !== undefined
      ? await api.pushMessage(p.accessToken, p.lineUserId, p.message)
      : await api.pushText(p.accessToken, p.lineUserId, p.text ?? '');
  if (!r.ok && p.facilityId !== null) {
    await releaseLineQuota(db, {facilityId: p.facilityId, n: 1, now});
  }
  await writeLineLog(db, p.facilityId, {
    direction: 'out',
    kind: p.kind,
    customerIds: p.customerIds,
    contactId: p.contactId,
    status: r.ok ? 'sent' : 'failed',
    httpStatus: r.httpStatus,
    at: now,
    dateKey: p.dateKey,
    ref: p.ref,
  });
  if (!r.ok) {
    logger.info('[line] push failed', {
      kind: p.kind,
      lineUserId: maskUserId(p.lineUserId),
      httpStatus: r.httpStatus,
    });
  }
  return {...r, quotaStopped: false};
}
