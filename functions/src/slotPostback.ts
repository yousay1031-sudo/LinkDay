/**
 * slotPostback — postback イベント（応募／キャンセル）の処理（Day 13）
 *
 * lineWebhook から呼ばれる。既存の message / follow 分岐には手を入れない。
 *
 * 【処理順序（厳守）】
 *  a. 署名検証        … lineWebhook 側で実施済み
 *  b. 冪等予約        … webhook_processed/{webhookEventId} を create
 *  c. data パース     … 改ざん前提。slotId と linkCode のみ信用する
 *  d. 本人解決        … source.userId（署名で保護済み）から customerId を引く
 *  e. transaction     … 先着確定。Firestore の読み書きのみ
 *  f. LINE 送信       … transaction の外。勝者 reply / 敗者 push
 *
 * e と f を分けるのが要点。transaction は競合時に再実行されるため、
 * 中で送信すると同じ人に何通も届く。
 */
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {lineApi, maskUserId} from './line/client';
import {contactChildren, lineUserIdForContact} from './line/contacts';
import {pushCounted, writeLineLog} from './line/usage';
import {COLLECTIONS} from './config';
import {
  buildAdminClaimedText,
  buildAdminReleasedText,
  buildClaimedFlexMessage,
  formatDateJa,
  parsePostbackData,
  scheduleNoteFor,
} from './slotMessage';
import {
  claimSlot,
  facilityOf,
  hashLineUserId,
  readNotifiedList,
  loadAdminTarget,
  releaseSlot,
  reserveWebhookEvent,
  resolveCustomerIdByLineUserId,
  writeAudit,
  type ClaimResult,
} from './slots';

export const MSG_CLAIM_WON =
  'お申し込みを受け付けました。ご利用が確定しました。';
export const MSG_CLAIM_LOST =
  '申し訳ありません。この枠は他の方のお申し込みで埋まりました。\n' +
  'またの機会にご利用ください。';
export const MSG_CLAIM_ALREADY_SELF =
  'このお申し込みは既に受け付け済みです。ご利用が確定しています。';
export const MSG_CLAIM_EXPIRED =
  '申し訳ありません。この空き枠は受付時間を過ぎました。\n' +
  'お急ぎの場合は施設へお電話ください。';
export const MSG_CLAIM_NOT_NOTIFIED =
  'この空き枠のご案内は、お客様宛てではないようです。\n' +
  'お心当たりがない場合は施設へご連絡ください。';
export const MSG_CLAIM_NO_LINKAGE =
  'LINE連携が確認できませんでした。\n' +
  '施設からお渡しした「連携コード（6桁）」をこのトークに送信してください。';
export const MSG_SLOT_NOT_FOUND =
  'この空き枠の情報が見つかりませんでした。施設へご連絡ください。';
export const MSG_RELEASED =
  'お申し込みを取り消しました。またのご利用をお待ちしております。';
export const MSG_RELEASE_DENIED =
  'この枠のお申し込みは確認できませんでした。施設へご連絡ください。';
export const MSG_INVALID = 'お申し込みを受け付けられませんでした。施設へご連絡ください。';

/** 敗者へ送る「埋まりました」通知（push） */
export function buildFilledNoticeText(dateKey: string): string {
  return (
    `【${formatDateJa(dateKey)}の空き枠】\n` +
    'この枠は他の方のお申し込みで埋まりました。\n' +
    'お知らせを重ねてしまい申し訳ありません。'
  );
}

/** postback 1 件の処理結果（テスト検証用） */
export interface PostbackResult {
  handled: boolean;
  outcome: string;
  reply: string | null;
  /** 敗者へ push した件数 */
  losersNotified: number;
}

interface PostbackEventLike {
  type?: string;
  replyToken?: string;
  webhookEventId?: string;
  source?: {userId?: string};
  postback?: {data?: string};
  deliveryContext?: {isRedelivery?: boolean};
}

/**
 * postback イベントを処理する。
 *
 * @param channelSecret LINE userId のハッシュ用ソルト（外部に出ない値）
 */
export async function handleSlotPostback(
  db: Firestore,
  accessToken: string,
  ev: PostbackEventLike,
  channelSecret: string
): Promise<PostbackResult> {
  const api = lineApi();
  const replyToken = ev.replyToken ?? '';
  const lineUserId = ev.source?.userId ?? '';
  const webhookEventId = ev.webhookEventId ?? '';

  const reply = async (text: string): Promise<void> => {
    if (replyToken) await api.replyText(accessToken, replyToken, text);
  };

  // ── b. 冪等予約（LINE の再送で二重処理しない）
  const first = await reserveWebhookEvent(db, webhookEventId, 'postback');
  if (!first) {
    logger.info('[slotPostback] duplicate event skipped', {webhookEventId});
    return {
      handled: true,
      outcome: 'duplicate_webhook',
      reply: null,
      losersNotified: 0,
    };
  }

  // ── c. data パース（改ざん前提で最小限のみ信用）
  const parsed = parsePostbackData(ev.postback?.data);
  if (parsed === null) {
    logger.warn('[slotPostback] invalid postback data');
    await reply(MSG_INVALID);
    return {
      handled: true,
      outcome: 'invalid_data',
      reply: MSG_INVALID,
      losersNotified: 0,
    };
  }

  // ── d. 本人解決（postback data ではなく署名済みの source.userId を使う）
  //    段3-0: 通知を受けた保護者の印（notifiedList）から児童を決める。きょうだいを 1 通にまとめたときは
  //    ボタンの児童（childId）を、その保護者の児童であるときだけ使う。
  const lineUserIdHash = hashLineUserId(lineUserId, channelSecret);
  const slotSnap = await db.collection(COLLECTIONS.slots).doc(parsed.slotId).get();
  const slotData = (slotSnap.exists ? slotSnap.data() : {}) as Record<string, unknown>;
  const facilityId = facilityOf(slotData);
  const customerId = await resolvePostbackChild(db, {
    lineUserId,
    lineUserIdHash,
    action: parsed.action,
    childId: parsed.childId,
    slot: slotData,
    facilityId,
  });
  if (customerId === null) {
    await reply(MSG_CLAIM_NO_LINKAGE);
    return {
      handled: true,
      outcome: 'no_linkage',
      reply: MSG_CLAIM_NO_LINKAGE,
      losersNotified: 0,
    };
  }

  const dateKey = parsed.slotId.split('_')[0] ?? '';

  // ── e. transaction（Firestore のみ）
  let result: ClaimResult;
  if (parsed.action === 'release') {
    result = await releaseSlot(db, {
      slotId: parsed.slotId,
      customerId,
    });
  } else {
    result = await claimSlot(db, {
      slotId: parsed.slotId,
      customerId,
      lineUserIdHash,
      linkCode: parsed.linkCode,
    });
  }

  await writeAudit(db, parsed.slotId, {
    actor: `line:${lineUserIdHash.slice(0, 8)}`,
    action: parsed.action,
    before: null,
    after: result.outcome,
  });

  await writeLineLog(db, facilityId, {
    direction: 'in',
    kind: 'postback',
    customerIds: [customerId],
    contactId: lineUserIdHash,
    status: `${parsed.action}:${result.outcome}`,
    dateKey,
    ref: parsed.slotId,
    at: new Date(),
  });

  logger.info('[slotPostback] result', {
    slotId: parsed.slotId,
    action: parsed.action,
    outcome: result.outcome,
    customerId,
    lineUserId: maskUserId(lineUserId),
  });

  // ── f. LINE 送信（transaction の外）
  let replyText: string;
  let losersNotified = 0;

  switch (result.outcome) {
    case 'claimed': {
      replyText = MSG_CLAIM_WON;
      await reply(replyText);
      // 確定者にはキャンセル用ボタンを別途 push する
      try {
        await pushCounted(db, {
          facilityId,
          accessToken,
          lineUserId,
          contactId: lineUserIdHash,
          customerIds: [customerId],
          kind: 'claimed',
          dateKey,
          ref: parsed.slotId,
          message: buildClaimedFlexMessage({
            dateKey,
            slotId: parsed.slotId,
            linkCode: parsed.linkCode,
          }),
        });
      } catch (e) {
        logger.warn('[slotPostback] claimed flex push failed', {
          error: e instanceof Error ? e.message : String(e),
        });
      }
      // 敗者へ「埋まりました」を push（reply は勝者に使ってしまうため push）
      losersNotified = await notifyLosers(
        db,
        accessToken,
        result,
        dateKey,
        channelSecret,
        facilityId,
        lineUserIdHash
      );
      // 職員（管理者）へ確定を通知（アプリを開かなくても気づけるように）
      await notifyAdmin(db, accessToken, 'claimed', result, dateKey, customerId, facilityId);
      break;
    }
    case 'already_claimed_by_self':
      replyText = MSG_CLAIM_ALREADY_SELF;
      await reply(replyText);
      break;
    case 'already_filled':
      replyText = MSG_CLAIM_LOST;
      await reply(replyText);
      break;
    case 'expired':
      replyText = MSG_CLAIM_EXPIRED;
      await reply(replyText);
      break;
    case 'not_notified':
    // 枠の事業所に在籍していない児童も、案内を送っていない家庭と同じ扱い
    // （確定せず、同じ文面で返す）
    case 'not_enrolled':
      replyText = MSG_CLAIM_NOT_NOTIFIED;
      await reply(replyText);
      break;
    case 'slot_not_found':
      replyText = MSG_SLOT_NOT_FOUND;
      await reply(replyText);
      break;
    case 'released':
      replyText = MSG_RELEASED;
      await reply(replyText);
      await notifyAdmin(db, accessToken, 'released', result, dateKey, customerId, facilityId);
      break;
    case 'release_denied':
      replyText = MSG_RELEASE_DENIED;
      await reply(replyText);
      break;
    case 'invalid_code':
    default:
      replyText = MSG_INVALID;
      await reply(replyText);
      break;
  }

  return {
    handled: true,
    outcome: result.outcome,
    reply: replyText,
    losersNotified,
  };
}

/** 管理者通知で使う児童名の既定（名簿から引けなかった場合） */
export const ADMIN_NOTIFY_FALLBACK_NAME = 'ご利用者';

/**
 * 応募者の氏名を引く。notification_logs/{date}_{customerId} の childName を使う
 * （通知を受けた人だけが応募できるため、必ず存在する）。
 * 引けない・空のときは ADMIN_NOTIFY_FALLBACK_NAME。
 */
async function lookupChildName(
  db: Firestore,
  dateKey: string,
  customerId: string
): Promise<string> {
  try {
    const snap = await db
      .collection(COLLECTIONS.notificationLogs)
      .doc(`${dateKey}_${customerId}`)
      .get();
    if (snap.exists) {
      const d = snap.data() as Record<string, unknown>;
      if (typeof d.childName === 'string' && d.childName.trim().length > 0) {
        return d.childName.trim();
      }
    }
  } catch (e) {
    logger.warn('[slotPostback] child name lookup failed', {
      error: e instanceof Error ? e.message : String(e),
    });
  }
  return ADMIN_NOTIFY_FALLBACK_NAME;
}

/**
 * 管理者へ確定／取り消しを 1 通だけ push する（transaction の外）。
 *
 *  - 呼ばれるのは outcome が claimed / released のときだけ。
 *    already_filled / already_claimed_by_self / 重複 webhook は呼ばれない
 *    ＝ 無料枠（200通/月）を連打や再送で消費しない。
 *  - 宛先は枠ごとに保存された adminLineUserId。未設定ならスキップ（エラーにしない）。
 *  - 送信失敗は握り潰す（応募者の確定／取り消しは既に成立している）。
 *  - 生の userId はログに出さない（maskUserId）。
 *
 * @returns 送信できたら true
 */
export async function notifyAdmin(
  db: Firestore,
  accessToken: string,
  kind: 'claimed' | 'released',
  result: ClaimResult,
  dateKey: string,
  customerId: string,
  /** 段3-0: 枠の事業所（月の通数を数え、記録を書く。無ければ数えない） */
  facilityId: string | null = null
): Promise<boolean> {
  const adminUserId = await loadAdminTarget(db, result.slotId);
  if (adminUserId === null) {
    logger.info('admin notify skipped: no adminLineUserId', {
      slotId: result.slotId,
      kind,
    });
    return false;
  }
  try {
    const name = await lookupChildName(db, dateKey, customerId);
    const at = result.at ?? new Date();
    const base =
      kind === 'claimed'
        ? buildAdminClaimedText(dateKey, name, at)
        : buildAdminReleasedText(dateKey, name, at);
    const note = scheduleNoteFor(kind, result.schedule);
    const text = note === null ? base : `${base}
${note}`;
    const r = await pushCounted(db, {
      facilityId,
      accessToken,
      lineUserId: adminUserId,
      contactId: null,
      customerIds: [customerId],
      kind: 'admin',
      dateKey,
      ref: result.slotId,
      text,
    });
    logger.info('[slotPostback] admin notified', {
      slotId: result.slotId,
      kind,
      ok: r.ok,
      httpStatus: r.httpStatus,
      adminLineUserId: maskUserId(adminUserId),
    });
    return r.ok;
  } catch (e) {
    logger.warn('[slotPostback] admin notify failed', {
      slotId: result.slotId,
      kind,
      adminLineUserId: maskUserId(adminUserId),
      error: e instanceof Error ? e.message : String(e),
    });
    return false;
  }
}

/**
 * 敗者（枠を取り逃した通知先）へ「埋まりました」を push する。
 *
 * 段3-0: 保護者（印）ごとに 1 通にまとめる。確定した保護者自身（きょうだいの応募）には送らない。
 * 送り先は枠の事業所の連絡先から引き直す（無ければ古い形の連携を、印が合うときだけ）。
 * 1 件でも失敗したら残りは続行する（全滅させない）。
 */
async function notifyLosers(
  db: Firestore,
  accessToken: string,
  result: ClaimResult,
  dateKey: string,
  channelSecret: string,
  facilityId: string | null,
  winnerHash: string
): Promise<number> {
  if (result.losers.length === 0) return 0;
  const text = buildFilledNoticeText(dateKey);
  const byContact = new Map<string, string[]>();
  for (const l of result.losers) {
    const key = l.lineUserIdHash.length > 0 ? l.lineUserIdHash : `legacy:${l.customerId}`;
    if (key === winnerHash) continue;
    byContact.set(key, [...(byContact.get(key) ?? []), l.customerId]);
  }
  let count = 0;
  for (const [key, customerIds] of byContact) {
    try {
      if (key.startsWith('legacy:')) continue; // 印の無い古い記録には送らない（別人へ送らない）
      let uid: string | null = null;
      for (const c of customerIds) {
        uid = await lineUserIdForContact(db, {
          facilityId,
          contactId: key,
          customerId: c,
          hash: (id) => hashLineUserId(id, channelSecret),
        });
        if (uid !== null) break;
      }
      if (uid === null) continue;
      const r = await pushCounted(db, {
        facilityId,
        accessToken,
        lineUserId: uid,
        contactId: key,
        customerIds,
        kind: 'filled',
        dateKey,
        ref: result.slotId,
        text,
      });
      if (r.ok) count++;
    } catch (e) {
      logger.warn('[slotPostback] loser notify failed', {
        error: e instanceof Error ? e.message : String(e),
      });
    }
  }
  logger.info('[slotPostback] losers notified', {
    total: byContact.size,
    sent: count,
  });
  return count;
}

/**
 * 段3-0: ボタンを押した保護者から、どの児童の応募・取り消しかを決める。
 *  - 取り消し: 枠を確定した保護者の印と合えば、確定した児童
 *  - 応募: 通知を受けた児童のうち、押した保護者の印の児童（ボタンに児童があれば、その児童）
 *  - どれでもなければ、つながり（古い形の連携 → 事業所の連絡先）から児童を引く
 *    （通知を受けていない・取り消せない、の判定は claimSlot / releaseSlot に任せる）
 */
export async function resolvePostbackChild(
  db: Firestore,
  p: {
    lineUserId: string;
    lineUserIdHash: string;
    action: 'claim' | 'release';
    childId?: string;
    slot: Record<string, unknown>;
    facilityId: string | null;
  }
): Promise<string | null> {
  if (p.lineUserId.length === 0) return null;
  if (p.action === 'release') {
    const cb = p.slot.claimedBy as Record<string, unknown> | null | undefined;
    if (
      cb &&
      typeof cb.customerId === 'string' &&
      cb.lineUserIdHash === p.lineUserIdHash
    ) {
      return cb.customerId;
    }
  } else {
    const mine = readNotifiedList(p.slot.notifiedList).filter(
      (n) => n.lineUserIdHash === p.lineUserIdHash
    );
    if (p.childId !== undefined && mine.length > 0) return p.childId;
    if (mine.length > 0) return mine[0].customerId;
  }
  const legacy = await resolveCustomerIdByLineUserId(db, p.lineUserId);
  if (legacy !== null) return legacy;
  if (p.facilityId !== null) {
    const kids = await contactChildren(db, p.facilityId, p.lineUserIdHash);
    if (kids !== null && kids.length > 0) return kids[0];
  }
  return null;
}
