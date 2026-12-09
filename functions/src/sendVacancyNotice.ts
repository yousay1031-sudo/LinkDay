/**
 * sendVacancyNotice — 空き枠 LINE 通知（Callable Function）
 *
 * 【設計の最重要方針】
 * 1. 認証必須: Firebase Auth の ID トークンが無いリクエストは
 *    HttpsError('unauthenticated') で拒否する。
 * 2. 冪等: 同一 date + customerId には二度送らない。
 *    notification_logs/{date}_{customerId} を Firestore の
 *    `create`（存在したら失敗）で先に予約してから送信するため、
 *    同時実行（ダブルクリック・2端末同時）でも二重送信にならない。
 * 3. 誤送信防止: lineUserId の形式検証（U + 32桁 hex）を通らない宛先は
 *    送信せず invalid として返す。
 * 4. 秘匿: チャネルアクセストークンは Secret Manager から読み、
 *    レスポンス・ログ・Firestore には一切含めない。
 */
import {HttpsError, type CallableRequest} from 'firebase-functions/v2/https';
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {COLLECTIONS, clampSlotTtlHours} from './config';
import {LINE_TEXT_MAX_LENGTH, maskUserId} from './line/client';
import {buildVacancyFlexMessage} from './slotMessage';
import {
  appendNotified,
  createSlotIfAbsent,
  hashLineUserId,
  makeSlotId,
  saveAdminTarget,
  type NotifiedEntry,
} from './slots';
import {getValidMembership} from './account/membership';
import {resolveRecipients} from './line/contacts';
import {pushCounted} from './line/usage';

/** 二重送信の記録（notification_logs/{日付}_{児童}） */
const logRefOf = (db: Firestore, date: string, customerId: string) =>
  db.collection(COLLECTIONS.notificationLogs).doc(`${date}_${customerId}`);

/** 通知の宛先 1 件 */
export interface Recipient {
  customerId: string;
  /**
   * 送り先の LINE の ID。段3-0 から、アプリから渡された値は使わない
   * （[handleSendVacancyNotice] が事業所のつながりから引き直して入れる）。
   */
  lineUserId: string;
  childName: string;
  /** 段3-0: 連絡先の伏せた印（つながりから引いたとき） */
  contactId?: string;
  /** 段3-0: 送れない理由（連携していない・この事業所の児童ではない） */
  unavailable?: 'not_linked' | 'not_enrolled';
}

/** Callable の入力 */
export interface SendVacancyNoticeInput {
  /** 対象日（YYYY-MM-DD） */
  date: string;
  recipients: Recipient[];
  message: string;
  /**
   * Day 13: 欠席した児童の customerId（空き枠の出所）
   *
   * 指定された場合のみ「応募する」ボタン付きの Flex を送る。
   * 未指定なら従来どおりテキストのみ（後方互換）。
   */
  sourceAbsentCustomerId?: string;
  /**
   * Day 14: 応募の受付期限（時間）。AppSettings.slotTtlHours から渡る。
   * 未指定・不正値は既定 6 時間、範囲外は 1〜24 に丸める（clampSlotTtlHours）。
   * 既に枠がある日の追加送信では、最初に決めた期限を維持する（延長しない）。
   */
  slotTtlHours?: number;
  /**
   * Day 15: 管理者の LINE userId（AppSettings.adminLineUserId）。
   * 応募の確定・取り消し時に管理者へ通知する宛先。
   * 形式不正は undefined に落とす（通知送信自体は失敗させない）。
   */
  adminLineUserId?: string;
}

/** 1 件ごとの結果ステータス */
export type SendStatus =
  | 'sent'
  | 'failed'
  | 'duplicate'
  | 'invalid_line_user_id';

/** 1 件ごとの結果 */
export interface SendResultItem {
  customerId: string;
  childName: string;
  status: SendStatus;
  /** LINE API の HTTP ステータス（未送信は null） */
  httpStatus: number | null;
  /** エラー要約（成功時は null） */
  error: string | null;
}

/** Callable の返り値 */
export interface SendVacancyNoticeOutput {
  date: string;
  sentCount: number;
  failedCount: number;
  duplicateCount: number;
  invalidCount: number;
  results: SendResultItem[];
  /** 段3-0: 月の通数の上限に達して、送らずに止めたものがある */
  quotaStopped?: boolean;
}

/** YYYY-MM-DD 形式か */
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

/** LINE userId: 'U' + 32 桁の 16 進英数字（計 33 文字） */
const LINE_USER_ID_RE = /^U[0-9a-f]{32}$/i;

/** 一度に送れる宛先数の上限（誤爆・無料枠超過の予防） */
export const MAX_RECIPIENTS = 50;

export function isValidLineUserId(id: unknown): boolean {
  return typeof id === 'string' && LINE_USER_ID_RE.test(id.trim());
}

/** 入力バリデーション（不正なら HttpsError を投げる） */
export function validateInput(data: unknown): SendVacancyNoticeInput {
  if (data === null || typeof data !== 'object') {
    throw new HttpsError('invalid-argument', 'リクエスト本文が不正です。');
  }
  const d = data as Record<string, unknown>;

  const date = typeof d.date === 'string' ? d.date.trim() : '';
  if (!DATE_RE.test(date)) {
    throw new HttpsError(
      'invalid-argument',
      'date は YYYY-MM-DD 形式で指定してください。'
    );
  }
  // 日付として実在するか（2026-02-31 等を弾く）
  const [y, m, dd] = date.split('-').map((s) => parseInt(s, 10));
  const probe = new Date(Date.UTC(y, m - 1, dd));
  if (
    probe.getUTCFullYear() !== y ||
    probe.getUTCMonth() !== m - 1 ||
    probe.getUTCDate() !== dd
  ) {
    throw new HttpsError('invalid-argument', 'date が実在しない日付です。');
  }

  const message = typeof d.message === 'string' ? d.message.trim() : '';
  if (message.length === 0) {
    throw new HttpsError('invalid-argument', 'message が空です。');
  }
  if (message.length > LINE_TEXT_MAX_LENGTH) {
    throw new HttpsError(
      'invalid-argument',
      `message が長すぎます（最大 ${LINE_TEXT_MAX_LENGTH} 文字）。`
    );
  }

  if (!Array.isArray(d.recipients) || d.recipients.length === 0) {
    throw new HttpsError('invalid-argument', 'recipients が空です。');
  }
  if (d.recipients.length > MAX_RECIPIENTS) {
    throw new HttpsError(
      'invalid-argument',
      `recipients が多すぎます（最大 ${MAX_RECIPIENTS} 件）。`
    );
  }

  const recipients: Recipient[] = d.recipients.map((r, i) => {
    if (r === null || typeof r !== 'object') {
      throw new HttpsError(
        'invalid-argument',
        `recipients[${i}] が不正です。`
      );
    }
    const rr = r as Record<string, unknown>;
    const customerId =
      typeof rr.customerId === 'string' ? rr.customerId.trim() : '';
    if (customerId.length === 0) {
      throw new HttpsError(
        'invalid-argument',
        `recipients[${i}].customerId が空です。`
      );
    }
    return {
      customerId,
      lineUserId:
        typeof rr.lineUserId === 'string' ? rr.lineUserId.trim() : '',
      childName: typeof rr.childName === 'string' ? rr.childName.trim() : '',
    };
  });

  // 同一リクエスト内の customerId 重複を排除（UI 事故の保険）
  const seen = new Set<string>();
  const deduped = recipients.filter((r) => {
    if (seen.has(r.customerId)) return false;
    seen.add(r.customerId);
    return true;
  });

  const sourceAbsentCustomerId =
    typeof d.sourceAbsentCustomerId === 'string'
      ? d.sourceAbsentCustomerId.trim()
      : '';

  return {
    date,
    recipients: deduped,
    message,
    sourceAbsentCustomerId:
      sourceAbsentCustomerId.length > 0 ? sourceAbsentCustomerId : undefined,
    // 範囲外は丸める。未指定のときだけ undefined のままにして既定値に任せる。
    slotTtlHours:
      typeof d.slotTtlHours === 'number'
        ? clampSlotTtlHours(d.slotTtlHours)
        : undefined,
    // 形式不正（空・短い・別物の文字列）は黙って捨てる。誤った宛先へ送らない。
    adminLineUserId:
      typeof d.adminLineUserId === 'string' &&
      isValidLineUserId(d.adminLineUserId)
        ? d.adminLineUserId.trim()
        : undefined,
  };
}

/**
 * 枠の確認コードを生成する（6桁英数・紛らわしい文字を除く）。
 *
 * postback data に載せ、通知を受け取った本人かの簡易裏付けに使う。
 * 本人性の主たる担保は LINE の署名検証（source.userId）であり、
 * これは「古い通知のボタンを使い回せない」ための補助。
 */
export function generateSlotCode(): string {
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  const crypto = require('crypto') as typeof import('crypto');
  const alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  const buf = crypto.randomBytes(6);
  let out = '';
  for (let i = 0; i < 6; i++) out += alphabet[buf[i] % alphabet.length];
  return out;
}

/**
 * 本体ロジック（Firestore / LINE API を注入してテスト可能にする）
 *
 * @param db Firestore（Admin SDK）
 * @param uid 送信操作を行った職員の Firebase Auth uid
 */
export async function runSendVacancyNotice(
  db: Firestore,
  uid: string,
  input: SendVacancyNoticeInput,
  accessToken: string,
  /** Day 13: lineUserId のハッシュ用ソルト。未指定なら枠を作らずテキスト送信 */
  channelSecret?: string,
  /**
   * 送った職員の所属から決めた事業所（呼び出し側が memberships から引いた値）。
   * アプリから渡された値は使わない。空き枠と通知の記録に facilityId として書き、
   * 応募が確定したときに、この事業所の予定にだけ入れる。
   */
  facilityId?: string
): Promise<SendVacancyNoticeOutput> {
  const results: SendResultItem[] = [];

  // ── Day 13: 応募ボタンを付けるかの判定
  // sourceAbsentCustomerId と channelSecret が揃ったときだけ枠を作る。
  // 揃わない場合は従来どおりテキストのみ（後方互換・既存テストも通る）。
  const useSlot =
    typeof input.sourceAbsentCustomerId === 'string' &&
    input.sourceAbsentCustomerId.length > 0 &&
    typeof channelSecret === 'string' &&
    channelSecret.length > 0;

  const slotId = useSlot
    ? makeSlotId(input.date, input.sourceAbsentCustomerId as string)
    : '';
  let slotCode = '';
  let slotExpiresAt = new Date();

  if (useSlot) {
    const now = new Date();
    const ttlHours = clampSlotTtlHours(input.slotTtlHours);
    slotExpiresAt = new Date(now.getTime() + ttlHours * 3600 * 1000);
    slotCode = generateSlotCode();
    // 通知対象を先に notifiedList として登録しておく
    // （応募時に「通知を受け取った人か」を判定するため）
    const notified: NotifiedEntry[] = input.recipients
      .filter((r) => isValidLineUserId(r.lineUserId))
      .map((r) => ({
        customerId: r.customerId,
        lineUserIdHash: hashLineUserId(
          r.lineUserId,
          channelSecret as string
        ),
        servedAt: now,
      }));

    const created = await createSlotIfAbsent(db, {
      slotId,
      dateKey: input.date,
      sourceAbsent: input.sourceAbsentCustomerId as string,
      linkCode: slotCode,
      notifiedList: notified,
      createdBy: 'vacancy_notice',
      now,
      ttlHours,
      facilityId,
    });

    if (!created) {
      // 既存の枠（同じ日の追加送信）。確定済みかもしれないので作り直さず、
      // 既存の linkCode / expiresAt を読み直して使う。
      const snap = await db.collection(COLLECTIONS.slots).doc(slotId).get();
      const data = (snap.data() ?? {}) as Record<string, unknown>;
      if (typeof data.linkCode === 'string') slotCode = data.linkCode;
      const ex = data.expiresAt;
      if (ex instanceof Date) slotExpiresAt = ex;
      else if (
        ex !== null &&
        typeof ex === 'object' &&
        ex !== undefined &&
        'toDate' in (ex as object)
      ) {
        slotExpiresAt = (ex as {toDate: () => Date}).toDate();
      }
      // 新しく追加された宛先を notifiedList に足す
      for (const r of input.recipients) {
        if (!isValidLineUserId(r.lineUserId)) continue;
        await appendNotified(db, slotId, {
          customerId: r.customerId,
          lineUserIdHash: hashLineUserId(
            r.lineUserId,
            channelSecret as string
          ),
          servedAt: new Date(),
        });
      }
    }
    // 管理者通知先を枠単位で保存（未設定なら既存の宛先を消す）
    await saveAdminTarget(db, slotId, input.adminLineUserId);
    logger.info('[sendVacancyNotice] slot ready', {
      slotId,
      created,
      recipients: input.recipients.length,
      adminNotify: input.adminLineUserId !== undefined,
    });
  }

  // 段3-0: 同じ LINE の保護者（きょうだい）には 1 通にまとめて送る。保護者が 2 人の児童は 2 人とも送る。
  // 二重送信の記録（notification_logs/{日付}_{児童}）は今までどおり児童ごとに 1 つ。生の LINE の ID は書かない。
  const childOrder: string[] = [];
  const childName = new Map<string, string>();
  const groups = new Map<string, Recipient[]>();
  for (const r of input.recipients) {
    // ── 1. 宛先の確かめ（誤送信防止）
    if (r.unavailable !== undefined || !isValidLineUserId(r.lineUserId)) {
      if (childOrder.includes(r.customerId)) continue;
      results.push({
        customerId: r.customerId,
        childName: r.childName,
        status: 'invalid_line_user_id',
        httpStatus: null,
        error:
          r.unavailable === 'not_enrolled'
            ? 'この事業所の在籍中の児童ではありません。'
            : r.unavailable === 'not_linked' || r.lineUserId.length === 0
              ? 'LINE が連携されていません。'
              : 'lineUserId の形式が不正です（U + 32桁英数字）。',
      });
      continue;
    }
    if (!childOrder.includes(r.customerId)) {
      childOrder.push(r.customerId);
      childName.set(r.customerId, r.childName);
    }
    const key = r.lineUserId.trim();
    const g = groups.get(key) ?? [];
    if (!g.some((x) => x.customerId === r.customerId)) g.push(r);
    groups.set(key, g);
  }

  // ── 2. 冪等予約: 児童ごとにログ doc を create（既存なら二重送信として外す）
  const reserved = new Map<string, ReturnType<typeof logRefOf>>();
  for (const customerId of childOrder) {
    const ref = logRefOf(db, input.date, customerId);
    try {
      await ref.create({
        date: input.date,
        customerId,
        childName: childName.get(customerId) ?? '',
        status: 'pending',
        sentBy: uid,
        sentAt: new Date(),
        ...(facilityId ? {facilityId} : {}),
      });
      reserved.set(customerId, ref);
    } catch (e) {
      // ALREADY_EXISTS → 既に送信済み（または送信中）
      logger.info('[sendVacancyNotice] duplicate blocked', {
        date: input.date,
        customerId,
      });
      results.push({
        customerId,
        childName: childName.get(customerId) ?? '',
        status: 'duplicate',
        httpStatus: null,
        error: 'この日付・児童には既に通知済みです。',
      });
    }
  }

  // ── 3. LINE push 送信（保護者 1 人に 1 通。月の通数を数え、記録を書く）
  // 枠がある場合は応募ボタン付き Flex（きょうだいは児童ごとのボタン）、無い場合は従来どおりテキスト。
  const outcome = new Map<
    string,
    {ok: boolean; httpStatus: number | null; error: string | null; stopped: number; tried: number}
  >();
  let quotaStopped = false;
  for (const [lineUserId, members] of groups) {
    const kids = members.filter((m) => reserved.has(m.customerId));
    if (kids.length === 0) continue;
    const contactId =
      kids[0].contactId ??
      (channelSecret ? hashLineUserId(lineUserId, channelSecret) : null);
    const push = await pushCounted(db, {
      facilityId: facilityId ?? null,
      accessToken,
      lineUserId,
      contactId,
      customerIds: kids.map((k) => k.customerId),
      kind: 'vacancy',
      dateKey: input.date,
      ref: useSlot ? slotId : null,
      ...(useSlot
        ? {
            message: buildVacancyFlexMessage({
              dateKey: input.date,
              message: input.message,
              slotId,
              linkCode: slotCode,
              expiresAt: slotExpiresAt,
              children: kids.map((k) => ({customerId: k.customerId, name: k.childName})),
            }),
          }
        : {text: input.message}),
    });
    if (push.quotaStopped) quotaStopped = true;
    for (const k of kids) {
      const o = outcome.get(k.customerId) ?? {
        ok: false,
        httpStatus: null,
        error: null,
        stopped: 0,
        tried: 0,
      };
      o.tried++;
      if (push.quotaStopped) {
        o.stopped++;
        if (!o.ok) o.error = push.error ?? null;
      } else if (push.ok) {
        o.ok = true;
        o.httpStatus = push.httpStatus;
        o.error = null;
      } else if (!o.ok) {
        o.httpStatus = push.httpStatus;
        o.error = push.error ?? null;
      }
      outcome.set(k.customerId, o);
    }
    logger.info('[sendVacancyNotice] push result', {
      date: input.date,
      children: kids.length,
      lineUserId: maskUserId(lineUserId),
      ok: push.ok,
      httpStatus: push.httpStatus,
      quotaStopped: push.quotaStopped,
    });
  }

  // ── 4. 児童ごとの結果（保護者の誰かに届けば「送った」）
  for (const [customerId, ref] of reserved) {
    const o = outcome.get(customerId);
    if (o === undefined) continue;
    const status: SendStatus = o.ok ? 'sent' : 'failed';
    if (!o.ok && o.stopped === o.tried) {
      // 上限で止めて誰にも送っていない → 記録を消して、上限を上げればあとで送り直せるようにする
      await ref.delete();
    } else {
      await ref.set(
        {status, httpStatus: o.httpStatus, error: o.error, sentAt: new Date()},
        {merge: true}
      );
    }
    results.push({
      customerId,
      childName: childName.get(customerId) ?? '',
      status,
      httpStatus: o.httpStatus,
      error: o.error,
    });
  }

  const out: SendVacancyNoticeOutput = {
    date: input.date,
    sentCount: results.filter((x) => x.status === 'sent').length,
    failedCount: results.filter((x) => x.status === 'failed').length,
    duplicateCount: results.filter((x) => x.status === 'duplicate').length,
    invalidCount: results.filter((x) => x.status === 'invalid_line_user_id')
      .length,
    results,
    ...(quotaStopped ? {quotaStopped: true} : {}),
  };

  logger.info('[sendVacancyNotice] done', {
    date: out.date,
    sent: out.sentCount,
    failed: out.failedCount,
    duplicate: out.duplicateCount,
    invalid: out.invalidCount,
  });
  return out;
}

/**
 * Callable ハンドラ本体（認証チェック込み）
 * index.ts から onCall に渡す。
 */
export async function handleSendVacancyNotice(
  req: CallableRequest<unknown>,
  db: Firestore,
  accessToken: string | undefined,
  /** Day 13: 応募ボタン用。未設定ならテキスト送信にフォールバック */
  channelSecret?: string
): Promise<SendVacancyNoticeOutput> {
  // ── 認証必須（ID トークン検証は onCall が実施。auth が無い = 未認証）
  if (!req.auth || !req.auth.uid) {
    logger.warn('[sendVacancyNotice] unauthenticated request rejected');
    throw new HttpsError(
      'unauthenticated',
      'ログインが必要です。再度サインインしてください。'
    );
  }

  if (!accessToken) {
    logger.error('[sendVacancyNotice] LINE_CHANNEL_ACCESS_TOKEN is not set');
    throw new HttpsError(
      'failed-precondition',
      'LINE チャネルアクセストークンが未設定です。管理者に連絡してください。'
    );
  }

  const input = validateInput(req.data);

  // ── 有効な所属が必要（ステップ2で追加）。Google ログインでは誰でもアカウントを
  //    作れるため、「ログインしている」だけでは送信を起動させない。
  //    入力の検査（保存先に触れない）の後・送信の前に確かめる。
  const membership = await getValidMembership(db, req.auth.uid);
  if (!membership) {
    logger.warn('[sendVacancyNotice] request without valid membership rejected', {
      uid: req.auth.uid,
    });
    throw new HttpsError(
      'permission-denied',
      'このアカウントは事業所に登録されていません。'
    );
  }
  // ── 段3-0: 送り先は事業所のつながりから引く（アプリから渡された LINE の ID は使わない）。
  //    同じ保護者のきょうだいは同じ送り先になり、runSendVacancyNotice で 1 通にまとまる。
  const facilityId = membership.facilityId;
  const resolved = await resolveRecipients(
    db,
    facilityId,
    input.recipients.map((r) => r.customerId),
    channelSecret ? (id) => hashLineUserId(id, channelSecret) : undefined
  );
  const nameOf = (id: string) =>
    input.recipients.find((r) => r.customerId === id)?.childName ||
    resolved.names[id] ||
    '';
  const recipients: Recipient[] = [];
  for (const g of resolved.groups) {
    for (const id of g.customerIds) {
      recipients.push({
        customerId: id,
        lineUserId: g.lineUserId,
        childName: nameOf(id),
        ...(g.contactId !== null ? {contactId: g.contactId} : {}),
      });
    }
  }
  for (const id of resolved.notLinked) {
    recipients.push({customerId: id, lineUserId: '', childName: nameOf(id), unavailable: 'not_linked'});
  }
  for (const id of resolved.notEnrolled) {
    recipients.push({customerId: id, lineUserId: '', childName: nameOf(id), unavailable: 'not_enrolled'});
  }
  return runSendVacancyNotice(
    db,
    req.auth.uid,
    {...input, recipients},
    accessToken,
    channelSecret,
    // 事業所は所属から決める（入力の値は信用しない）
    membership.facilityId
  );
}
