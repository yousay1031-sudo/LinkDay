/**
 * LinkDay Cloud Functions 共通設定
 *
 * 【セキュリティ最重要】
 * LINE のチャネルアクセストークン / チャネルシークレットは
 * Secret Manager（firebase functions secrets）にのみ保持する。
 *   - ソースコードに literal で書かない
 *   - クライアント（Flutter）へ返さない
 *   - ログに出さない（マスク関数 maskSecret を使う）
 *
 * secrets の設定コマンドは docs/line_official_account_setup.md 参照。
 */
import {defineSecret, defineString} from 'firebase-functions/params';

/** デプロイリージョン（東京） */
export const REGION = 'asia-northeast1';

/**
 * LINE Messaging API チャネルアクセストークン（長期）
 * 設定: firebase functions:secrets:set LINE_CHANNEL_ACCESS_TOKEN
 */
export const LINE_CHANNEL_ACCESS_TOKEN = defineSecret(
  'LINE_CHANNEL_ACCESS_TOKEN'
);

/**
 * LINE チャネルシークレット（webhook 署名検証用）
 * 設定: firebase functions:secrets:set LINE_CHANNEL_SECRET
 */
export const LINE_CHANNEL_SECRET = defineSecret('LINE_CHANNEL_SECRET');

/**
 * 段3-A: 保護者の入力ページ（LIFF）の ID（例 "1234567890-AbcdEfgh"。秘密ではない）。
 * コードには書かず、反映のときに functions/.env.<プロジェクト> で渡す（無ければ空）。
 * 空のあいだは週の依頼を送らず、入力ページは「準備中」と出して止まる。
 */
export const LIFF_ID = defineString('LIFF_ID', {default: ''});

/**
 * 段3-A: LINE ログインのチャネルの ID（ID トークンを確かめるときの client_id。秘密ではない）。
 * コードには書かず、反映のときに functions/.env.<プロジェクト> で渡す（無ければ空）。
 */
export const LINE_LOGIN_CHANNEL_ID = defineString('LINE_LOGIN_CHANNEL_ID', {default: ''});

/** Firestore コレクション名 */
export const COLLECTIONS = {
  /** LINE 連携済み（customerId ↔ lineUserId） */
  lineLinkage: 'line_linkage',
  /** 連携コード（6桁英数・有効期限7日） */
  linkingCodes: 'linking_codes',
  /** 通知送信ログ（冪等キー兼用） */
  notificationLogs: 'notification_logs',
  /** 空き枠（先着1名の応募受付・Day 13） */
  slots: 'slots',
  /** webhook 冪等キー（同一 webhookEventId の二重処理を防ぐ・Day 13） */
  webhookProcessed: 'webhook_processed',
  /** 枠の状態変化の監査ログ（Day 13） */
  slotAudit: 'slot_audit',
  /**
   * 枠ごとの管理者通知先（Day 15）。
   * 生の LINE userId を持つため client からは read/write とも全面拒否。
   */
  slotAdminTargets: 'slot_admin_targets',
} as const;

/**
 * 空き枠の受付期限（枠の作成時刻からの既定値）
 *
 * 通知を送った当日の送迎手配に間に合わせる必要があるため、
 * 無期限に応募を受け付けない。期限切れの枠は status='expired' 相当として扱う
 * （バッチで書き換えず、読み出し時に expiresAt を見て判定する）。
 */
export const SLOT_TTL_HOURS = 6;

/** 受付期限として許可する範囲（時間）。範囲外はサーバー側で丸める */
export const SLOT_TTL_MIN_HOURS = 1;
export const SLOT_TTL_MAX_HOURS = 24;

/**
 * クライアントから渡された受付期限（時間）を安全な値に正規化する。
 *
 * AppSettings（端末側）から変更可能にしたが、クライアント入力は信用しない。
 *  - 未指定 / 数値でない / NaN / Infinity → 既定値（SLOT_TTL_HOURS）
 *  - 小数 → 切り捨て
 *  - 範囲外 → 1〜24 に丸める（極端に長い受付で枠が塞がるのを防ぐ）
 */
export function clampSlotTtlHours(v: unknown): number {
  if (typeof v !== 'number' || !Number.isFinite(v)) return SLOT_TTL_HOURS;
  const n = Math.floor(v);
  if (n < SLOT_TTL_MIN_HOURS) return SLOT_TTL_MIN_HOURS;
  if (n > SLOT_TTL_MAX_HOURS) return SLOT_TTL_MAX_HOURS;
  return n;
}

/** webhook 冪等レコードの保持期間（LINE の再送期間より十分長く取る） */
export const WEBHOOK_PROCESSED_TTL_HOURS = 24;

/**
 * 秘匿値をログ用にマスクする（先頭4文字のみ・残りは長さだけ）
 * トークンそのものは絶対にログへ出さない。
 */
export function maskSecret(value: string | undefined): string {
  if (!value) return '(unset)';
  if (value.length <= 4) return '****';
  return `${value.slice(0, 4)}****(len=${value.length})`;
}

/**
 * 段3-0（2026-12-09）: 事業所の下に置く LINE の保存先（facilities/{事業所}/…）。
 * どれも Functions（Admin SDK）だけが書く。アプリからの読み書きは firestore.rules の専用のルールで決める。
 */
export const FACILITY_LINE_COLLECTIONS = {
  /** 保護者 1 人に 1 文書（文書の名前は LINE の ID の伏せた印）。生の LINE の ID はここだけ。アプリは読めない */
  lineContacts: 'lineContacts',
  /** 児童ごとの「連携しているか」（文書の名前は児童）。アプリは読むだけ */
  lineLinkStatus: 'lineLinkStatus',
  /** 送ったものと返事の履歴（連絡先は伏せた印）。アプリは読むだけ */
  lineMessageLog: 'lineMessageLog',
  /** 送る回の印（二重送信を防ぐ。文書の名前が回）。アプリは読むだけ */
  lineSendMarks: 'lineSendMarks',
  /** 月の通数（文書の名前は YYYY-MM。日本時間の月）。アプリは読むだけ */
  lineUsage: 'lineUsage',
  /**
   * 段3-C: 当日の確認（文書の名前は {YYYY-MM-DD}_{児童}）。Functions が書く。
   * 職員は「電話で確認した」「電話で中止」の欄だけ書ける（firestore.rules）
   */
  pickupConfirmations: 'pickupConfirmations',
  /**
   * 段3-C: 保護者が 2 人いる児童の、当日の確認を送る保護者（文書の名前は児童。連絡先の印だけ）。
   * 職員が担当者の記録付きで書く。無ければ最初に連携した保護者
   */
  lineConfirmTargets: 'lineConfirmTargets',
  /** 段3-A: 週の依頼（文書の名前は週のキー。期日・送った回）。Functions だけが書く。アプリは読むだけ */
  weeklyRequests: 'weeklyRequests',
  /**
   * 段3-A: 週の提出（文書の名前は {週}_{児童}）。保護者の申請（入力ページ）は Functions だけが書く。
   * アプリは読むだけ（承認の欄は次の段）
   */
  weeklySubmissions: 'weeklySubmissions',
  /** 段3-A: 職員の手での送り直しの印（{日}_{連絡先}。1 人 1 日 1 回）。Functions だけが書く */
  weeklyResendMarks: 'weeklyResendMarks',
} as const;

/** 事業所の下の保存先のパス */
export const facilityCol = (facilityId: string, col: string): string =>
  `facilities/${facilityId}/${col}`;

/** 設定の文書（アプリの FsPaths.settings / settingsDocId と同じ） */
export const SETTINGS_DOC = (facilityId: string): string =>
  `facilities/${facilityId}/settings/app`;

/** 月の通数の上限の既定値（ライトプランは 5,000 通。余裕を残して止める） */
export const DEFAULT_MONTHLY_LINE_LIMIT = 4500;
