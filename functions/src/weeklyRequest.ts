/**
 * 週の依頼・保護者の入力ページ・提出状況（段3-A。2026-12-10）
 *
 *  - 依頼: 設定の曜日と時刻（既定 土 19:00）に、つながっている保護者へ「来週の利用予定日と時間割を
 *    入力してください」を送る（入力ページを開くボタン付き）。きょうだいは 1 通。保護者 2 人は両方に。
 *  - 再送: 設定の時刻（既定 土 21:00・日 18:00）に、未提出の児童のいる保護者にだけ送る。
 *  - 入力ページ（LIFF）: ページは ID トークンを送り、ここで LINE の側に確かめて本人の ID を得る
 *    （ページの中の値は信用しない）。保護者が読める・書けるのは、つながっている自分の児童だけ。
 *  - 入力は weeklySubmissions に「申請」として保存する（予定にはまだ入れない。承認は次の段）。
 *    期日を過ぎた入力も受け付けて「遅れ」と記録する。対象の週が始まったら受け付けない。
 *  - 職員の手での送り直し（Callable）: 所属を確かめ、保護者 1 人につき 1 日 1 回まで。
 *  - 設定の「自動送信を使う」と「週の依頼を使う」の両方が入っていなければ、何も送らない。
 *  - お迎え場所（2026-12-13）: 使う日ごとに、その児童に登録してある場所の番号か「お迎えなし」を受け取る。
 *    ページへ渡すのは番号と呼び名だけ（住所・座標は渡さない）。登録の無い番号は断る。
 *    場所の無い申請（古い入力ページ）は今までどおり受け付け、「指定なし」とする（保存しない）。
 *
 * 生の LINE の ID は lineContacts からだけ読み、記録には連絡先の印だけを書く。
 */
import {HttpsError, type CallableRequest} from 'firebase-functions/v2/https';
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {FACILITY_LINE_COLLECTIONS, facilityCol} from './config';
import {getValidMembership} from './account/membership';
import {
  sanitizeLineAutomation,
  type LineAutomationSettings,
} from './line/automationSettings';
import {isLineUserId, readStatusContacts} from './line/contacts';
import {pushCounted, writeLineLog} from './line/usage';
import {dueWeekly, jstParts, weeklyOccurrence, type TickJobProvider} from './lineTick';
import {hashLineUserId} from './slots';
import {todayKeyJst, weekKeyOf} from './slotSchedule';

export const WEEKLY_STAFF_NAME = '保護者のLINE（週の入力）';

export type SubmissionStatus = 'not_submitted' | 'submitted' | 'not_linked';

const DAY_MS = 24 * 3600 * 1000;
const JST_OFFSET_MS = 9 * 3600 * 1000;
const WEEKDAYS = ['月', '火', '水', '木', '金', '土', '日'];

// ── 週と期日 ────────────────────────────────────────────────

export interface TargetWeek {
  weekKey: string;
  /** 月〜土の日付（"YYYY-MM-DD"） */
  days: string[];
}

function keyOfUtc(t: number): string {
  const d = new Date(t);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(
    d.getUTCDate()
  ).padStart(2, '0')}`;
}

/** now（日本時間）の週の月曜からの差 n 週の、月〜土 */
function weekAt(now: Date, n: number): TargetWeek {
  const {dateKey, weekday} = jstParts(now);
  const [y, m, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  const monday = Date.UTC(y, m - 1, d) + (1 - weekday + 7 * n) * DAY_MS;
  const days = [0, 1, 2, 3, 4, 5].map((i) => keyOfUtc(monday + i * DAY_MS));
  return {weekKey: weekKeyOf(days[0]) ?? days[0], days};
}

/** 依頼の対象の週（now の週の次の週。月〜土） */
export const targetWeekOf = (now: Date): TargetWeek => weekAt(now, 1);

/** now の週（「先週と同じ」の元） */
export const currentWeekOf = (now: Date): TargetWeek => weekAt(now, 0);

/** 期日（now の週の、設定の曜日と時刻） */
export const deadlineOf = (s: LineAutomationSettings, now: Date): Date =>
  weeklyOccurrence(s.weeklyDeadline, now).at;

/** "12/14（月）" */
export function dayLabel(dateKey: string): string {
  const [y, m, d] = dateKey.split('-').map((s) => parseInt(s, 10));
  const wd = (new Date(Date.UTC(y, m - 1, d)).getUTCDay() + 6) % 7;
  return `${m}/${d}（${WEEKDAYS[wd]}）`;
}

/** "12/13（日）21:00" */
export function deadlineLabel(at: Date): string {
  const j = new Date(at.getTime() + JST_OFFSET_MS);
  const dk = keyOfUtc(Date.UTC(j.getUTCFullYear(), j.getUTCMonth(), j.getUTCDate()));
  return `${dayLabel(dk)}${String(j.getUTCHours()).padStart(2, '0')}:${String(
    j.getUTCMinutes()
  ).padStart(2, '0')}`;
}

/** 入力ページの URL（LIFF の URL。事業所はつながりを引く手がかりだけ。信用はしない） */
export const formUrl = (liffId: string, facilityId: string): string =>
  `https://liff.line.me/${encodeURIComponent(liffId)}?f=${encodeURIComponent(facilityId)}`;

export const LIFF_ID_RE = /^[0-9]{6,16}-[0-9A-Za-z]{4,16}$/;

// ── 対象（在籍中の児童・つながっている保護者）──────────────────

export interface Child {
  customerId: string;
  name: string;
  school: string | null;
  grade: string | null;
  regularDays: number[];
  /** 登録してあるお迎え場所（番号と呼び名だけ。入力ページの児童だけが持つ） */
  places?: PlaceOption[];
  /** ふだんのお迎え先（番号・お迎えなし。場所も無ければ null） */
  usual?: PickupValue | null;
}

/** お迎え場所の値（場所の番号 = customers の transportLocations の番号。'none' はお迎えなし） */
export type PickupValue = number | 'none';
export const PICKUP_NONE = 'none';
export const PICKUP_NONE_LABEL = 'お迎えなし（自分で来ます）';

export interface PlaceOption {
  index: number;
  /** 呼び名（空なら「場所1」のように番号で） */
  label: string;
}

/** 児童の登録してある場所（住所のある欄だけ。呼び名が空なら「場所N」）。住所・座標は持たない */
export function placesOf(x: Record<string, unknown>): PlaceOption[] {
  const list = Array.isArray(x.transportLocations) ? (x.transportLocations as unknown[]) : [];
  const out: PlaceOption[] = [];
  list.forEach((l, i) => {
    if (l === null || typeof l !== 'object') return;
    const o = l as Record<string, unknown>;
    if (str(o.address) === null) return;
    out.push({index: i, label: str(o.label) ?? `場所${i + 1}`});
  });
  return out;
}

/** ふだんのお迎え先（アプリの Customer.usualPickup と同じ。決まっていなければ最初の場所） */
export function usualOf(x: Record<string, unknown>, places: PlaceOption[]): PickupValue | null {
  if (x.usualNoPickup === true) return PICKUP_NONE;
  const i = x.usualPickupIndex;
  if (typeof i === 'number' && places.some((p) => p.index === i)) return i;
  return places.length > 0 ? places[0].index : null;
}

/** 値の呼び名（知らせの文・記録の写し） */
export function pickupLabelOf(places: PlaceOption[], v: PickupValue): string {
  if (v === PICKUP_NONE) return PICKUP_NONE_LABEL;
  return places.find((p) => p.index === v)?.label ?? `場所${v + 1}`;
}

/** 受け取った値を確かめる（undefined: 指定なし。null: 登録の無い値） */
function readPickup(v: unknown, places: PlaceOption[]): PickupValue | null | undefined {
  if (v === undefined || v === null) return undefined;
  if (v === PICKUP_NONE) return PICKUP_NONE;
  if (typeof v === 'number' && Number.isInteger(v) && places.some((p) => p.index === v)) return v;
  return null;
}

interface Contact {
  contactId: string;
  lineUserId: string;
  childIds: string[];
}

const str = (v: unknown): string | null =>
  typeof v === 'string' && v.trim().length > 0 ? v.trim() : null;

async function activeChildren(db: Firestore, facilityId: string): Promise<Map<string, Child>> {
  const snap = await db
    .collection(facilityCol(facilityId, 'customers'))
    .where('isActive', '==', true)
    .get();
  const out = new Map<string, Child>();
  for (const d of [...snap.docs].sort((a, b) => a.id.localeCompare(b.id))) {
    const x = d.data() as Record<string, unknown>;
    out.set(d.id, {
      customerId: d.id,
      name: str(x.name) ?? '',
      school: str(x.school),
      grade: str(x.grade),
      regularDays: Array.isArray(x.regularDays)
        ? (x.regularDays as unknown[]).filter((n): n is number => typeof n === 'number')
        : [],
    });
  }
  return out;
}

/**
 * つながっている保護者（ブロック中を除く）。児童ごとの連携の状態から連絡先を引き、
 * 連絡先の文書の児童の一覧で確かめる。
 */
export async function linkedContacts(
  db: Firestore,
  facilityId: string,
  children: Map<string, Child>
): Promise<Map<string, Contact>> {
  const out = new Map<string, Contact>();
  for (const cid of children.keys()) {
    const st = await db
      .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineLinkStatus))
      .doc(cid)
      .get();
    const list = readStatusContacts(
      (st.exists ? (st.data() as Record<string, unknown>) : {}).contacts
    ).filter((c) => !c.blocked);
    for (const c of list) {
      if (out.has(c.contactId)) continue;
      const s = await db
        .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.lineContacts))
        .doc(c.contactId)
        .get();
      if (!s.exists) continue;
      const d = s.data() as Record<string, unknown>;
      if (d.blocked === true || !isLineUserId(d.lineUserId)) continue;
      const kids = (Array.isArray(d.childIds) ? d.childIds : []).filter(
        (k): k is string => typeof k === 'string' && children.has(k)
      );
      if (kids.length === 0) continue;
      out.set(c.contactId, {contactId: c.contactId, lineUserId: d.lineUserId, childIds: kids});
    }
  }
  return out;
}

// ── 提出の記録 ──────────────────────────────────────────────

const subCol = (facilityId: string) =>
  facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.weeklySubmissions);
export const submissionId = (weekKey: string, customerId: string): string =>
  `${weekKey}_${customerId}`;

const sysStamp = (now: Date) => ({
  updatedAt: now,
  updatedByStaffId: null,
  updatedByStaffName: WEEKLY_STAFF_NAME,
});

/** その週の、在籍中の児童の提出の記録を作る（あれば、未連携 → 未提出だけ直す） */
async function ensureSubmissions(
  db: Firestore,
  facilityId: string,
  weekKey: string,
  children: Map<string, Child>,
  linked: Set<string>,
  now: Date
): Promise<Map<string, Record<string, unknown>>> {
  const out = new Map<string, Record<string, unknown>>();
  for (const c of children.values()) {
    const ref = db.collection(subCol(facilityId)).doc(submissionId(weekKey, c.customerId));
    const s = await ref.get();
    const want: SubmissionStatus = linked.has(c.customerId) ? 'not_submitted' : 'not_linked';
    if (!s.exists) {
      const d = {
        weekKey,
        customerId: c.customerId,
        customerName: c.name,
        status: want,
        submittedAt: null,
        late: false,
        days: null,
        submittedBy: null,
        revision: 0,
        noticeCount: 0,
        lastNoticeAt: null,
        createdAt: now,
        ...sysStamp(now),
      };
      await ref.set(d);
      out.set(c.customerId, d);
      continue;
    }
    const d = s.data() as Record<string, unknown>;
    if (d.status !== 'submitted' && d.status !== want) {
      await ref.set({status: want, ...sysStamp(now)}, {merge: true});
      d.status = want;
    }
    out.set(c.customerId, d);
  }
  return out;
}

/** 知らせた回数を 1 つ増やす */
async function countNotice(
  db: Firestore,
  facilityId: string,
  weekKey: string,
  customerIds: string[],
  now: Date
): Promise<void> {
  for (const cid of customerIds) {
    const ref = db.collection(subCol(facilityId)).doc(submissionId(weekKey, cid));
    await db.runTransaction(async (tx) => {
      const s = await tx.get(ref);
      const n = s.exists ? Number((s.data() as Record<string, unknown>).noticeCount ?? 0) : 0;
      tx.set(ref, {noticeCount: (Number.isFinite(n) ? n : 0) + 1, lastNoticeAt: now}, {merge: true});
    });
  }
}

// ── メッセージ ──────────────────────────────────────────────

export type WeeklyKind = 'request' | 'reminder' | 'resend';

const fill = (t: string, deadline: string) => t.split('{deadline}').join(deadline);

/** 週の依頼（保護者 1 人に 1 通。きょうだいは名前を並べる。ボタンは入力ページ） */
export function buildWeeklyFlex(p: {
  kind: WeeklyKind;
  settings: LineAutomationSettings;
  week: TargetWeek;
  deadline: Date;
  names: string[];
  url: string;
}): unknown {
  const text = fill(
    p.kind === 'request' ? p.settings.templates.weeklyRequest : p.settings.templates.weeklyReminder,
    deadlineLabel(p.deadline)
  );
  const title = p.kind === 'request' ? '来週の利用予定の入力' : '【再送】来週の利用予定の入力';
  const range = `${dayLabel(p.week.days[0])}〜${dayLabel(p.week.days[5])}`;
  return {
    type: 'flex',
    altText: `${title}（${range}）`,
    contents: {
      type: 'bubble',
      body: {
        type: 'box',
        layout: 'vertical',
        spacing: 'sm',
        contents: [
          {type: 'text', text: title, weight: 'bold', size: 'lg', color: '#1565C0', wrap: true},
          {type: 'text', text: range, size: 'sm', color: '#666666'},
          {type: 'text', text: p.names.map((n) => `${n}さん`).join('・'), size: 'md', weight: 'bold', wrap: true, margin: 'md'},
          {type: 'text', text, wrap: true, size: 'sm'},
        ],
      },
      footer: {
        type: 'box',
        layout: 'vertical',
        contents: [
          {
            type: 'button',
            style: 'primary',
            color: '#1565C0',
            action: {type: 'uri', label: '入力ページを開く', uri: p.url},
          },
        ],
      },
    },
  };
}

// ── 送る（定時）─────────────────────────────────────────────

export interface WeeklySendSummary {
  sent: number;
  stopped: number;
  skipped: number;
  notLinked: number;
}

const reqRef = (db: Firestore, facilityId: string, weekKey: string) =>
  db.collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.weeklyRequests)).doc(weekKey);

/**
 * 週の依頼（kind=request）・再送（kind=reminder）を送る。
 * 再送は、まだ提出の無い児童のいる保護者にだけ。保護者 2 人のどちらかが出していれば送らない。
 */
export async function sendWeekly(
  db: Firestore,
  p: {
    facilityId: string;
    settings: LineAutomationSettings;
    now: Date;
    accessToken: string;
    liffId: string;
    kind: 'request' | 'reminder';
    /** 再送の何回目か（1 から） */
    reminderNo?: number;
  }
): Promise<WeeklySendSummary> {
  const week = targetWeekOf(p.now);
  const deadline = deadlineOf(p.settings, p.now);
  const children = await activeChildren(db, p.facilityId);
  const contacts = await linkedContacts(db, p.facilityId, children);
  const linked = new Set<string>();
  for (const c of contacts.values()) c.childIds.forEach((k) => linked.add(k));
  const subs = await ensureSubmissions(db, p.facilityId, week.weekKey, children, linked, p.now);
  const sum: WeeklySendSummary = {
    sent: 0,
    stopped: 0,
    skipped: 0,
    notLinked: children.size - linked.size,
  };
  for (const c of contacts.values()) {
    const kids =
      p.kind === 'request'
        ? c.childIds
        : c.childIds.filter((k) => subs.get(k)?.status !== 'submitted');
    if (kids.length === 0) {
      sum.skipped++;
      continue;
    }
    const r = await pushCounted(db, {
      facilityId: p.facilityId,
      accessToken: p.accessToken,
      lineUserId: c.lineUserId,
      contactId: c.contactId,
      customerIds: kids,
      kind: p.kind === 'request' ? 'weeklyRequest' : 'weeklyReminder',
      message: buildWeeklyFlex({
        kind: p.kind,
        settings: p.settings,
        week,
        deadline,
        names: kids.map((k) => children.get(k)?.name ?? ''),
        url: formUrl(p.liffId, p.facilityId),
      }),
      now: p.now,
      ref: week.weekKey,
    });
    if (r.ok) {
      sum.sent++;
      await countNotice(db, p.facilityId, week.weekKey, kids, p.now);
    } else {
      sum.stopped++;
    }
  }
  const last = p.settings.weeklyReminders.length;
  await reqRef(db, p.facilityId, week.weekKey).set(
    {
      weekKey: week.weekKey,
      days: week.days,
      deadlineAt: deadline,
      ...(p.kind === 'request'
        ? {requestSentAt: p.now, requestSent: sum.sent, requestStopped: sum.stopped}
        : {
            [`reminder${p.reminderNo ?? 1}At`]: p.now,
            [`reminder${p.reminderNo ?? 1}Sent`]: sum.sent,
            ...((p.reminderNo ?? 1) >= last ? {finalReminderAt: p.now} : {}),
          }),
      updatedAt: p.now,
    },
    {merge: true}
  );
  logger.info('[weekly] sent', {
    facilityId: p.facilityId,
    weekKey: week.weekKey,
    kind: p.kind,
    reminderNo: p.reminderNo ?? null,
    ...sum,
  });
  return sum;
}

/**
 * 10 分ごとの処理に足す仕事。設定の「週の依頼を使う」が無い・入力ページ（LIFF）の ID が無いときは
 * 何も挙げない（保護者に開けないボタンを送らない）。
 */
export function weeklyProvider(accessToken: string, liffId: string): TickJobProvider {
  return async (db, facilityId, settings, now) => {
    if (!settings.weeklyEnabled) return [];
    if (!LIFF_ID_RE.test(liffId)) {
      logger.warn('[weekly] LIFF_ID is not set; weekly request skipped', {facilityId});
      return [];
    }
    const week = targetWeekOf(now).weekKey;
    const jobs = [];
    if (dueWeekly(settings.weeklyRequest, now) !== null) {
      jobs.push({
        markId: `${week}_weeklyRequest`,
        kind: 'weeklyRequest',
        run: async () => {
          const r = await sendWeekly(db, {facilityId, settings, now, accessToken, liffId, kind: 'request'});
          return {sent: r.sent, stopped: r.stopped};
        },
      });
    }
    settings.weeklyReminders.forEach((wt, i) => {
      if (dueWeekly(wt, now) === null) return;
      jobs.push({
        markId: `${week}_weeklyReminder${i + 1}`,
        kind: 'weeklyReminder',
        run: async () => {
          const r = await sendWeekly(db, {
            facilityId,
            settings,
            now,
            accessToken,
            liffId,
            kind: 'reminder',
            reminderNo: i + 1,
          });
          return {sent: r.sent, stopped: r.stopped};
        },
      });
    });
    return jobs;
  };
}

// ── 入力ページ（LIFF）から呼ぶ ────────────────────────────────

/** ID トークンを確かめて本人の LINE の ID を返す（確かめられなければ null） */
export type IdTokenVerifier = (idToken: string) => Promise<string | null>;

/**
 * 本番の確かめ: LINE の「ID トークンを検証する」（POST https://api.line.me/oauth2/v2.1/verify）。
 * 宛先のチャネル（aud）が LINE ログインのチャネルと同じで、sub が LINE の ID の形のときだけ。
 */
export function lineIdTokenVerifier(
  channelId: string,
  fetchFn: typeof fetch = fetch
): IdTokenVerifier {
  return async (idToken) => {
    if (!/^[0-9]{6,16}$/.test(channelId)) return null;
    try {
      const res = await fetchFn('https://api.line.me/oauth2/v2.1/verify', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: new URLSearchParams({id_token: idToken, client_id: channelId}).toString(),
      });
      if (!res.ok) return null;
      const j = (await res.json()) as Record<string, unknown>;
      if (j.aud !== channelId || !isLineUserId(j.sub)) return null;
      if (typeof j.exp === 'number' && j.exp * 1000 < Date.now()) return null;
      return j.sub;
    } catch (e) {
      logger.warn('[weeklyForm] id token verify failed', {
        error: e instanceof Error ? e.message : String(e),
      });
      return null;
    }
  };
}

export interface WeeklyFormDeps {
  verify: IdTokenVerifier;
  /** 連絡先の印を作る塩（Messaging API のチャネルシークレット。lineWebhook と同じ） */
  channelSecret: string;
  liffId: string;
  /** LINE ログインのチャネルの ID が入っているか（無ければ本人を確かめられない） */
  loginConfigured: boolean;
  now?: Date;
}

export interface FormResponse {
  status: number;
  body: Record<string, unknown>;
}

export const MSG_FORM_NOT_CONFIGURED =
  '入力ページは準備中です。お手数ですが、施設へお電話でお知らせください。';
export const MSG_FORM_UNAUTHORIZED =
  'LINE で本人を確かめられませんでした。LINE のトークの画面から、入力ページを開き直してください。';
export const MSG_FORM_NOT_LINKED =
  'この LINE は施設とつながっていません。施設へお問い合わせください。';
export const MSG_FORM_CLOSED =
  'この週の入力は締め切りました。変更は施設へお電話ください。';
export const MSG_FORM_INVALID = '入力の内容を受け付けられませんでした。ページを開き直してください。';

const err = (status: number, error: string, message: string): FormResponse => ({
  status,
  body: {ok: false, error, message},
});

const FACILITY_RE = /^[A-Za-z0-9_-]{1,64}$/;
const ID_RE = /^[^/]{1,128}$/;

export interface TypeOption {
  id: string;
  name: string;
  /** 下校時刻（"14:25"。無ければ null） */
  dismissal: string | null;
}

const normName = (s: string | null) => (s ?? '').replace(/[\s　]+/g, ' ').trim();

/** 児童の学校の下校の型（学年のまとまりの下校時刻付き）。学校が無ければ空 */
function typesOf(
  child: Child,
  schools: Array<Record<string, unknown>> | null
): TypeOption[] {
  if (child.school === null || schools === null) return [];
  const s = schools.find((x) => normName(str(x.name)) === normName(child.school));
  if (!s) return [];
  const types = (Array.isArray(s.types) ? s.types : [])
    .filter((t): t is Record<string, unknown> => t !== null && typeof t === 'object')
    .filter((t) => typeof t.id === 'string' && (t.id as string).length > 0)
    .map((t) => ({id: t.id as string, name: str(t.name) ?? ''}));
  const bands = (Array.isArray(s.bands) ? s.bands : []).filter(
    (b): b is Record<string, unknown> => b !== null && typeof b === 'object'
  );
  const band =
    bands
      .slice(1)
      .find((b) => Array.isArray(b.grades) && child.grade !== null && b.grades.includes(child.grade)) ??
    bands[0];
  const times = (band?.times ?? {}) as Record<string, unknown>;
  return types.map((t) => ({...t, dismissal: normTime(times[t.id])}));
}

const TIME_RE = /^([01]?\d|2[0-3]):([0-5]\d)$/;
function normTime(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  const m = TIME_RE.exec(v.trim());
  return m ? `${m[1].padStart(2, '0')}:${m[2]}` : null;
}

export interface DayInput {
  date: string;
  use: boolean;
  typeId: string | null;
  typeName: string | null;
  time: string | null;
  /** お迎え場所（使う日で、保護者が選んだときだけ。無ければ「指定なし」） */
  pickup?: PickupValue;
  /** その場所の呼び名の写し（申請したときの呼び名） */
  pickupLabel?: string;
}

/** 「先週と同じ」: 今の週の提出 → 今の週の予定 → 利用曜日 を、来週の同じ曜日に写す */
async function lastWeekOf(
  db: Firestore,
  facilityId: string,
  child: Child,
  cur: TargetWeek,
  target: TargetWeek,
  types: TypeOption[]
): Promise<DayInput[]> {
  const sub = await db
    .collection(subCol(facilityId))
    .doc(submissionId(cur.weekKey, child.customerId))
    .get();
  const sd = sub.exists ? (sub.data() as Record<string, unknown>) : null;
  if (sd?.status === 'submitted' && Array.isArray(sd.days)) {
    const prev = sd.days as Array<Record<string, unknown>>;
    return target.days.map((date, i) => {
      const p = prev.find((x) => x.date === cur.days[i]);
      const t = types.find((x) => x.id === p?.typeId);
      const d: DayInput = {
        date,
        use: p?.use === true,
        typeId: p?.use === true && t ? t.id : null,
        typeName: p?.use === true && t ? t.name : null,
        time: p?.use === true ? normTime(p?.time) : null,
      };
      // 先週の申請のお迎え場所（今も登録のあるものだけ。無ければページがふだんの場所にする）
      const pk = p?.use === true ? readPickup(p?.pickup, child.places ?? []) : undefined;
      if (pk !== undefined && pk !== null) d.pickup = pk;
      return d;
    });
  }
  const entries = await Promise.all(
    cur.days.map((d) =>
      db
        .collection(facilityCol(facilityId, 'scheduleEntries'))
        .doc(`${d}_${child.customerId}`)
        .get()
    )
  );
  if (entries.some((e) => e.exists)) {
    return target.days.map((date, i) => {
      const e = entries[i].exists ? (entries[i].data() as Record<string, unknown>) : null;
      const use = e !== null && (e.status === 'planned' || e.status === 'additional' || e.status === undefined);
      return {date, use, typeId: null, typeName: null, time: use ? normTime(e?.pickupTime) : null};
    });
  }
  return target.days.map((date, i) => ({
    date,
    use: child.regularDays.includes(i + 1),
    typeId: null,
    typeName: null,
    time: null,
  }));
}

/**
 * 入力ページの問い合わせ（action: config / load / submit）。
 * 本人は ID トークンを LINE の側で確かめて決める。事業所 f は連絡先を引く手がかりで、
 * その事業所に本人の連絡先が無ければ断る。
 */
export async function handleWeeklyForm(
  db: Firestore,
  raw: unknown,
  deps: WeeklyFormDeps
): Promise<FormResponse> {
  const now = deps.now ?? new Date();
  const body = (raw !== null && typeof raw === 'object' ? raw : {}) as Record<string, unknown>;
  const configured = LIFF_ID_RE.test(deps.liffId) && deps.loginConfigured;
  if (body.action === 'config') {
    return {
      status: 200,
      body: configured
        ? {ok: true, configured: true, liffId: deps.liffId}
        : {ok: true, configured: false, message: MSG_FORM_NOT_CONFIGURED},
    };
  }
  if (body.action !== 'load' && body.action !== 'submit') {
    return err(400, 'invalid', MSG_FORM_INVALID);
  }
  if (!configured) return err(503, 'not_configured', MSG_FORM_NOT_CONFIGURED);
  const idToken = typeof body.idToken === 'string' ? body.idToken : '';
  if (idToken.length === 0 || idToken.length > 4096) {
    return err(401, 'unauthorized', MSG_FORM_UNAUTHORIZED);
  }
  const userId = await deps.verify(idToken);
  if (userId === null || !isLineUserId(userId)) {
    return err(401, 'unauthorized', MSG_FORM_UNAUTHORIZED);
  }
  const f = typeof body.f === 'string' ? body.f : '';
  if (!FACILITY_RE.test(f)) return err(403, 'not_linked', MSG_FORM_NOT_LINKED);

  // 本人の連絡先（文書の名前は LINE の ID の伏せた印）
  const contactId = hashLineUserId(userId, deps.channelSecret);
  const cs = await db
    .collection(facilityCol(f, FACILITY_LINE_COLLECTIONS.lineContacts))
    .doc(contactId)
    .get();
  const cd = cs.exists ? (cs.data() as Record<string, unknown>) : null;
  if (cd === null || cd.lineUserId !== userId || cd.blocked === true) {
    return err(403, 'not_linked', MSG_FORM_NOT_LINKED);
  }
  // 自分の児童（つながっていて、在籍中）だけ
  const mine = new Map<string, Child>();
  for (const k of Array.isArray(cd.childIds) ? cd.childIds : []) {
    if (typeof k !== 'string' || !ID_RE.test(k)) continue;
    const c = await db.collection(facilityCol(f, 'customers')).doc(k).get();
    const x = c.exists ? (c.data() as Record<string, unknown>) : null;
    if (x === null || x.isActive !== true) continue;
    const places = placesOf(x);
    mine.set(k, {
      customerId: k,
      name: str(x.name) ?? '',
      school: str(x.school),
      grade: str(x.grade),
      regularDays: Array.isArray(x.regularDays)
        ? (x.regularDays as unknown[]).filter((n): n is number => typeof n === 'number')
        : [],
      places,
      usual: usualOf(x, places),
    });
  }
  if (mine.size === 0) return err(403, 'not_linked', MSG_FORM_NOT_LINKED);

  const sref = await db.collection(facilityCol(f, 'settings')).doc('app').get();
  const settings = sanitizeLineAutomation(
    ((sref.exists ? sref.data() : {}) as Record<string, unknown>).lineAutomation
  );
  const target = targetWeekOf(now);
  const deadline = deadlineOf(settings, now);
  const late = now.getTime() > deadline.getTime();
  const schools = await readSchools(db, f, [...mine.values()]);
  const typesBy = new Map<string, TypeOption[]>();
  for (const c of mine.values()) typesBy.set(c.customerId, typesOf(c, schools));

  if (body.action === 'load') {
    const cur = currentWeekOf(now);
    const children = [];
    for (const c of mine.values()) {
      const types = typesBy.get(c.customerId) ?? [];
      const s = await db.collection(subCol(f)).doc(submissionId(target.weekKey, c.customerId)).get();
      const sd = s.exists ? (s.data() as Record<string, unknown>) : null;
      children.push({
        customerId: c.customerId,
        name: c.name,
        types,
        // お迎え場所（番号と呼び名だけ）と、ふだんのお迎え先
        places: c.places ?? [],
        usual: c.usual ?? null,
        submitted: sd?.status === 'submitted',
        submittedAt: sd?.status === 'submitted' ? toIso(sd.submittedAt) : null,
        late: sd?.status === 'submitted' ? sd.late === true : false,
        days: sd?.status === 'submitted' && Array.isArray(sd.days) ? sd.days : null,
        lastWeek: await lastWeekOf(db, f, c, cur, target, types),
      });
    }
    return {
      status: 200,
      body: {
        ok: true,
        week: {
          weekKey: target.weekKey,
          days: target.days.map((d) => ({date: d, label: dayLabel(d)})),
        },
        deadline: deadline.toISOString(),
        deadlineLabel: deadlineLabel(deadline),
        late,
        children,
      },
    };
  }

  // ── submit ──
  if (body.w !== target.weekKey) return err(409, 'closed', MSG_FORM_CLOSED);
  const list = Array.isArray(body.children) ? body.children : null;
  if (list === null || list.length === 0 || list.length > 10) {
    return err(400, 'invalid', MSG_FORM_INVALID);
  }
  const parsed: Array<{child: Child; days: DayInput[]}> = [];
  const seen = new Set<string>();
  for (const item of list) {
    const o = (item !== null && typeof item === 'object' ? item : {}) as Record<string, unknown>;
    const cid = typeof o.customerId === 'string' ? o.customerId : '';
    const child = mine.get(cid);
    // ほかの家庭の児童・つながっていない児童は 1 人でもあれば全体を断る
    if (child === undefined) return err(403, 'forbidden', MSG_FORM_NOT_LINKED);
    if (seen.has(cid)) return err(400, 'invalid', MSG_FORM_INVALID);
    seen.add(cid);
    const days = parseDays(o.days, target, typesBy.get(cid) ?? [], child.places ?? []);
    if (days === null) return err(400, 'invalid', MSG_FORM_INVALID);
    parsed.push({child, days});
  }

  await db.runTransaction(async (tx) => {
    const refs = parsed.map((x) =>
      db.collection(subCol(f)).doc(submissionId(target.weekKey, x.child.customerId))
    );
    const snaps: Array<{exists: boolean; data: () => unknown}> = [];
    for (const r of refs) snaps.push(await tx.get(r));
    parsed.forEach((x, i) => {
      const prev = snaps[i].exists ? (snaps[i].data() as Record<string, unknown>) : {};
      const hist = Array.isArray(prev.history) ? (prev.history as unknown[]) : [];
      tx.set(refs[i], {
        weekKey: target.weekKey,
        customerId: x.child.customerId,
        customerName: x.child.name,
        status: 'submitted',
        submittedAt: now,
        late,
        days: x.days,
        submittedBy: contactId,
        revision: (typeof prev.revision === 'number' ? prev.revision : 0) + 1,
        noticeCount: typeof prev.noticeCount === 'number' ? prev.noticeCount : 0,
        lastNoticeAt: prev.lastNoticeAt ?? null,
        history: [
          ...hist,
          {at: now, event: prev.status === 'submitted' ? 'resubmitted' : 'submitted', late, by: contactId},
        ].slice(-20),
        // 段3-B: 職員の承認と、結果の知らせは残す（出し直しで「承認待ち」に戻るのは、
        // approval.revision が新しい revision より古くなるため。前に入れた予定はそのまま）
        approval: prev.approval ?? null,
        resultNotice: prev.resultNotice ?? null,
        createdAt: prev.createdAt ?? now,
        ...sysStamp(now),
      });
    });
  });
  await writeLineLog(db, f, {
    direction: 'in',
    kind: 'weeklySubmit',
    customerIds: parsed.map((x) => x.child.customerId),
    contactId,
    status: late ? 'submitted_late' : 'submitted',
    at: now,
    ref: target.weekKey,
  });
  logger.info('[weeklyForm] submitted', {facilityId: f, weekKey: target.weekKey, children: parsed.length, late});
  return {
    status: 200,
    body: {ok: true, late, submittedAt: now.toISOString(), weekKey: target.weekKey},
  };
}

async function readSchools(
  db: Firestore,
  facilityId: string,
  children: Child[]
): Promise<Array<Record<string, unknown>> | null> {
  const names = [...new Set(children.map((c) => normName(c.school)).filter((n) => n.length > 0))];
  if (names.length === 0) return null;
  const out: Array<Record<string, unknown>> = [];
  for (const n of names) {
    const q = await db.collection(facilityCol(facilityId, 'schools')).where('name', '==', n).get();
    for (const d of q.docs) out.push(d.data() as Record<string, unknown>);
  }
  return out;
}

function toIso(v: unknown): string | null {
  if (v instanceof Date) return v.toISOString();
  if (v !== null && typeof v === 'object' && 'toDate' in v) {
    const f = (v as {toDate: () => Date}).toDate;
    if (typeof f === 'function') return f.call(v).toISOString();
  }
  return null;
}

/**
 * 日ごとの入力を確かめる（来週の月〜土がちょうど 1 回ずつ。型はその児童の学校のものだけ。
 * お迎え場所は、その児童に登録のある番号かお迎えなしだけ。無ければ指定なし）
 */
export function parseDays(
  raw: unknown,
  target: TargetWeek,
  types: TypeOption[],
  places: PlaceOption[] = []
): DayInput[] | null {
  if (!Array.isArray(raw) || raw.length !== target.days.length) return null;
  const out: DayInput[] = [];
  for (const date of target.days) {
    const found = raw.filter(
      (x) => x !== null && typeof x === 'object' && (x as Record<string, unknown>).date === date
    );
    if (found.length !== 1) return null;
    const o = found[0] as Record<string, unknown>;
    if (typeof o.use !== 'boolean') return null;
    const pickup = readPickup(o.pickup, places);
    if (pickup === null) return null; // 登録の無い番号・形の違う値
    if (!o.use) {
      out.push({date, use: false, typeId: null, typeName: null, time: null});
      continue;
    }
    let typeId: string | null = null;
    let typeName: string | null = null;
    if (o.typeId !== undefined && o.typeId !== null) {
      const t = types.find((x) => x.id === o.typeId);
      if (!t) return null;
      typeId = t.id;
      typeName = t.name;
    }
    let time: string | null = null;
    if (o.time !== undefined && o.time !== null && o.time !== '') {
      time = normTime(o.time);
      if (time === null) return null;
    }
    if (typeId !== null && time !== null) return null; // 型か時刻のどちらか
    const day: DayInput = {date, use: true, typeId, typeName, time};
    if (pickup !== undefined) {
      day.pickup = pickup;
      day.pickupLabel = pickupLabelOf(places, pickup);
    }
    out.push(day);
  }
  return out;
}

// ── 職員の手での送り直し（Callable）──────────────────────────

export interface WeeklyResendOutput {
  sent: number;
  /** 今日すでに送った保護者 */
  skipped: number;
  stopped: number;
}

export async function handleWeeklyResend(
  req: CallableRequest<unknown>,
  db: Firestore,
  accessToken: string,
  liffId: string,
  now: Date = new Date()
): Promise<WeeklyResendOutput> {
  if (!req.auth || !req.auth.uid) {
    throw new HttpsError('unauthenticated', 'ログインが必要です。再度サインインしてください。');
  }
  const d = (req.data ?? {}) as Record<string, unknown>;
  const customerId = typeof d.customerId === 'string' ? d.customerId.trim() : '';
  if (!ID_RE.test(customerId)) throw new HttpsError('invalid-argument', 'customerId が不正です。');
  const membership = await getValidMembership(db, req.auth.uid);
  if (!membership) {
    throw new HttpsError('permission-denied', 'このアカウントは事業所に登録されていません。');
  }
  const facilityId = membership.facilityId;
  const sref = await db.collection(facilityCol(facilityId, 'settings')).doc('app').get();
  const settings = sanitizeLineAutomation(
    ((sref.exists ? sref.data() : {}) as Record<string, unknown>).lineAutomation
  );
  if (!settings.enabled || !settings.weeklyEnabled) {
    throw new HttpsError('failed-precondition', '週の依頼が「使わない」設定のため送りません。');
  }
  if (!LIFF_ID_RE.test(liffId)) {
    throw new HttpsError('failed-precondition', '入力ページ（LIFF）の準備ができていないため送りません。');
  }
  const cs = await db.collection(facilityCol(facilityId, 'customers')).doc(customerId).get();
  const cx = cs.exists ? (cs.data() as Record<string, unknown>) : null;
  if (cx === null || cx.isActive !== true) {
    throw new HttpsError('not-found', '在籍中の児童が見つかりません。');
  }
  const child: Child = {
    customerId,
    name: str(cx.name) ?? '',
    school: null,
    grade: null,
    regularDays: [],
  };
  const children = new Map([[customerId, child]]);
  const contacts = await linkedContacts(db, facilityId, children);
  const week = targetWeekOf(now);
  const subs = await ensureSubmissions(
    db,
    facilityId,
    week.weekKey,
    children,
    new Set(contacts.size > 0 ? [customerId] : []),
    now
  );
  if (subs.get(customerId)?.status === 'submitted') {
    throw new HttpsError('failed-precondition', '提出済みのため送りません。');
  }
  if (contacts.size === 0) {
    throw new HttpsError('failed-precondition', 'LINE とつながっていないため送れません。');
  }
  const deadline = deadlineOf(settings, now);
  const today = todayKeyJst(now);
  const out: WeeklyResendOutput = {sent: 0, skipped: 0, stopped: 0};
  for (const c of contacts.values()) {
    const mark = db
      .collection(facilityCol(facilityId, FACILITY_LINE_COLLECTIONS.weeklyResendMarks))
      .doc(`${today}_${c.contactId}`);
    try {
      await mark.create({date: today, contactId: c.contactId, customerId, at: now, byUid: req.auth.uid});
    } catch (e) {
      const code = (e as {code?: unknown}).code;
      if (code === 6 || code === 'already-exists' || /ALREADY_EXISTS/.test(String(e))) {
        out.skipped++;
        continue;
      }
      throw e;
    }
    const r = await pushCounted(db, {
      facilityId,
      accessToken,
      lineUserId: c.lineUserId,
      contactId: c.contactId,
      customerIds: [customerId],
      kind: 'weeklyResend',
      message: buildWeeklyFlex({
        kind: 'resend',
        settings,
        week,
        deadline,
        names: [child.name],
        url: formUrl(liffId, facilityId),
      }),
      now,
      ref: week.weekKey,
    });
    if (r.ok) {
      out.sent++;
      await countNotice(db, facilityId, week.weekKey, [customerId], now);
    } else {
      out.stopped++;
      await mark.delete(); // 送れなかったときは、今日もう一度押せるように
    }
  }
  logger.info('[weeklyResend] done', {facilityId, weekKey: week.weekKey, ...out});
  return out;
}
