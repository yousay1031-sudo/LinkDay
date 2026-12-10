/**
 * lineWebhook — LINE プラットフォームからの webhook 受信（HTTPS Function）
 *
 * 対応イベント:
 *  - follow  : 友だち追加 → 「連携コードを送信してください」と reply
 *  - message : テキストが 6 桁英数の連携コードと一致すれば line_linkage へ保存
 *              → 「連携が完了しました」と reply。不一致は「コードが違います」
 *  - message「ID確認」: 送信者本人の userId を reply（管理者の設定用・保存しない）
 *  - unfollow: ブロック（reply 不可）→ ログのみ
 *
 * 【セキュリティ】
 * x-line-signature の HMAC-SHA256 検証を必須にする。
 * 検証に失敗したリクエストは 403 を返し、一切処理しない。
 */
import * as logger from 'firebase-functions/logger';
import type {Request} from 'firebase-functions/v2/https';
import type {Firestore} from 'firebase-admin/firestore';

import {COLLECTIONS} from './config';
import {lineApi, maskUserId} from './line/client';
import {verifyLineSignature} from './line/signature';
import {handleSlotPostback} from './slotPostback';
import {handleDayConfirmPostback, isDayConfirmData} from './dayConfirm';
import {hashLineUserId} from './slots';
import {facilityCol} from './config';
import {
  findFacilityOfCustomer,
  linkChild,
  listFacilityIds,
  setContactBlocked,
} from './line/contacts';
import {writeLineLog} from './line/usage';

/**
 * 段3-0: 保護者のブロック（unfollow）・ブロックの解除（follow）を、つながっている事業所の連絡先に書く。
 * 連絡先の無い事業所には何も書かない。失敗しても webhook は止めない。
 */
async function markBlocked(
  db: Firestore,
  lineUserId: string,
  channelSecret: string | undefined,
  blocked: boolean
): Promise<void> {
  if (!channelSecret || lineUserId.length === 0) return;
  try {
    const contactId = hashLineUserId(lineUserId, channelSecret);
    const now = new Date();
    for (const f of await listFacilityIds(db)) {
      const had = await setContactBlocked(db, {facilityId: f, contactId, blocked, now});
      if (had) {
        await writeLineLog(db, f, {
          direction: 'in',
          kind: blocked ? 'unfollow' : 'follow',
          customerIds: [],
          contactId,
          status: blocked ? 'blocked' : 'unblocked',
          at: now,
        });
      }
    }
  } catch (e) {
    logger.warn('[lineWebhook] block state update failed', {
      error: e instanceof Error ? e.message : String(e),
    });
  }
}

/**
 * HTTP レスポンスの最小インターフェース
 *
 * express.Response を直接使わずこの形に絞ることで、
 * テスト側がフェイクを渡せる（実サーバを立てずに検証できる）。
 */
export interface HttpResponseLike {
  status(code: number): HttpResponseLike;
  send(body: unknown): unknown;
}

/** 連携コード: 6 桁英数（大文字・数字） */
export const LINKING_CODE_RE = /^[0-9A-Z]{6}$/;

export const MSG_FOLLOW =
  'LinkDay の連携へようこそ。\n' +
  '施設からお渡しした「連携コード（6桁）」をこのトークに送信してください。\n' +
  '連携が完了すると、空き枠のお知らせをこちらにお送りします。';

export const MSG_LINKED = '連携が完了しました。空き枠のお知らせをこのトークにお送りします。';
export const MSG_WRONG_CODE =
  'コードが違います。\n施設からお渡しした6桁の連携コード（数字と大文字英字）をご確認のうえ、もう一度送信してください。';
export const MSG_EXPIRED =
  'この連携コードは有効期限が切れています。お手数ですが施設に新しいコードの発行をご依頼ください。';
export const MSG_NOT_A_CODE =
  '連携コード（6桁）を送信してください。\nご用件のある方は施設へお電話ください。';

/**
 * 管理者用「ID確認」コマンド（Day 15）。
 *
 * 管理者通知の設定には代表者の lineUserId が要るが、連携コードを送ると
 * 児童の保護者として line_linkage に登録されてしまう。児童に紐付けずに
 * 自分の userId だけを知るための専用経路。
 * 前後の空白（全角含む）だけ許容し、完全一致のみ反応する（部分一致はしない）。
 * 返すのは送信者本人の userId だけで、何も保存しない。
 */
export const ID_CHECK_COMMAND = 'ID確認';

export function isIdCheckCommand(text: string): boolean {
  return text.trim() === ID_CHECK_COMMAND;
}

export function buildIdCheckReply(lineUserId: string): string {
  return (
    `あなたのユーザーID: ${lineUserId}\n` +
    '（このIDをLinkDayの設定画面の管理者LINE通知欄に貼ってください）'
  );
}

export const MSG_ID_CHECK_UNAVAILABLE =
  'ユーザーIDを取得できませんでした。1対1のトークでもう一度お試しください。';

/** 正規化: 全角→半角・小文字→大文字・空白除去 */
export function normalizeCode(text: string): string {
  return text
    .trim()
    .replace(/[\uFF10-\uFF19\uFF21-\uFF3A\uFF41-\uFF5A]/g, (c) =>
      String.fromCharCode(c.charCodeAt(0) - 0xfee0)
    )
    .replace(/[\s\u3000-]/g, '')
    .toUpperCase();
}

/** webhook 1 イベント分の処理結果（テスト検証用） */
export interface WebhookEventResult {
  type: string;
  handled: boolean;
  /** reply したメッセージ（reply していなければ null） */
  reply: string | null;
  /** 連携成功した customerId（それ以外は null） */
  linkedCustomerId: string | null;
}

interface LineEvent {
  type?: string;
  replyToken?: string;
  source?: {userId?: string; type?: string};
  message?: {type?: string; text?: string};
  /** Day 13: 応募ボタン（postback action）の戻り */
  postback?: {data?: string};
  /** 重複検知用。LINE は webhook を再送することがある */
  webhookEventId?: string;
  deliveryContext?: {isRedelivery?: boolean};
}

/**
 * webhook 本体ロジック（署名検証後に呼ばれる）
 */
export async function processWebhookEvents(
  db: Firestore,
  accessToken: string,
  events: LineEvent[],
  channelSecret?: string
): Promise<WebhookEventResult[]> {
  const api = lineApi();
  const out: WebhookEventResult[] = [];

  for (const ev of events) {
    const lineUserId = ev.source?.userId ?? '';
    const replyToken = ev.replyToken ?? '';

    // ── Day 13: 応募／キャンセル（postback）
    // 既存の follow / message 分岐より前に置くが、type が異なるため干渉しない。
    if (ev.type === 'postback') {
      if (!channelSecret) {
        // ハッシュ用ソルトが無いと本人照合ができない。処理せずログのみ。
        logger.error('[lineWebhook] channelSecret missing; postback skipped');
        out.push({
          type: 'postback',
          handled: false,
          reply: null,
          linkedCustomerId: null,
        });
        continue;
      }
      // 段3-C: 当日の確認のボタン（a: 'dc'）。空き枠のボタン（a: 'claim' / 'release'）とは別に扱う
      if (isDayConfirmData(ev.postback?.data)) {
        const d = await handleDayConfirmPostback(db, accessToken, ev, channelSecret);
        out.push({type: 'postback', handled: d.handled, reply: d.reply, linkedCustomerId: null});
        continue;
      }
      const r = await handleSlotPostback(db, accessToken, ev, channelSecret);
      out.push({
        type: 'postback',
        handled: r.handled,
        reply: r.reply,
        linkedCustomerId: null,
      });
      continue;
    }

    if (ev.type === 'follow') {
      if (replyToken) await api.replyText(accessToken, replyToken, MSG_FOLLOW);
      await markBlocked(db, lineUserId, channelSecret, false);
      logger.info('[lineWebhook] follow', {
        lineUserId: maskUserId(lineUserId),
      });
      out.push({
        type: 'follow',
        handled: true,
        reply: MSG_FOLLOW,
        linkedCustomerId: null,
      });
      continue;
    }

    if (ev.type === 'unfollow') {
      await markBlocked(db, lineUserId, channelSecret, true);
      logger.info('[lineWebhook] unfollow', {
        lineUserId: maskUserId(lineUserId),
      });
      out.push({
        type: 'unfollow',
        handled: true,
        reply: null,
        linkedCustomerId: null,
      });
      continue;
    }

    if (ev.type === 'message' && ev.message?.type === 'text') {
      const raw = ev.message.text ?? '';

      // ── 「ID確認」: 連携コード照合より先に処理する（保存は一切しない）
      if (isIdCheckCommand(raw)) {
        const text =
          lineUserId.length > 0
            ? buildIdCheckReply(lineUserId)
            : MSG_ID_CHECK_UNAVAILABLE;
        if (replyToken) await api.replyText(accessToken, replyToken, text);
        // 生の userId はログに残さない（reply 本文には含まれる）
        logger.info('[lineWebhook] id check', {
          lineUserId: maskUserId(lineUserId),
        });
        out.push({
          type: 'message',
          handled: true,
          reply: text,
          linkedCustomerId: null,
        });
        continue;
      }

      const code = normalizeCode(raw);

      // コード書式でない → 案内のみ（Firestore は引かない）
      if (!LINKING_CODE_RE.test(code)) {
        if (replyToken) {
          await api.replyText(accessToken, replyToken, MSG_NOT_A_CODE);
        }
        out.push({
          type: 'message',
          handled: true,
          reply: MSG_NOT_A_CODE,
          linkedCustomerId: null,
        });
        continue;
      }

      const snap = await db
        .collection(COLLECTIONS.linkingCodes)
        .doc(code)
        .get();

      if (!snap.exists) {
        if (replyToken) {
          await api.replyText(accessToken, replyToken, MSG_WRONG_CODE);
        }
        logger.info('[lineWebhook] code not found', {
          lineUserId: maskUserId(lineUserId),
        });
        out.push({
          type: 'message',
          handled: true,
          reply: MSG_WRONG_CODE,
          linkedCustomerId: null,
        });
        continue;
      }

      const data = snap.data() as Record<string, unknown>;
      const expiresAt = toDate(data.expiresAt);
      if (expiresAt && expiresAt.getTime() < Date.now()) {
        if (replyToken) {
          await api.replyText(accessToken, replyToken, MSG_EXPIRED);
        }
        logger.info('[lineWebhook] code expired', {code});
        out.push({
          type: 'message',
          handled: true,
          reply: MSG_EXPIRED,
          linkedCustomerId: null,
        });
        continue;
      }

      const customerId =
        typeof data.customerId === 'string' ? data.customerId : '';
      if (customerId.length === 0 || lineUserId.length === 0) {
        if (replyToken) {
          await api.replyText(accessToken, replyToken, MSG_WRONG_CODE);
        }
        out.push({
          type: 'message',
          handled: true,
          reply: MSG_WRONG_CODE,
          linkedCustomerId: null,
        });
        continue;
      }

      // 段3-0: 連携コードに書かれた事業所（無い古いコードは、児童がいる事業所を探す）の
      // 保護者ごとのつながりに入れる。同じ保護者の 2 人目の児童は一覧に足し、
      // 2 人目の保護者は別の文書にする（上書きしない）。
      const codeFacility =
        typeof data.facilityId === 'string' && data.facilityId.length > 0
          ? data.facilityId
          : null;
      let facilityId: string | null = codeFacility;
      if (codeFacility !== null) {
        const cs = await db
          .collection(facilityCol(codeFacility, 'customers'))
          .doc(customerId)
          .get();
        if (!cs.exists) {
          // コードの事業所にいない児童（書き換えられたコードなど）はつながない
          if (replyToken) {
            await api.replyText(accessToken, replyToken, MSG_WRONG_CODE);
          }
          logger.warn('[lineWebhook] code facility mismatch', {code});
          out.push({
            type: 'message',
            handled: true,
            reply: MSG_WRONG_CODE,
            linkedCustomerId: null,
          });
          continue;
        }
      } else {
        facilityId = await findFacilityOfCustomer(db, customerId);
      }

      if (facilityId !== null && channelSecret) {
        const contactId = hashLineUserId(lineUserId, channelSecret);
        const now = new Date();
        const r = await linkChild(db, {
          facilityId,
          customerId,
          lineUserId,
          contactId,
          now,
        });
        await writeLineLog(db, facilityId, {
          direction: 'in',
          kind: 'link',
          customerIds: [customerId],
          contactId,
          status: r.added ? 'linked' : 'already_linked',
          at: now,
        });
      } else {
        // 事業所が分からない古いコード（どの事業所にも児童がいない・複数にいる）・
        // チャネルシークレットが無いときだけ、今までどおり最上位の line_linkage に書く
        await db.collection(COLLECTIONS.lineLinkage).doc(customerId).set({
          customerId,
          lineUserId,
          linkedAt: new Date(),
          linkedBy: 'line_webhook',
        });
      }
      // 使用済みコードは削除（使い回し防止）
      await db.collection(COLLECTIONS.linkingCodes).doc(code).delete();

      if (replyToken) {
        await api.replyText(accessToken, replyToken, MSG_LINKED);
      }
      logger.info('[lineWebhook] linked', {
        customerId,
        lineUserId: maskUserId(lineUserId),
      });
      out.push({
        type: 'message',
        handled: true,
        reply: MSG_LINKED,
        linkedCustomerId: customerId,
      });
      continue;
    }

    // その他（sticker / image / postback 等）は無視
    out.push({
      type: ev.type ?? 'unknown',
      handled: false,
      reply: null,
      linkedCustomerId: null,
    });
  }

  return out;
}

/**
 * HTTPS ハンドラ本体（署名検証込み）
 */
export async function handleLineWebhook(
  req: Request,
  res: HttpResponseLike,
  db: Firestore,
  channelSecret: string | undefined,
  accessToken: string | undefined
): Promise<void> {
  if (req.method !== 'POST') {
    res.status(405).send('Method Not Allowed');
    return;
  }

  const signature = headerValue(req, 'x-line-signature');
  // firebase-functions の HTTPS onRequest は rawBody を提供する
  const rawBody = (req as unknown as {rawBody?: Buffer}).rawBody;

  if (!verifyLineSignature(rawBody, signature, channelSecret)) {
    logger.warn('[lineWebhook] invalid signature rejected');
    res.status(403).send('Invalid signature');
    return;
  }

  if (!accessToken) {
    logger.error('[lineWebhook] LINE_CHANNEL_ACCESS_TOKEN is not set');
    // LINE 側のリトライ嵐を避けるため 200 で受領だけする
    res.status(200).send('OK (token unset)');
    return;
  }

  let events: LineEvent[] = [];
  try {
    const body =
      typeof req.body === 'object' && req.body !== null
        ? (req.body as {events?: LineEvent[]})
        : (JSON.parse(String(rawBody ?? '{}')) as {events?: LineEvent[]});
    events = Array.isArray(body.events) ? body.events : [];
  } catch (e) {
    logger.warn('[lineWebhook] body parse failed', {
      error: e instanceof Error ? e.message : String(e),
    });
    res.status(200).send('OK');
    return;
  }

  try {
    await processWebhookEvents(db, accessToken, events, channelSecret);
  } catch (e) {
    logger.error('[lineWebhook] processing error', {
      error: e instanceof Error ? e.message : String(e),
    });
  }
  // LINE には常に 200 を返す（処理失敗でもリトライさせない）
  res.status(200).send('OK');
}

function headerValue(req: Request, name: string): string | undefined {
  const v = (req.headers as Record<string, string | string[] | undefined>)[
    name
  ];
  if (Array.isArray(v)) return v[0];
  return v;
}

function toDate(v: unknown): Date | null {
  if (!v) return null;
  if (v instanceof Date) return v;
  if (typeof v === 'object' && v !== null && 'toDate' in v) {
    const f = (v as {toDate: () => Date}).toDate;
    if (typeof f === 'function') return f.call(v);
  }
  if (typeof v === 'string') {
    const d = new Date(v);
    return isNaN(d.getTime()) ? null : d;
  }
  return null;
}
