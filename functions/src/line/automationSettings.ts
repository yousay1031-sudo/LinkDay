/**
 * 保護者への LINE の自動送信の設定（段3-0。2026-12-09）
 *
 * 設定の文書（facilities/{事業所}/settings/app）の `lineAutomation` に置く。
 * アプリ（職員）が書く値なので信用しない。読むたびに [sanitizeLineAutomation] で丸める。
 * アプリの lib/models/line_automation_settings.dart と同じ決まり（既定値・範囲）にする。
 */
import {DEFAULT_MONTHLY_LINE_LIMIT} from '../config';

/** 曜日と時刻（1=月〜7=日、"HH:mm" 日本時間） */
export interface WeeklyTime {
  weekday: number;
  time: string;
}

export interface LineAutomationSettings {
  /** 自動送信を使うか（既定は使わない。職員が設定で入れる） */
  enabled: boolean;
  /**
   * 週の依頼を使うか（段3-A。既定は使わない。enabled と両方 true のときだけ送る）
   */
  weeklyEnabled: boolean;
  /** 週の入力の依頼を送る曜日と時刻（既定: 土 19:00） */
  weeklyRequest: WeeklyTime;
  /** 未入力の保護者へもう一度知らせる曜日と時刻（既定: 土 21:00・日 18:00。最大 3 つ） */
  weeklyReminders: WeeklyTime[];
  /** 週の入力の期日（既定: 日 21:00） */
  weeklyDeadline: WeeklyTime;
  /** 当日の確認を使うか（段3-C。既定は使わない。enabled と両方 true のときだけ送る） */
  dayConfirmEnabled: boolean;
  /** 当日の確認を送る時刻（既定 11:00） */
  dayConfirmTime: string;
  /** 当日の確認の再送の間隔（分。既定 60） */
  dayConfirmResendIntervalMinutes: number;
  /** 当日の確認の再送の回数（既定 1。0 で再送しない） */
  dayConfirmResendCount: number;
  /** 「はい」「いいえ」を選び直せるのは、お迎えの何分前まで（既定 60） */
  dayConfirmChangeCutoffMinutes: number;
  /**
   * お迎えの時刻が無い児童（お迎えなし・時刻が未設定）の締め切りの時刻（段3-C。既定 13:00）。
   * この時刻までは「はい」「いいえ」を選び直せる
   */
  dayConfirmNoTimeCutoff: string;
  /** 文面 */
  templates: LineTemplates;
  /** 月の通数の上限（これを超えそうなら送らずに止める。既定 4,500） */
  monthlyLimit: number;
}

export interface LineTemplates {
  weeklyRequest: string;
  weeklyReminder: string;
  dayConfirm: string;
  /** お迎えの時刻が無い児童（お迎えなし・時刻が未設定）への当日の確認（段3-C） */
  dayConfirmNoTime: string;
  cancelConfirm: string;
  policy: string;
  /** 承認の結果、申請と違うところ（見送り・直し）があったときの知らせ（段3-B） */
  weeklyResult: string;
}

export const DEFAULT_TEMPLATES: LineTemplates = {
  weeklyRequest:
    '来週の利用予定日と、その日の時間割を入力してください。\n期日: {deadline}',
  weeklyReminder:
    '来週の利用予定がまだ入力されていません。\n期日: {deadline}',
  dayConfirm:
    '本日ご利用予定です。{time}にお迎えに上がる予定ですが、よろしいでしょうか。',
  dayConfirmNoTime: '本日ご利用予定です。ご利用でよろしいでしょうか。',
  cancelConfirm: '本当によろしいですか。本日のご利用は中止となります。',
  policy: '当日の中止や不在は、保護者さまのご責任となります。',
  weeklyResult:
    '来週の利用予定を施設で確かめました。申請と違うところがありますので、ご確認ください。\nご不明な点は施設へお電話ください。',
};

export const LIMITS = {
  templateMaxLength: 1000,
  maxReminders: 3,
  resendInterval: {min: 15, max: 240, step: 5},
  resendCount: {min: 0, max: 3},
  changeCutoff: {min: 0, max: 240, step: 5},
  monthlyLimit: {min: 0, max: 30000},
} as const;

export const DEFAULT_LINE_AUTOMATION: LineAutomationSettings = {
  enabled: false,
  weeklyRequest: {weekday: 6, time: '19:00'},
  weeklyReminders: [
    {weekday: 6, time: '21:00'},
    {weekday: 7, time: '18:00'},
  ],
  weeklyDeadline: {weekday: 7, time: '21:00'},
  weeklyEnabled: false,
  dayConfirmEnabled: false,
  dayConfirmTime: '11:00',
  dayConfirmResendIntervalMinutes: 60,
  dayConfirmResendCount: 1,
  dayConfirmChangeCutoffMinutes: 60,
  dayConfirmNoTimeCutoff: '13:00',
  templates: DEFAULT_TEMPLATES,
  monthlyLimit: DEFAULT_MONTHLY_LINE_LIMIT,
};

const TIME_RE = /^([01]?\d|2[0-3]):([0-5]\d)$/;

/** "H:mm" / "HH:mm" → "HH:mm"。正しくなければ null */
export function normalizeTime(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  const m = TIME_RE.exec(v.trim());
  if (!m) return null;
  return `${m[1].padStart(2, '0')}:${m[2]}`;
}

function intIn(
  v: unknown,
  r: {min: number; max: number; step?: number},
  fallback: number
): number {
  if (typeof v !== 'number' || !Number.isFinite(v)) return fallback;
  let n = Math.round(v);
  if (r.step) n = Math.round(n / r.step) * r.step;
  return Math.min(r.max, Math.max(r.min, n));
}

function weeklyTime(v: unknown, fallback: WeeklyTime): WeeklyTime {
  if (v === null || typeof v !== 'object') return {...fallback};
  const o = v as Record<string, unknown>;
  const wd =
    typeof o.weekday === 'number' &&
    Number.isInteger(o.weekday) &&
    o.weekday >= 1 &&
    o.weekday <= 7
      ? o.weekday
      : fallback.weekday;
  return {weekday: wd, time: normalizeTime(o.time) ?? fallback.time};
}

function template(v: unknown, fallback: string): string {
  if (typeof v !== 'string') return fallback;
  const t = v.trim();
  if (t.length === 0) return fallback;
  return t.slice(0, LIMITS.templateMaxLength);
}

/** 設定の値を丸める（無い・おかしい値は既定値） */
export function sanitizeLineAutomation(raw: unknown): LineAutomationSettings {
  const d = DEFAULT_LINE_AUTOMATION;
  if (raw === null || typeof raw !== 'object') {
    return {
      ...d,
      weeklyReminders: d.weeklyReminders.map((x) => ({...x})),
      templates: {...d.templates},
    };
  }
  const o = raw as Record<string, unknown>;
  const reminders = Array.isArray(o.weeklyReminders)
    ? o.weeklyReminders
        .slice(0, LIMITS.maxReminders)
        .map((x) => weeklyTime(x, d.weeklyReminders[0]))
    : d.weeklyReminders.map((x) => ({...x}));
  const t =
    o.templates !== null && typeof o.templates === 'object'
      ? (o.templates as Record<string, unknown>)
      : {};
  return {
    enabled: o.enabled === true,
    weeklyRequest: weeklyTime(o.weeklyRequest, d.weeklyRequest),
    weeklyReminders: reminders,
    weeklyDeadline: weeklyTime(o.weeklyDeadline, d.weeklyDeadline),
    weeklyEnabled: o.weeklyEnabled === true,
    dayConfirmEnabled: o.dayConfirmEnabled === true,
    dayConfirmTime: normalizeTime(o.dayConfirmTime) ?? d.dayConfirmTime,
    dayConfirmResendIntervalMinutes: intIn(
      o.dayConfirmResendIntervalMinutes,
      LIMITS.resendInterval,
      d.dayConfirmResendIntervalMinutes
    ),
    dayConfirmResendCount: intIn(
      o.dayConfirmResendCount,
      LIMITS.resendCount,
      d.dayConfirmResendCount
    ),
    dayConfirmChangeCutoffMinutes: intIn(
      o.dayConfirmChangeCutoffMinutes,
      LIMITS.changeCutoff,
      d.dayConfirmChangeCutoffMinutes
    ),
    dayConfirmNoTimeCutoff:
      normalizeTime(o.dayConfirmNoTimeCutoff) ?? d.dayConfirmNoTimeCutoff,
    templates: {
      weeklyRequest: template(t.weeklyRequest, d.templates.weeklyRequest),
      weeklyReminder: template(t.weeklyReminder, d.templates.weeklyReminder),
      dayConfirm: template(t.dayConfirm, d.templates.dayConfirm),
      dayConfirmNoTime: template(t.dayConfirmNoTime, d.templates.dayConfirmNoTime),
      cancelConfirm: template(t.cancelConfirm, d.templates.cancelConfirm),
      policy: template(t.policy, d.templates.policy),
      weeklyResult: template(t.weeklyResult, d.templates.weeklyResult),
    },
    monthlyLimit: intIn(o.monthlyLimit, LIMITS.monthlyLimit, d.monthlyLimit),
  };
}
