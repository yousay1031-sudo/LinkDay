/**
 * 週の申請の承認の結果を保護者へ知らせる（段3-B。2026-12-10）
 *
 *  - 承認そのもの（予定への書き込みと、weeklySubmissions の approval の欄）はアプリが職員の担当者の
 *    記録付きで書く（ルールで approval の欄だけを許す）。ここは知らせを送るだけ。
 *  - 送るのは、承認がすべての日で済み（approval.complete）、見送りか直しがある（approval.notify）
 *    ときだけ。すべて申請どおりなら送らない。
 *  - 保護者ごとに 1 通にまとめる（きょうだいは 1 通）。保護者が 2 人なら両方に送る。
 *  - 月の通数に数える。上限で止まったら送らず、resultNotice に stopped を残す（承認はそのまま）。
 *  - 同じ承認（revision と決めた時刻）には 2 度送らない（resultNotice.key）。
 *  - 設定の「自動送信を使う」と「週の依頼を使う」の両方が入っていなければ送らない。
 *  - お迎え先（2026-12-13）: 職員が直してお迎え先を申請と違うものにした日は、その行を足す
 *    （「12/16（水）: お迎え先を「祖父母宅」に直しました（申請: 自宅）」）。
 */
import {HttpsError, type CallableRequest} from 'firebase-functions/v2/https';
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {FACILITY_LINE_COLLECTIONS, facilityCol} from './config';
import {getValidMembership} from './account/membership';
import {sanitizeLineAutomation} from './line/automationSettings';
import {pushCounted} from './line/usage';
import {
  dayLabel,
  linkedContacts,
  pickupLabelOf,
  placesOf,
  submissionId,
  PICKUP_NONE,
  type Child,
  type PickupValue,
  type PlaceOption,
} from './weeklyRequest';

export interface WeeklyNoticeOutput {
  /** 送った通数 */
  sent: number;
  /** 月の上限で送れなかった通数 */
  stopped: number;
  /** 知らせの要らない児童（すべて申請どおり・まだ決めていない日がある・送り済み） */
  notNeeded: number;
  /** 設定が「使わない」で送らなかった */
  disabled: boolean;
  /** LINE とつながっていない児童（送り先が無い） */
  noContact: number;
}

const ID_RE = /^[^/]{1,128}$/;
const WEEK_RE = /^[0-9]{4}-W[0-9]{2}$/;

const str = (v: unknown): string | null => (typeof v === 'string' && v.length > 0 ? v : null);

const millis = (v: unknown): number | null => {
  if (v instanceof Date) return v.getTime();
  const t = v as {toMillis?: () => number} | null;
  return t && typeof t.toMillis === 'function' ? t.toMillis() : null;
};

/** 申請・決めた内容の 1 日の文 */
export function describeUse(d: Record<string, unknown> | null | undefined, pickupKey = 'time'): string {
  if (!d || d.use !== true) return '使わない';
  const type = str(d.typeName);
  const time = str(d[pickupKey]) ?? str(d.time);
  if (type && time && pickupKey === 'pickupTime') return `使う・${type}（お迎え ${time}）`;
  if (type) return `使う・${type}`;
  if (time) return `使う・お迎え ${time}`;
  return '使う';
}

const pickupOf = (v: unknown): PickupValue | null =>
  v === PICKUP_NONE ? PICKUP_NONE : typeof v === 'number' && Number.isInteger(v) && v >= 0 ? v : null;

/** 使う・型・時刻のどれかを直したか */
const contentChanged = (dd: Record<string, unknown>, req: Record<string, unknown> | undefined): boolean =>
  !req ||
  (dd.use === true) !== (req.use === true) ||
  (str(dd.typeId) ?? null) !== (str(req.typeId) ?? null) ||
  (str(dd.time) ?? null) !== (str(req.time) ?? null);

/**
 * 見送り・直しの日の文（申請どおりの日は出さない）。
 * [places] は児童の今の場所（呼び名）。お迎え先の呼び名は、決めた内容の写し → 今の場所 → 「場所N」の順
 */
export function resultLines(sub: Record<string, unknown>, places: PlaceOption[] = []): string[] {
  const approval = (sub.approval ?? {}) as Record<string, unknown>;
  const decided = (approval.days ?? {}) as Record<string, Record<string, unknown>>;
  const req = new Map<string, Record<string, unknown>>();
  for (const x of Array.isArray(sub.days) ? (sub.days as Record<string, unknown>[]) : []) {
    if (x && typeof x.date === 'string') req.set(x.date, x);
  }
  const out: string[] = [];
  for (const date of Object.keys(decided).sort()) {
    const dd = decided[date];
    if (!dd) continue;
    const asked = describeUse(req.get(date));
    if (dd.decision === 'skipped') {
      out.push(`${dayLabel(date)}: 見送りました（申請: ${asked}）`);
    } else if (dd.decision === 'modified') {
      const r = req.get(date);
      const want = pickupOf(r?.pickup);
      const got = pickupOf(dd.pickup);
      // お迎え先を申請と違うものにした（使う日だけ。申請に場所が無い日は、職員が選んでも知らせない）
      const placeChanged = dd.use === true && want !== null && got !== null && got !== want;
      if (contentChanged(dd, r) || !placeChanged) {
        out.push(`${dayLabel(date)}: 「${describeUse(dd, 'pickupTime')}」に直しました（申請: ${asked}）`);
      }
      if (placeChanged) {
        const gotLabel = str(dd.pickupLabel) ?? pickupLabelOf(places, got);
        const wantLabel = str(r?.pickupLabel) ?? pickupLabelOf(places, want);
        out.push(`${dayLabel(date)}: お迎え先を「${gotLabel}」に直しました（申請: ${wantLabel}）`);
      }
    }
  }
  return out;
}

/** その承認に知らせが要るか（すべて決めた・見送りか直しがある・今の申請の承認・まだ送っていない） */
export function noticeKeyOf(sub: Record<string, unknown>): string | null {
  const a = (sub.approval ?? null) as Record<string, unknown> | null;
  if (!a || a.complete !== true || a.notify !== true) return null;
  if (typeof a.revision !== 'number' || a.revision !== sub.revision) return null;
  const at = millis(a.decidedAt);
  const key = `${a.revision}:${at ?? 0}`;
  const prev = (sub.resultNotice ?? null) as Record<string, unknown> | null;
  if (prev && prev.key === key && prev.stopped !== true) return null;
  return key;
}

export async function handleWeeklyApprovalNotice(
  req: CallableRequest<unknown>,
  db: Firestore,
  accessToken: string,
  now: Date = new Date()
): Promise<WeeklyNoticeOutput> {
  if (!req.auth || !req.auth.uid) {
    throw new HttpsError('unauthenticated', 'ログインが必要です。再度サインインしてください。');
  }
  const d = (req.data ?? {}) as Record<string, unknown>;
  const weekKey = typeof d.weekKey === 'string' ? d.weekKey : '';
  if (!WEEK_RE.test(weekKey)) throw new HttpsError('invalid-argument', 'weekKey が不正です。');
  const ids = Array.isArray(d.customerIds) ? d.customerIds : [];
  if (ids.length === 0 || ids.length > 100 || !ids.every((x) => typeof x === 'string' && ID_RE.test(x))) {
    throw new HttpsError('invalid-argument', 'customerIds が不正です。');
  }
  const membership = await getValidMembership(db, req.auth.uid);
  if (!membership) {
    throw new HttpsError('permission-denied', 'このアカウントは事業所に登録されていません。');
  }
  const facilityId = membership.facilityId;
  const out: WeeklyNoticeOutput = {sent: 0, stopped: 0, notNeeded: 0, disabled: false, noContact: 0};
  const sref = await db.collection(facilityCol(facilityId, 'settings')).doc('app').get();
  const settings = sanitizeLineAutomation(
    ((sref.exists ? sref.data() : {}) as Record<string, unknown>).lineAutomation
  );
  if (!settings.enabled || !settings.weeklyEnabled) {
    out.disabled = true;
    return out;
  }
  const subCol = facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.weeklySubmissions);
  // 知らせの要る児童（在籍中・この事業所の申請）
  const need = new Map<string, {child: Child; key: string; lines: string[]}>();
  for (const cid of new Set(ids as string[])) {
    const s = await db.collection(subCol).doc(submissionId(weekKey, cid)).get();
    const sub = s.exists ? (s.data() as Record<string, unknown>) : null;
    const key = sub ? noticeKeyOf(sub) : null;
    if (!sub || !key) {
      out.notNeeded++;
      continue;
    }
    const cs = await db.collection(facilityCol(facilityId, 'customers')).doc(cid).get();
    const cx = cs.exists ? (cs.data() as Record<string, unknown>) : null;
    const lines = resultLines(sub, cx ? placesOf(cx) : []);
    if (lines.length === 0 || !cx || cx.isActive !== true) {
      out.notNeeded++;
      continue;
    }
    need.set(cid, {
      child: {customerId: cid, name: str(cx.name) ?? str(sub.customerName) ?? '', school: null, grade: null, regularDays: []},
      key,
      lines,
    });
  }
  if (need.size === 0) return out;
  const children = new Map([...need].map(([k, v]) => [k, v.child]));
  const contacts = await linkedContacts(db, facilityId, children);
  const perChild = new Map<string, {sent: number; stopped: number}>();
  for (const c of contacts.values()) {
    const kids = c.childIds.filter((k) => need.has(k));
    if (kids.length === 0) continue;
    const body = kids
      .map((k) => {
        const n = need.get(k)!;
        return [`■ ${n.child.name}さん`, ...n.lines].join('\n');
      })
      .join('\n\n');
    const r = await pushCounted(db, {
      facilityId,
      accessToken,
      lineUserId: c.lineUserId,
      contactId: c.contactId,
      customerIds: kids,
      kind: 'weeklyResult',
      text: `${settings.templates.weeklyResult}\n\n${body}`,
      now,
      ref: weekKey,
    });
    for (const k of kids) {
      const p = perChild.get(k) ?? {sent: 0, stopped: 0};
      if (r.ok) p.sent++;
      else p.stopped++;
      perChild.set(k, p);
    }
    if (r.ok) out.sent++;
    else out.stopped++;
  }
  for (const [cid, n] of need) {
    const p = perChild.get(cid);
    if (!p) {
      out.noContact++;
      continue;
    }
    await db.collection(subCol).doc(submissionId(weekKey, cid)).set(
      {resultNotice: {key: n.key, at: now, sent: p.sent, stopped: p.stopped > 0}},
      {merge: true}
    );
  }
  logger.info('[weeklyApprovalNotice] done', {facilityId, weekKey, ...out});
  return out;
}
