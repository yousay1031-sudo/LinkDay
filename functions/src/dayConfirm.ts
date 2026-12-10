/**
 * dayConfirm — 利用当日の確認（段3-C。2026-12-10）
 *
 *  - 設定の時刻（既定 11:00）に、その日に利用の予定がある児童の保護者へ「はい」「いいえ」のボタンを送る
 *    （10 分ごとの処理 lineTick の仕事。送る回の印 {日}_dayConfirm で 1 日 1 度だけ）。
 *    保護者が 2 人なら、職員が選んだ保護者（lineConfirmTargets）か、最初に連携した保護者の 1 人だけ。
 *    きょうだいは同じ保護者なら 1 通にまとめ、児童ごとにボタンを付ける。
 *    LINE とつながっていない児童には送らず「LINE 未連携」の記録だけ作る。
 *  - 返事が無ければ、設定の間隔（既定 60 分）で再送（既定 1 回）。それでも無ければ「電話待ち」。
 *  - 「はい」→ 確認済み。「いいえ」→「本当によろしいですか」を reply で確かめ、「中止する」で
 *    予定を「お休み」、出席の文書があれば「欠席」にする（1 つの transaction）。
 *    締め切り（お迎えの 60 分前。時刻の無い児童は設定の時刻。既定 13:00）までは選び直せる。
 *    中止を取り消すときは、空き枠がほかの人で埋まっている（または案内中）なら「施設へお電話ください」。
 *  - 返事への応答はすべて reply（月の通数に数えない）。
 *
 * 保存先: facilities/{f}/pickupConfirmations/{日}_{児童}（Functions が書く。職員は電話の欄だけ）。
 * 生の LINE の ID は書かない（連絡先は伏せた印 contactId）。
 */
import * as logger from 'firebase-functions/logger';
import {FieldValue} from 'firebase-admin/firestore';
import type {DocumentReference, Firestore, Transaction} from 'firebase-admin/firestore';

import {
  COLLECTIONS,
  FACILITY_LINE_COLLECTIONS,
  SETTINGS_DOC,
  facilityCol,
} from './config';
import {
  sanitizeLineAutomation,
  type LineAutomationSettings,
} from './line/automationSettings';
import {lineApi} from './line/client';
import {isContactId, isLineUserId, readStatusContacts} from './line/contacts';
import {pushCounted, writeLineLog} from './line/usage';
import {formatDateJa} from './slotMessage';
import {hashLineUserId, makeSlotId, reserveWebhookEvent} from './slots';
import {readWeekFill, todayKeyJst, weekKeyOf} from './slotSchedule';
import {jstParts, minutesOf, type TickJob, type TickJobProvider} from './lineTick';

const JST_OFFSET_MS = 9 * 3600 * 1000;

/** 記録の欄に残す名前（担当者 ID は無し） */
export const DAY_CONFIRM_STAFF_NAME = '保護者のLINE（当日の確認）';

/** 中止にしたときの欠席の理由 */
export const DAY_CANCEL_REASON = '保護者が LINE で中止（当日）';

/** 当日の確認の状態（アプリの lib/models/pickup_confirmation.dart と同じ値） */
export type ConfirmStatus =
  | 'sent' // 送った（返事待ち）
  | 'resent' // 再送した（返事待ち）
  | 'yes' // はい
  | 'confirming_no' // 「いいえ」を押して「本当によろしいですか」を確かめ中
  | 'cancelled' // 中止
  | 'phone_wait' // 電話待ち（返事が無い・送れなかった）
  | 'phone_ok' // 職員が電話で確認した
  | 'not_linked'; // LINE とつながっていない（送っていない）

const WAITING: ReadonlySet<string> = new Set(['sent', 'resent']);

const confCol = (f: string) =>
  facilityCol(f, FACILITY_LINE_COLLECTIONS.pickupConfirmations);

export const confirmationId = (dateKey: string, customerId: string): string =>
  `${dateKey}_${customerId}`;

// ── 返事のボタン（postback data） ─────────────────────────────

/** 返事の種類: はい / いいえ / 中止する（確かめたあと）/ 利用する（確かめたあと） */
export type DayReply = 'y' | 'n' | 'cx' | 'keep';

export interface DayConfirmData {
  facilityId: string;
  dateKey: string;
  customerId: string;
  reply: DayReply;
}

const DAY_CONFIRM_ACTION = 'dc';
const SAFE_ID = (v: unknown): v is string =>
  typeof v === 'string' &&
  v.length > 0 &&
  v.length <= 100 &&
  !v.includes('/') &&
  !v.includes('..');

export function buildDayConfirmData(p: DayConfirmData): string {
  const json = JSON.stringify({
    v: 1,
    a: DAY_CONFIRM_ACTION,
    f: p.facilityId,
    d: p.dateKey,
    k: p.customerId,
    r: p.reply,
  });
  if (json.length > 300) throw new Error('postback data が長すぎます');
  return json;
}

/** 当日の確認のボタンか（空き枠のボタンと見分ける） */
export function isDayConfirmData(raw: unknown): boolean {
  if (typeof raw !== 'string' || raw.length > 300) return false;
  try {
    const o = JSON.parse(raw) as Record<string, unknown>;
    return o !== null && typeof o === 'object' && o.a === DAY_CONFIRM_ACTION;
  } catch {
    return false;
  }
}

/** 改ざん前提で読む（児童と事業所は、押した保護者のつながりで確かめ直す） */
export function parseDayConfirmData(raw: unknown): DayConfirmData | null {
  if (typeof raw !== 'string' || raw.length === 0 || raw.length > 300) return null;
  let o: Record<string, unknown>;
  try {
    o = JSON.parse(raw) as Record<string, unknown>;
  } catch {
    return null;
  }
  if (o === null || typeof o !== 'object') return null;
  if (o.v !== 1 || o.a !== DAY_CONFIRM_ACTION) return null;
  if (!SAFE_ID(o.f) || !SAFE_ID(o.k)) return null;
  if (typeof o.d !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(o.d)) return null;
  const r = o.r;
  if (r !== 'y' && r !== 'n' && r !== 'cx' && r !== 'keep') return null;
  return {facilityId: o.f, dateKey: o.d, customerId: o.k, reply: r};
}

// ── 文面 ────────────────────────────────────────────────────

/** 文面の {time}・{name} を埋める */
export function fillTemplate(t: string, v: {time?: string | null; name?: string}): string {
  return t
    .replace(/\{time\}/g, v.time ?? '')
    .replace(/\{name\}/g, v.name ?? '');
}

/** 児童 1 人ぶんの確認の文（お迎えの時刻があれば時刻入り、無ければ時刻を書かない文） */
export function dayConfirmText(
  s: LineAutomationSettings,
  t: {name: string; pickupTime: string | null; noPickup: boolean}
): string {
  const withTime = t.pickupTime !== null && !t.noPickup;
  return withTime
    ? fillTemplate(s.templates.dayConfirm, {time: t.pickupTime, name: t.name})
    : fillTemplate(s.templates.dayConfirmNoTime, {name: t.name});
}

export const MSG_DC_YES = '{name}さんの本日のご利用を承りました。お待ちしております。';
export const MSG_DC_CANCELLED = '{name}さんの本日のご利用を中止しました。';
export const MSG_DC_ALREADY_CANCELLED =
  '{name}さんの本日のご利用は、中止で承っています。';
export const MSG_DC_RESTORED =
  '{name}さんの本日のご利用の中止を取り消しました。お待ちしております。';
export const MSG_DC_AFTER_CUTOFF =
  '締め切りを過ぎたため、LINE では変更できません。お手数ですが施設へお電話ください。';
export const MSG_DC_SLOT_TAKEN =
  '{name}さんの枠は、ほかの方へご案内済みのため、LINE では元に戻せません。お手数ですが施設へお電話ください。';
export const MSG_DC_STAFF_HANDLED =
  '{name}さんの本日のご利用は、施設でお電話にて承っています。変更は施設へお電話ください。';
export const MSG_DC_CHECKED_IN =
  'すでにご来所の記録があるため、LINE では中止できません。施設へお電話ください。';
export const MSG_DC_NOT_FOUND =
  'この確認は見つかりませんでした。お手数ですが施設へお電話ください。';
export const MSG_DC_NOT_YOURS =
  'この確認はお客様宛てではないようです。お心当たりがない場合は施設へお電話ください。';
export const MSG_DC_OTHER_DAY =
  'この確認の受付は終わりました。ご用件は施設へお電話ください。';
export const MSG_DC_INVALID = 'お返事を受け付けられませんでした。施設へお電話ください。';

const button = (label: string, data: string, displayText: string, primary: boolean) => ({
  type: 'button',
  height: 'sm',
  style: primary ? 'primary' : 'secondary',
  ...(primary ? {color: '#2E7D32'} : {}),
  action: {type: 'postback', label, data, displayText},
});

/** 当日の確認（保護者 1 人に 1 通。きょうだいは児童ごとに文とボタン） */
export function buildDayConfirmFlex(p: {
  facilityId: string;
  dateKey: string;
  settings: LineAutomationSettings;
  children: Array<{customerId: string; name: string; pickupTime: string | null; noPickup: boolean}>;
  resend: boolean;
}): unknown {
  const blocks: unknown[] = [];
  for (const c of p.children) {
    const data = (reply: DayReply) =>
      buildDayConfirmData({facilityId: p.facilityId, dateKey: p.dateKey, customerId: c.customerId, reply});
    blocks.push(
      {type: 'separator', margin: 'md'},
      {type: 'text', text: `${c.name}さん`, weight: 'bold', size: 'md', margin: 'md', wrap: true},
      {type: 'text', text: dayConfirmText(p.settings, c), wrap: true, size: 'sm'},
      {
        type: 'box',
        layout: 'horizontal',
        spacing: 'sm',
        margin: 'sm',
        contents: [
          button('はい', data('y'), `${c.name}さん：はい`, true),
          button('いいえ', data('n'), `${c.name}さん：いいえ`, false),
        ],
      }
    );
  }
  const title = `${p.resend ? '【再送】' : ''}本日のご利用の確認`;
  return {
    type: 'flex',
    altText: `${title}（${formatDateJa(p.dateKey)}）`,
    contents: {
      type: 'bubble',
      body: {
        type: 'box',
        layout: 'vertical',
        spacing: 'sm',
        contents: [
          {type: 'text', text: title, weight: 'bold', size: 'lg', color: '#2E7D32', wrap: true},
          {type: 'text', text: formatDateJa(p.dateKey), size: 'sm', color: '#666666'},
          ...blocks,
        ],
      },
    },
  };
}

/** 「いいえ」のあとの「本当によろしいですか」（reply） */
export function buildCancelConfirmFlex(p: {
  facilityId: string;
  dateKey: string;
  customerId: string;
  name: string;
  settings: LineAutomationSettings;
}): unknown {
  const data = (reply: DayReply) =>
    buildDayConfirmData({facilityId: p.facilityId, dateKey: p.dateKey, customerId: p.customerId, reply});
  return {
    type: 'flex',
    altText: fillTemplate(p.settings.templates.cancelConfirm, {name: p.name}),
    contents: {
      type: 'bubble',
      body: {
        type: 'box',
        layout: 'vertical',
        spacing: 'sm',
        contents: [
          {type: 'text', text: `${p.name}さん`, weight: 'bold', size: 'md', wrap: true},
          {
            type: 'text',
            text: fillTemplate(p.settings.templates.cancelConfirm, {name: p.name}),
            wrap: true,
            size: 'sm',
          },
          {
            type: 'text',
            text: fillTemplate(p.settings.templates.policy, {name: p.name}),
            wrap: true,
            size: 'xs',
            color: '#666666',
            margin: 'md',
          },
        ],
      },
      footer: {
        type: 'box',
        layout: 'horizontal',
        spacing: 'sm',
        contents: [
          {
            type: 'button',
            height: 'sm',
            style: 'primary',
            color: '#C62828',
            action: {
              type: 'postback',
              label: '中止する',
              data: data('cx'),
              displayText: `${p.name}さん：本日は中止します`,
            },
          },
          {
            type: 'button',
            height: 'sm',
            style: 'secondary',
            action: {
              type: 'postback',
              label: '利用する',
              data: data('keep'),
              displayText: `${p.name}さん：利用します`,
            },
          },
        ],
      },
    },
  };
}

// ── その日の対象の児童 ─────────────────────────────────────────

export interface DayTarget {
  customerId: string;
  name: string;
  /** お迎えの時刻（"14:40"）。お迎えなし・未設定は null */
  pickupTime: string | null;
  noPickup: boolean;
}

const str = (v: unknown): string | null =>
  typeof v === 'string' && v.length > 0 ? v : null;

const TIME_RE = /^([01]?\d|2[0-3]):([0-5]\d)$/;
const normTime = (v: unknown): string | null => {
  if (typeof v !== 'string') return null;
  const m = TIME_RE.exec(v.trim());
  return m ? `${m[1].padStart(2, '0')}:${m[2]}` : null;
};

function addDaysKey(dateKey: string, n: number): string {
  const [y, m, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  const t = new Date(Date.UTC(y, m - 1, d) + n * 86400000);
  return `${t.getUTCFullYear()}-${String(t.getUTCMonth() + 1).padStart(2, '0')}-${String(
    t.getUTCDate()
  ).padStart(2, '0')}`;
}

function weekdayOfKey(dateKey: string): number {
  const [y, m, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  return ((new Date(Date.UTC(y, m - 1, d)).getUTCDay() + 6) % 7) + 1;
}

/**
 * その日のお迎えの時刻（アプリの WeeklyScheduleService.pickupTimeFor と同じ決め方）:
 * この予定で入れた値 → 前の週の同じ曜日の値（5 週まで）→ 未設定。手で消した予定は未設定。
 */
async function pickupTimeOf(
  db: Firestore,
  facilityId: string,
  dateKey: string,
  customerId: string,
  entry: Record<string, unknown> | null
): Promise<string | null> {
  if (entry !== null) {
    if (entry.pickupTimeSource === 'cleared') return null;
    const t = normTime(entry.pickupTime);
    if (t !== null) return t;
  }
  for (let k = 1; k <= 5; k++) {
    const s = await db
      .collection(facilityCol(facilityId, 'scheduleEntries'))
      .doc(`${addDaysKey(dateKey, -7 * k)}_${customerId}`)
      .get();
    if (!s.exists) continue;
    const t = normTime((s.data() as Record<string, unknown>).pickupTime);
    if (t !== null) return t;
  }
  return null;
}

/**
 * その日に利用の予定がある児童（在籍中・お休みでない・まだ欠席や入室になっていない）。
 *  - 週間利用計画のある週: その日の「予定」「追加」
 *  - 週の目印もマスも無い週: アプリと同じく利用曜日から
 */
export async function listDayTargets(
  db: Firestore,
  facilityId: string,
  dateKey: string
): Promise<DayTarget[]> {
  const entries = await db
    .collection(facilityCol(facilityId, 'scheduleEntries'))
    .where('date', '==', dateKey)
    .get();
  const planned = new Map<string, Record<string, unknown> | null>();
  if (entries.docs.length > 0) {
    for (const d of entries.docs) {
      const e = d.data() as Record<string, unknown>;
      const st = str(e.status) ?? 'planned';
      const cid = str(e.customerId);
      if (cid !== null && (st === 'planned' || st === 'additional')) planned.set(cid, e);
    }
  } else {
    const weekKey = weekKeyOf(dateKey);
    const marker =
      weekKey === null
        ? null
        : await db.collection(facilityCol(facilityId, 'scheduleWeeks')).doc(weekKey).get();
    const weekAny =
      weekKey === null
        ? {docs: []}
        : await db
            .collection(facilityCol(facilityId, 'scheduleEntries'))
            .where('weekKey', '==', weekKey)
            .limit(1)
            .get();
    if (marker !== null && !marker.exists && weekAny.docs.length === 0) {
      const wd = weekdayOfKey(dateKey);
      const all = await db
        .collection(facilityCol(facilityId, 'customers'))
        .where('isActive', '==', true)
        .get();
      for (const d of all.docs) {
        const x = d.data() as Record<string, unknown>;
        const days = Array.isArray(x.regularDays) ? (x.regularDays as unknown[]) : [];
        if (days.includes(wd)) planned.set(d.id, null);
      }
    }
  }

  const out: DayTarget[] = [];
  for (const [customerId, entry] of [...planned.entries()].sort((a, b) =>
    a[0].localeCompare(b[0])
  )) {
    const cs = await db.collection(facilityCol(facilityId, 'customers')).doc(customerId).get();
    const c = (cs.exists ? cs.data() : null) as Record<string, unknown> | null;
    if (c === null || c.isActive !== true) continue;
    const att = await db
      .collection(facilityCol(facilityId, 'attendance'))
      .doc(`${dateKey}_${customerId}`)
      .get();
    if (att.exists) {
      const st = (att.data() as Record<string, unknown>).status;
      if (st === 'absent' || st === 'present' || st === 'departed') continue;
    }
    const noPickup =
      entry?.noPickup === true ||
      (typeof entry?.transportLocationIndex !== 'number' && c.usualNoPickup === true);
    out.push({
      customerId,
      name: str(c.name) ?? str(entry?.customerName) ?? '',
      pickupTime: noPickup
        ? null
        : await pickupTimeOf(db, facilityId, dateKey, customerId, entry),
      noPickup,
    });
  }
  return out;
}

/** "YYYY-MM-DD" と "HH:mm"（日本時間）→ その時刻 */
export function jstAt(dateKey: string, hm: string): Date {
  const [y, m, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  return new Date(Date.UTC(y, m - 1, d) - JST_OFFSET_MS + minutesOf(hm) * 60000);
}

/**
 * 選び直せる締め切り: お迎えの時刻があれば、その [dayConfirmChangeCutoffMinutes] 分前。
 * お迎えなし・時刻の無い児童は、設定の [dayConfirmNoTimeCutoff]（既定 13:00）。
 */
export function cutoffOf(
  dateKey: string,
  t: {pickupTime: string | null; noPickup: boolean},
  s: LineAutomationSettings
): Date {
  if (t.pickupTime !== null && !t.noPickup) {
    return new Date(jstAt(dateKey, t.pickupTime).getTime() - s.dayConfirmChangeCutoffMinutes * 60000);
  }
  return jstAt(dateKey, s.dayConfirmNoTimeCutoff);
}

// ── 送り先 ──────────────────────────────────────────────────

/**
 * 当日の確認を送る保護者（1 人）: 職員が選んだ保護者（lineConfirmTargets）が使えればその人、
 * 無ければ最初に連携した保護者。ブロック中・つながりの切れた保護者は飛ばす。
 */
export async function pickConfirmContact(
  db: Firestore,
  facilityId: string,
  customerId: string
): Promise<{contactId: string; lineUserId: string} | null> {
  const st = await db
    .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineLinkStatus))
    .doc(customerId)
    .get();
  const contacts = readStatusContacts(
    (st.exists ? (st.data() as Record<string, unknown>) : {}).contacts
  )
    .filter((c) => !c.blocked)
    .sort((a, b) => a.linkedAt.getTime() - b.linkedAt.getTime());
  const pref = await db
    .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineConfirmTargets))
    .doc(customerId)
    .get();
  const prefId = pref.exists ? (pref.data() as Record<string, unknown>).contactId : null;
  const order = isContactId(prefId)
    ? [
        ...contacts.filter((c) => c.contactId === prefId),
        ...contacts.filter((c) => c.contactId !== prefId),
      ]
    : contacts;
  for (const c of order) {
    const line = await lineUserIdOf(db, facilityId, c.contactId, customerId);
    if (line !== null) return {contactId: c.contactId, lineUserId: line};
  }
  return null;
}

/** 連絡先の生の LINE の ID（ブロック中・その児童とつながっていなければ null） */
async function lineUserIdOf(
  db: Firestore,
  facilityId: string,
  contactId: string,
  customerId: string
): Promise<string | null> {
  const s = await db
    .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineContacts))
    .doc(contactId)
    .get();
  if (!s.exists) return null;
  const d = s.data() as Record<string, unknown>;
  const kids = Array.isArray(d.childIds) ? d.childIds : [];
  if (d.blocked === true || !isLineUserId(d.lineUserId) || !kids.includes(customerId)) {
    return null;
  }
  return d.lineUserId;
}

// ── 記録 ────────────────────────────────────────────────────

interface HistoryEntry {
  at: Date;
  event: string;
  source: 'line' | 'system' | 'staff';
}

const HISTORY_MAX = 20;

function history(prev: unknown, e: HistoryEntry): HistoryEntry[] {
  const list = Array.isArray(prev) ? (prev as HistoryEntry[]) : [];
  return [...list, e].slice(-HISTORY_MAX);
}

function toDate(v: unknown): Date | null {
  if (v instanceof Date) return v;
  if (v !== null && typeof v === 'object' && 'toDate' in v) {
    const f = (v as {toDate: () => Date}).toDate;
    if (typeof f === 'function') return f.call(v);
  }
  return null;
}

const sysStamp = (now: Date) => ({
  updatedAt: now,
  updatedByStaffId: null,
  updatedByStaffName: DAY_CONFIRM_STAFF_NAME,
});

function baseDoc(
  dateKey: string,
  t: DayTarget,
  status: ConfirmStatus,
  cutoffAt: Date,
  now: Date
): Record<string, unknown> {
  return {
    date: dateKey,
    customerId: t.customerId,
    customerName: t.name,
    status,
    contactId: null,
    pickupTime: t.pickupTime,
    noPickup: t.noPickup,
    cutoffAt,
    sendCount: 0,
    firstSentAt: null,
    lastSentAt: null,
    answer: null,
    answeredAt: null,
    answerSource: null,
    confirmingAt: null,
    cancelSource: null,
    phoneWaitAt: null,
    phoneWaitReason: null,
    staffAction: null,
    history: [{at: now, event: status, source: 'system'}],
    createdAt: now,
    ...sysStamp(now),
  };
}

async function createIfAbsent(
  ref: DocumentReference,
  data: Record<string, unknown>
): Promise<boolean> {
  try {
    await ref.create(data);
    return true;
  } catch (e) {
    const code = (e as {code?: unknown}).code;
    if (code === 6 || code === 'already-exists' || /ALREADY_EXISTS/.test(String(e))) {
      return false;
    }
    throw e;
  }
}

// ── 送る（1 日 1 度）──────────────────────────────────────────

export interface SendSummary {
  sent: number;
  stopped: number;
  notLinked: number;
  skipped: number;
}

/**
 * その日の当日の確認を送る。すでに記録のある児童（職員が先に電話で確認したなど）は飛ばす。
 */
export async function sendDayConfirmations(
  db: Firestore,
  p: {facilityId: string; settings: LineAutomationSettings; now: Date; accessToken: string}
): Promise<SendSummary> {
  const dateKey = todayKeyJst(p.now);
  const targets = await listDayTargets(db, p.facilityId, dateKey);
  const col = db.collection(confCol(p.facilityId));
  const groups = new Map<string, {lineUserId: string; items: DayTarget[]}>();
  const sum: SendSummary = {sent: 0, stopped: 0, notLinked: 0, skipped: 0};

  for (const t of targets) {
    const ref = col.doc(confirmationId(dateKey, t.customerId));
    if ((await ref.get()).exists) {
      sum.skipped++;
      continue;
    }
    const c = await pickConfirmContact(db, p.facilityId, t.customerId);
    if (c === null) {
      if (await createIfAbsent(ref, baseDoc(dateKey, t, 'not_linked', cutoffOf(dateKey, t, p.settings), p.now))) {
        sum.notLinked++;
      }
      continue;
    }
    const g = groups.get(c.contactId) ?? {lineUserId: c.lineUserId, items: []};
    g.items.push(t);
    groups.set(c.contactId, g);
  }

  for (const [contactId, g] of groups) {
    const created: DayTarget[] = [];
    for (const t of g.items) {
      const ok = await createIfAbsent(col.doc(confirmationId(dateKey, t.customerId)), {
        ...baseDoc(dateKey, t, 'sent', cutoffOf(dateKey, t, p.settings), p.now),
        contactId,
        sendCount: 1,
        firstSentAt: p.now,
        lastSentAt: p.now,
      });
      if (ok) created.push(t);
      else sum.skipped++;
    }
    if (created.length === 0) continue;
    const r = await pushCounted(db, {
      facilityId: p.facilityId,
      accessToken: p.accessToken,
      lineUserId: g.lineUserId,
      contactId,
      customerIds: created.map((t) => t.customerId),
      kind: 'dayConfirm',
      dateKey,
      now: p.now,
      message: buildDayConfirmFlex({
        facilityId: p.facilityId,
        dateKey,
        settings: p.settings,
        children: created,
        resend: false,
      }),
    });
    if (r.ok) {
      sum.sent++;
    } else {
      if (r.quotaStopped) sum.stopped++;
      await markPhoneWait(db, p.facilityId, dateKey, created.map((t) => t.customerId), r.quotaStopped ? 'quota' : 'send_failed', p.now);
    }
  }
  logger.info('[dayConfirm] sent', {facilityId: p.facilityId, dateKey, ...sum});
  return sum;
}

/** 送れなかった・返事の無い児童を「電話待ち」にする（返事待ちのものだけ） */
async function markPhoneWait(
  db: Firestore,
  facilityId: string,
  dateKey: string,
  customerIds: string[],
  reason: 'quota' | 'send_failed' | 'no_answer',
  now: Date,
  onlyIf?: (d: Record<string, unknown>) => boolean
): Promise<number> {
  let n = 0;
  for (const cid of customerIds) {
    const ref = db.collection(confCol(facilityId)).doc(confirmationId(dateKey, cid));
    const done = await db.runTransaction(async (tx: Transaction) => {
      const s = await tx.get(ref);
      if (!s.exists) return false;
      const d = s.data() as Record<string, unknown>;
      const waiting = WAITING.has(String(d.status)) || d.status === 'confirming_no';
      if (!waiting || (onlyIf && !onlyIf(d))) return false;
      tx.set(ref, {
        ...d,
        status: 'phone_wait',
        phoneWaitAt: now,
        phoneWaitReason: reason,
        history: history(d.history, {at: now, event: `phone_wait:${reason}`, source: 'system'}),
        ...sysStamp(now),
      });
      return true;
    });
    if (done) n++;
  }
  return n;
}

// ── 再送・電話待ち（10 分ごと）────────────────────────────────

export interface FollowUpSummary {
  resent: number;
  phoneWait: number;
}

/**
 * 返事の無い確認を、設定の間隔で再送する（回数まで）。回数を使い切って間隔が過ぎたら「電話待ち」。
 * 「いいえ」を押したまま「中止する」「利用する」を押さない確認も、間隔が過ぎたら「電話待ち」。
 * 状態の書き換えは transaction で先に済ませてから送る（10 分ごとの処理が重なっても 1 度だけ）。
 */
export async function followUpDayConfirmations(
  db: Firestore,
  p: {facilityId: string; settings: LineAutomationSettings; now: Date; accessToken: string}
): Promise<FollowUpSummary> {
  const dateKey = todayKeyJst(p.now);
  const snap = await db.collection(confCol(p.facilityId)).where('date', '==', dateKey).get();
  const interval = p.settings.dayConfirmResendIntervalMinutes * 60000;
  const out: FollowUpSummary = {resent: 0, phoneWait: 0};
  const resend = new Map<string, Array<DayTarget>>();

  for (const doc of snap.docs) {
    const d = doc.data() as Record<string, unknown>;
    const cid = str(d.customerId);
    if (cid === null) continue;
    if (d.status === 'confirming_no') {
      const at = toDate(d.confirmingAt);
      if (at !== null && p.now.getTime() >= at.getTime() + interval) {
        out.phoneWait += await markPhoneWait(db, p.facilityId, dateKey, [cid], 'no_answer', p.now, (x) => x.status === 'confirming_no');
      }
      continue;
    }
    if (!WAITING.has(String(d.status))) continue;
    const last = toDate(d.lastSentAt);
    if (last === null || p.now.getTime() < last.getTime() + interval) continue;
    const count = typeof d.sendCount === 'number' ? d.sendCount : 1;
    if (count - 1 >= p.settings.dayConfirmResendCount) {
      out.phoneWait += await markPhoneWait(db, p.facilityId, dateKey, [cid], 'no_answer', p.now, (x) => x.sendCount === count);
      continue;
    }
    // 再送の権利を先に取る（同じ回を 2 度送らない）
    const ref = doc.ref ?? db.collection(confCol(p.facilityId)).doc(confirmationId(dateKey, cid));
    const claimed = await db.runTransaction(async (tx: Transaction) => {
      const s = await tx.get(ref);
      if (!s.exists) return false;
      const x = s.data() as Record<string, unknown>;
      if (!WAITING.has(String(x.status)) || x.sendCount !== count) return false;
      tx.set(ref, {
        ...x,
        status: 'resent',
        sendCount: count + 1,
        lastSentAt: p.now,
        history: history(x.history, {at: p.now, event: 'resent', source: 'system'}),
        ...sysStamp(p.now),
      });
      return true;
    });
    if (!claimed) continue;
    const contactId = str(d.contactId);
    if (contactId === null) continue;
    const list = resend.get(contactId) ?? [];
    list.push({
      customerId: cid,
      name: str(d.customerName) ?? '',
      pickupTime: normTime(d.pickupTime),
      noPickup: d.noPickup === true,
    });
    resend.set(contactId, list);
  }

  for (const [contactId, items] of resend) {
    let uid: string | null = null;
    for (const t of items) {
      uid = await lineUserIdOf(db, p.facilityId, contactId, t.customerId);
      if (uid !== null) break;
    }
    const ids = items.map((t) => t.customerId);
    if (uid === null) {
      out.phoneWait += await markPhoneWait(db, p.facilityId, dateKey, ids, 'send_failed', p.now);
      continue;
    }
    const r = await pushCounted(db, {
      facilityId: p.facilityId,
      accessToken: p.accessToken,
      lineUserId: uid,
      contactId,
      customerIds: ids,
      kind: 'dayConfirmResend',
      dateKey,
      now: p.now,
      message: buildDayConfirmFlex({
        facilityId: p.facilityId,
        dateKey,
        settings: p.settings,
        children: items,
        resend: true,
      }),
    });
    if (r.ok) out.resent++;
    else out.phoneWait += await markPhoneWait(db, p.facilityId, dateKey, ids, r.quotaStopped ? 'quota' : 'send_failed', p.now);
  }
  if (out.resent + out.phoneWait > 0) {
    logger.info('[dayConfirm] follow-up', {facilityId: p.facilityId, dateKey, ...out});
  }
  return out;
}

/** 10 分ごとの処理に足す仕事（当日の確認を使う設定のときだけ） */
export function dayConfirmProvider(accessToken: string): TickJobProvider {
  return async (db, facilityId, settings, now): Promise<TickJob[]> => {
    if (!settings.dayConfirmEnabled) return [];
    const {dateKey, minutes} = jstParts(now);
    const jobs: TickJob[] = [];
    const late = minutes - minutesOf(settings.dayConfirmTime);
    // 送る時刻を過ぎて 180 分以内（定時の処理が止まっていた間の回を、遅れすぎて送らない）
    if (late >= 0 && late <= 180) {
      jobs.push({
        markId: `${dateKey}_dayConfirm`,
        kind: 'dayConfirm',
        run: async () => {
          const r = await sendDayConfirmations(db, {facilityId, settings, now, accessToken});
          return {sent: r.sent, stopped: r.stopped};
        },
      });
    }
    jobs.push({
      markId: null,
      kind: 'dayConfirmFollowUp',
      run: async () => {
        const r = await followUpDayConfirmations(db, {facilityId, settings, now, accessToken});
        return {sent: r.resent, stopped: 0};
      },
    });
    return jobs;
  };
}

// ── 返事 ────────────────────────────────────────────────────

export type AnswerOutcome =
  | 'yes'
  | 'yes_again'
  | 'kept'
  | 'confirm_no'
  | 'cancelled'
  | 'already_cancelled'
  | 'restored'
  | 'after_cutoff'
  | 'slot_taken'
  | 'staff_handled'
  | 'checked_in'
  | 'not_found';

const isCheckedIn = (a: Record<string, unknown> | null) =>
  a !== null &&
  (a.checkInTime != null || a.status === 'present' || a.status === 'departed');

const entryStamp = () => ({
  updatedAt: FieldValue.serverTimestamp(),
  updatedByStaffId: null,
  updatedByStaffName: DAY_CONFIRM_STAFF_NAME,
});

/**
 * 保護者の返事を 1 つの transaction で反映する（確認の記録・予定・出席）。
 * 中止は予定を「お休み」に、出席の文書があれば「欠席」にする。取り消しは元に戻す。
 */
export async function answerDayConfirm(
  db: Firestore,
  p: {
    facilityId: string;
    dateKey: string;
    customerId: string;
    reply: DayReply;
    now: Date;
  }
): Promise<{outcome: AnswerOutcome; name: string}> {
  const id = confirmationId(p.dateKey, p.customerId);
  const confRef = db.collection(confCol(p.facilityId)).doc(id);
  const entryRef = db.collection(facilityCol(p.facilityId, 'scheduleEntries')).doc(id);
  const attRef = db.collection(facilityCol(p.facilityId, 'attendance')).doc(id);
  const slotRef = db.collection(COLLECTIONS.slots).doc(makeSlotId(p.dateKey, p.customerId));
  const now = p.now;

  return db.runTransaction(async (tx: Transaction) => {
    const c = await tx.get(confRef);
    if (!c.exists) return {outcome: 'not_found' as const, name: ''};
    const cd = c.data() as Record<string, unknown>;
    const name = str(cd.customerName) ?? '';
    const staff = cd.staffAction as Record<string, unknown> | null | undefined;
    if (staff?.kind === 'phone_cancel' || (cd.status === 'cancelled' && cd.cancelSource === 'phone')) {
      return {outcome: 'staff_handled' as const, name};
    }
    const cutoff = toDate(cd.cutoffAt);
    const beforeCutoff = cutoff === null || now.getTime() <= cutoff.getTime();
    const status = String(cd.status);
    const hist = (event: string) => history(cd.history, {at: now, event, source: 'line'});

    if (p.reply === 'y' || p.reply === 'keep') {
      if (status === 'cancelled') {
        if (!beforeCutoff) return {outcome: 'after_cutoff' as const, name};
        const e = await tx.get(entryRef);
        const a = await tx.get(attRef);
        const sl = await tx.get(slotRef);
        if (sl.exists) {
          const sd = sl.data() as Record<string, unknown>;
          const exp = toDate(sd.expiresAt);
          const openNow = sd.status === 'open' && (exp === null || exp.getTime() > now.getTime());
          if (sd.status === 'filled' || openNow) return {outcome: 'slot_taken' as const, name};
        }
        const ed = e.exists ? (e.data() as Record<string, unknown>) : null;
        const ad = a.exists ? (a.data() as Record<string, unknown>) : null;
        const emark = ed?.lineDayCancel as Record<string, unknown> | undefined;
        if (ed !== null && emark) {
          const prev = (emark.prev ?? {}) as Record<string, unknown>;
          tx.update(entryRef, {
            status: str(prev.status) ?? 'planned',
            lineDayCancel: FieldValue.delete(),
            ...entryStamp(),
          });
        }
        const amark = ad?.lineDayCancel as Record<string, unknown> | undefined;
        if (ad !== null && amark && ad.status === 'absent') {
          const prev = (amark.prev ?? {}) as Record<string, unknown>;
          tx.update(attRef, {
            status: str(prev.status) ?? 'scheduled',
            absenceReason: str(prev.absenceReason),
            lineDayCancel: FieldValue.delete(),
            ...entryStamp(),
          });
        }
        tx.set(confRef, {
          ...cd,
          status: 'yes',
          answer: 'yes',
          answeredAt: now,
          answerSource: 'line',
          cancelSource: null,
          history: hist('restored'),
          ...sysStamp(now),
        });
        return {outcome: 'restored' as const, name};
      }
      if (status === 'yes') return {outcome: 'yes_again' as const, name};
      tx.set(confRef, {
        ...cd,
        status: 'yes',
        answer: 'yes',
        answeredAt: now,
        answerSource: 'line',
        confirmingAt: null,
        history: hist(p.reply === 'keep' ? 'kept' : 'yes'),
        ...sysStamp(now),
      });
      return {outcome: (p.reply === 'keep' ? 'kept' : 'yes') as AnswerOutcome, name};
    }

    if (status === 'cancelled') return {outcome: 'already_cancelled' as const, name};
    if (!beforeCutoff) return {outcome: 'after_cutoff' as const, name};

    if (p.reply === 'n') {
      tx.set(confRef, {
        ...cd,
        status: 'confirming_no',
        confirmingAt: now,
        history: hist('no'),
        ...sysStamp(now),
      });
      return {outcome: 'confirm_no' as const, name};
    }

    // 中止する（予定と出席も同じ transaction で）
    const e = await tx.get(entryRef);
    const a = await tx.get(attRef);
    const ad = a.exists ? (a.data() as Record<string, unknown>) : null;
    let weekMissing = false;
    if (!e.exists) {
      const wk = weekKeyOf(p.dateKey);
      if (wk !== null) {
        const marker = await tx.get(
          db.collection(facilityCol(p.facilityId, 'scheduleWeeks')).doc(wk)
        );
        const any = await tx.get(
          db
            .collection(facilityCol(p.facilityId, 'scheduleEntries'))
            .where('weekKey', '==', wk)
            .limit(1)
        );
        weekMissing = !marker.exists && any.docs.length === 0;
      }
    }
    const fill = await readWeekFill(db, tx, p.facilityId, p.dateKey, weekMissing);
    if (isCheckedIn(ad)) return {outcome: 'checked_in' as const, name};

    const mark = (prev: Record<string, unknown>) => ({at: now, source: 'line', prev});
    fill.apply(tx, p.customerId);
    if (e.exists) {
      const ed = e.data() as Record<string, unknown>;
      tx.set(
        entryRef,
        {
          status: 'cancelled',
          lineDayCancel: mark({status: str(ed.status) ?? 'planned'}),
          ...entryStamp(),
        },
        {merge: true}
      );
    } else if (fill.missing) {
      const wk = weekKeyOf(p.dateKey);
      tx.set(entryRef, {
        date: p.dateKey,
        weekKey: wk,
        customerId: p.customerId,
        customerName: name,
        status: 'cancelled',
        plannedStartTime: null,
        plannedEndTime: null,
        transportLocationIndex: null,
        note: null,
        lineDayCancel: mark({status: 'planned'}),
        createdAt: FieldValue.serverTimestamp(),
        ...entryStamp(),
      });
    }
    if (ad !== null) {
      tx.set(
        attRef,
        {
          status: 'absent',
          absenceReason: DAY_CANCEL_REASON,
          checkInTime: null,
          checkOutTime: null,
          lineDayCancel: mark({
            status: str(ad.status) ?? 'scheduled',
            absenceReason: str(ad.absenceReason),
          }),
          ...entryStamp(),
        },
        {merge: true}
      );
    }
    tx.set(confRef, {
      ...cd,
      status: 'cancelled',
      answer: 'no',
      answeredAt: now,
      answerSource: 'line',
      cancelSource: 'line',
      confirmingAt: null,
      history: hist('cancelled'),
      ...sysStamp(now),
    });
    return {outcome: 'cancelled' as const, name};
  });
}

/** postback 1 件の結果（テスト・検証用） */
export interface DayConfirmPostbackResult {
  handled: boolean;
  outcome: AnswerOutcome | 'duplicate_webhook' | 'invalid_data' | 'not_yours' | 'other_day';
  reply: string | null;
}

interface PostbackEventLike {
  replyToken?: string;
  webhookEventId?: string;
  source?: {userId?: string};
  postback?: {data?: string};
}

/**
 * 当日の確認のボタン（postback）。署名を確かめたあとに lineWebhook から呼ばれる。
 * 押した人は署名済みの source.userId から決める（ボタンの中の値は、つながりで確かめ直す）。
 */
export async function handleDayConfirmPostback(
  db: Firestore,
  accessToken: string,
  ev: PostbackEventLike,
  channelSecret: string,
  now: Date = new Date()
): Promise<DayConfirmPostbackResult> {
  const api = lineApi();
  const replyToken = ev.replyToken ?? '';
  const replyText = async (text: string) => {
    if (replyToken) await api.replyText(accessToken, replyToken, text);
  };

  if (!(await reserveWebhookEvent(db, ev.webhookEventId ?? '', 'dayConfirm'))) {
    return {handled: true, outcome: 'duplicate_webhook', reply: null};
  }
  const data = parseDayConfirmData(ev.postback?.data);
  const lineUserId = ev.source?.userId ?? '';
  if (data === null || lineUserId.length === 0) {
    await replyText(MSG_DC_INVALID);
    return {handled: true, outcome: 'invalid_data', reply: MSG_DC_INVALID};
  }
  const contactId = hashLineUserId(lineUserId, channelSecret);
  const cs = await db
    .collection(facilityCol(data.facilityId, FACILITY_LINE_COLLECTIONS.lineContacts))
    .doc(contactId)
    .get();
  const kids = cs.exists ? (cs.data() as Record<string, unknown>).childIds : null;
  if (!Array.isArray(kids) || !kids.includes(data.customerId)) {
    await replyText(MSG_DC_NOT_YOURS);
    return {handled: true, outcome: 'not_yours', reply: MSG_DC_NOT_YOURS};
  }
  if (data.dateKey !== todayKeyJst(now)) {
    await replyText(MSG_DC_OTHER_DAY);
    return {handled: true, outcome: 'other_day', reply: MSG_DC_OTHER_DAY};
  }

  const sp = SETTINGS_DOC(data.facilityId);
  const ss = await db.collection(sp.slice(0, sp.lastIndexOf('/'))).doc('app').get();
  const settings = sanitizeLineAutomation(
    ((ss.exists ? ss.data() : {}) as Record<string, unknown>).lineAutomation
  );

  const r = await answerDayConfirm(db, {...data, now});
  await writeLineLog(db, data.facilityId, {
    direction: 'in',
    kind: 'dayConfirmAnswer',
    customerIds: [data.customerId],
    contactId,
    status: `${data.reply}:${r.outcome}`,
    dateKey: data.dateKey,
    ref: confirmationId(data.dateKey, data.customerId),
    at: now,
  });

  const name = r.name;
  const fill = (t: string) => fillTemplate(t, {name});
  let text: string | null = null;
  switch (r.outcome) {
    case 'confirm_no': {
      const msg = buildCancelConfirmFlex({
        facilityId: data.facilityId,
        dateKey: data.dateKey,
        customerId: data.customerId,
        name,
        settings,
      });
      if (replyToken) await api.replyMessage(accessToken, replyToken, msg);
      return {handled: true, outcome: r.outcome, reply: JSON.stringify(msg)};
    }
    case 'yes':
    case 'yes_again':
    case 'kept':
      text = fill(MSG_DC_YES);
      break;
    case 'cancelled':
      text = `${fill(MSG_DC_CANCELLED)}\n${fill(settings.templates.policy)}`;
      break;
    case 'already_cancelled':
      text = fill(MSG_DC_ALREADY_CANCELLED);
      break;
    case 'restored':
      text = fill(MSG_DC_RESTORED);
      break;
    case 'after_cutoff':
      text = MSG_DC_AFTER_CUTOFF;
      break;
    case 'slot_taken':
      text = fill(MSG_DC_SLOT_TAKEN);
      break;
    case 'staff_handled':
      text = fill(MSG_DC_STAFF_HANDLED);
      break;
    case 'checked_in':
      text = MSG_DC_CHECKED_IN;
      break;
    case 'not_found':
    default:
      text = MSG_DC_NOT_FOUND;
      break;
  }
  await replyText(text);
  logger.info('[dayConfirm] answer', {
    facilityId: data.facilityId,
    reply: data.reply,
    outcome: r.outcome,
  });
  return {handled: true, outcome: r.outcome, reply: text};
}
