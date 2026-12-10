/**
 * lineTick — 10 分ごとの定時の処理（段3-0。2026-12-09。骨組み）
 *
 *  - Cloud Scheduler の仕事は 1 つだけ（index.ts の onSchedule。Asia/Tokyo）。
 *    送る時刻は事業所の設定（lineAutomation）から毎回読むので、時刻を変えても仕事を作り直さない。
 *  - 本体 [runLineTick] は now を引数で受ける（検証では時刻を進めて呼ぶ）。
 *  - 送るものは [TickJobProvider] として足す。段3-C で当日の確認（dayConfirm.ts の
 *    dayConfirmProvider。index.ts で渡す）。週の依頼は次の段（3-A）。
 *  - 二重送信の防止: 送る前に「送る回の印」（facilities/{f}/lineSendMarks/{回}）を create で作り、
 *    作れたときだけ送る（[reserveSendMark]）。10 分ごとの処理が重なっても、同じ回は 1 度だけ。
 */
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {FACILITY_LINE_COLLECTIONS, SETTINGS_DOC, facilityCol} from './config';
import {
  sanitizeLineAutomation,
  type LineAutomationSettings,
  type WeeklyTime,
} from './line/automationSettings';
import {listFacilityIds} from './line/contacts';
import {weekKeyOf} from './slotSchedule';

const JST_OFFSET_MS = 9 * 3600 * 1000;
const DAY_MS = 24 * 3600 * 1000;

/** 日本時間の日付・曜日（1=月〜7=日）・0 時からの分 */
export function jstParts(now: Date): {dateKey: string; weekday: number; minutes: number} {
  const j = new Date(now.getTime() + JST_OFFSET_MS);
  const dateKey =
    `${j.getUTCFullYear()}-${String(j.getUTCMonth() + 1).padStart(2, '0')}-` +
    `${String(j.getUTCDate()).padStart(2, '0')}`;
  return {
    dateKey,
    weekday: ((j.getUTCDay() + 6) % 7) + 1,
    minutes: j.getUTCHours() * 60 + j.getUTCMinutes(),
  };
}

/** "HH:mm" → 分 */
export const minutesOf = (hm: string): number => {
  const [h, m] = hm.split(':').map((s) => parseInt(s, 10));
  return h * 60 + m;
};

/**
 * now を含む週（月〜日。日本時間）の、その曜日・時刻の時点と週のキー。
 */
export function weeklyOccurrence(
  wt: WeeklyTime,
  now: Date
): {at: Date; weekKey: string} {
  const {dateKey, weekday} = jstParts(now);
  const [y, mo, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  // 日本時間の今日の 0 時（UTC で表す）
  const todayStart = Date.UTC(y, mo - 1, d) - JST_OFFSET_MS;
  const at = new Date(
    todayStart + (wt.weekday - weekday) * DAY_MS + minutesOf(wt.time) * 60000
  );
  const weekKey = weekKeyOf(jstParts(at).dateKey) ?? dateKey;
  return {at, weekKey};
}

/**
 * 曜日・時刻の送る時刻を過ぎていて、遅れが catchUpMinutes 以内なら、その回（週のキー）を返す。
 * 定時の処理が止まっていた間の回を、何日も遅れて送らないため。
 */
export function dueWeekly(
  wt: WeeklyTime,
  now: Date,
  catchUpMinutes = 180
): string | null {
  const {at, weekKey} = weeklyOccurrence(wt, now);
  const late = now.getTime() - at.getTime();
  return late >= 0 && late <= catchUpMinutes * 60000 ? weekKey : null;
}

/** 送る回の印の文書（facilities/{f}/lineSendMarks/{markId}） */
const markRef = (db: Firestore, facilityId: string, markId: string) =>
  db.collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineSendMarks)).doc(markId);

const MARK_ID_RE = /^[0-9A-Za-z_-]{1,120}$/;

/**
 * 送る回の印を先に作る。作れたら true（この回を送ってよい）。既にあれば false（送らない）。
 */
export async function reserveSendMark(
  db: Firestore,
  p: {facilityId: string; markId: string; kind: string; now: Date}
): Promise<boolean> {
  if (!MARK_ID_RE.test(p.markId)) throw new Error(`markId が不正です: ${p.markId}`);
  try {
    await markRef(db, p.facilityId, p.markId).create({
      markId: p.markId,
      kind: p.kind,
      status: 'reserved',
      reservedAt: p.now,
    });
    return true;
  } catch (e) {
    const code = (e as {code?: unknown}).code;
    if (code === 6 || code === 'already-exists' || /ALREADY_EXISTS/.test(String(e))) {
      return false;
    }
    throw e;
  }
}

/** 送り終えた回の印に結果を書く */
export async function finishSendMark(
  db: Firestore,
  p: {facilityId: string; markId: string; now: Date; sent: number; stopped: number}
): Promise<void> {
  await markRef(db, p.facilityId, p.markId).set(
    {status: 'done', finishedAt: p.now, sent: p.sent, stopped: p.stopped},
    {merge: true}
  );
}

/** 送る仕事 1 件 */
export interface TickJob {
  /**
   * 送る回の印（例: 2026-W50_weeklyRequest）。null は印を作らずに毎回動かす仕事
   * （当日の確認の再送のように、記録の状態を transaction で書き換えてから送るもの）
   */
  markId: string | null;
  kind: string;
  /** 送る。送った数・止めた数を返す */
  run: () => Promise<{sent: number; stopped: number}>;
}

/** 事業所の設定と now から、今送る仕事を挙げる */
export type TickJobProvider = (
  db: Firestore,
  facilityId: string,
  settings: LineAutomationSettings,
  now: Date
) => Promise<TickJob[]>;

/** 既定の仕事は無い（当日の確認は index.ts で dayConfirmProvider を渡す。3-A で週の依頼を足す） */
export const TICK_JOB_PROVIDERS: TickJobProvider[] = [];

export interface TickFacilityResult {
  facilityId: string;
  enabled: boolean;
  due: number;
  ran: number;
  skippedByMark: number;
}

export interface TickResult {
  at: Date;
  facilities: TickFacilityResult[];
}

/** 10 分ごとの処理の本体 */
export async function runLineTick(
  db: Firestore,
  now: Date,
  providers: TickJobProvider[] = TICK_JOB_PROVIDERS
): Promise<TickResult> {
  const out: TickFacilityResult[] = [];
  for (const facilityId of await listFacilityIds(db)) {
    const [col, id] = (() => {
      const p = SETTINGS_DOC(facilityId);
      const i = p.lastIndexOf('/');
      return [p.slice(0, i), p.slice(i + 1)];
    })();
    const s = await db.collection(col).doc(id).get();
    const settings = sanitizeLineAutomation(
      ((s.exists ? s.data() : {}) as Record<string, unknown>).lineAutomation
    );
    const r: TickFacilityResult = {
      facilityId,
      enabled: settings.enabled,
      due: 0,
      ran: 0,
      skippedByMark: 0,
    };
    if (settings.enabled) {
      for (const provider of providers) {
        const jobs = await provider(db, facilityId, settings, now);
        r.due += jobs.length;
        for (const job of jobs) {
          if (
            job.markId !== null &&
            !(await reserveSendMark(db, {facilityId, markId: job.markId, kind: job.kind, now}))
          ) {
            r.skippedByMark++;
            continue;
          }
          try {
            const res = await job.run();
            if (job.markId !== null) {
              await finishSendMark(db, {facilityId, markId: job.markId, now, ...res});
            }
            r.ran++;
          } catch (e) {
            logger.error('[lineTick] job failed', {
              facilityId,
              markId: job.markId,
              error: e instanceof Error ? e.message : String(e),
            });
          }
        }
      }
    }
    out.push(r);
  }
  logger.info('[lineTick] done', {
    facilities: out.length,
    due: out.reduce((a, b) => a + b.due, 0),
    ran: out.reduce((a, b) => a + b.ran, 0),
  });
  return {at: now, facilities: out};
}
