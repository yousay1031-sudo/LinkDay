/**
 * LinkDay Cloud Functions エントリポイント
 *
 * 公開関数:
 *  - sendVacancyNotice (Callable, asia-northeast1)
 *      空き枠が出た日に、候補保護者へ LINE push 通知を送る。
 *      Firebase Auth 必須・同一 date+customerId は冪等。
 *  - lineWebhook (HTTPS, asia-northeast1)
 *      LINE からの webhook（follow / 連携コード受付 / Day 13: 応募 postback）。
 *      署名検証必須。
 *  - lineUnlink (Callable, asia-northeast1)
 *      段3-0: 職員が児童と保護者の LINE のつながりを外す。所属必須。
 *  - lineTick (定時。10 分ごと・Asia/Tokyo)
 *      保護者への自動送信。送る時刻は事業所の設定から毎回読む。
 *      段3-C: 当日の確認（dayConfirmProvider）。設定で使わないときは何も送らない。
 *      段3-A: 週の依頼と再送（weeklyProvider）。設定で使わないとき・LIFF の ID が無いときは送らない。
 *  - weeklyForm (HTTPS, asia-northeast1)
 *      段3-A: 保護者の入力ページ（LIFF。Hosting の別の場所から /api/weeklyForm で呼ぶ）。
 *      ID トークンを LINE の側で確かめて本人を決める。保護者の申請を weeklySubmissions に書く。
 *  - weeklyResend (Callable, asia-northeast1)
 *      段3-A: 職員が提出状況の一覧から、未提出の保護者へ手で知らせを送り直す（所属必須・1 人 1 日 1 回）。
 *  - weeklyApprovalNotice (Callable, asia-northeast1)
 *      段3-B: 職員が週の申請を承認したあと、見送り・直しのあった児童の保護者へ 1 通にまとめて知らせる
 *      （所属必須・「週の依頼を使う」のときだけ・同じ承認は 2 度送らない・月の上限で止まっても承認はそのまま）。
 *  - claimStaffMembership / onStaffAccessChanged / onStaffAccountChanged
 *      ステップ2: 職員の個人アカウント（Google）の所属を付ける・外す。
 *      LINE とは別のファイル（./account）。秘密情報は使わない。
 *
 * secrets:
 *  - LINE_CHANNEL_ACCESS_TOKEN
 *  - LINE_CHANNEL_SECRET
 */
import {initializeApp, getApps} from 'firebase-admin/app';
import {getFirestore} from 'firebase-admin/firestore';
import {onCall, onRequest} from 'firebase-functions/v2/https';
import {setGlobalOptions} from 'firebase-functions/v2';
import {onSchedule} from 'firebase-functions/v2/scheduler';

import {
  LIFF_ID,
  LINE_CHANNEL_ACCESS_TOKEN,
  LINE_CHANNEL_SECRET,
  LINE_LOGIN_CHANNEL_ID,
  REGION,
} from './config';
import {handleSendVacancyNotice} from './sendVacancyNotice';
import {handleLineWebhook} from './lineWebhook';
import {handleLineUnlink} from './lineUnlink';
import {runLineTick} from './lineTick';
import {dayConfirmProvider} from './dayConfirm';
import {
  handleWeeklyForm,
  handleWeeklyResend,
  lineIdTokenVerifier,
  weeklyProvider,
} from './weeklyRequest';
import {handleWeeklyApprovalNotice} from './weeklyApproval';

if (getApps().length === 0) {
  initializeApp();
}

setGlobalOptions({region: REGION, maxInstances: 10});

/** 空き枠通知（Callable） */
export const sendVacancyNotice = onCall(
  {
    region: REGION,
    // Day 13: 応募ボタンの slot 作成で lineUserId のハッシュソルトに
    // チャネルシークレットを使うため、両方の secret を要求する。
    secrets: [LINE_CHANNEL_ACCESS_TOKEN, LINE_CHANNEL_SECRET],
    // CORS: Flutter Web（Firebase Hosting ドメイン）から呼ばれる
    cors: true,
    timeoutSeconds: 120,
    memory: '256MiB',
  },
  async (req) =>
    handleSendVacancyNotice(
      req,
      getFirestore(),
      LINE_CHANNEL_ACCESS_TOKEN.value(),
      LINE_CHANNEL_SECRET.value()
    )
);

/** LINE webhook（HTTPS） */
export const lineWebhook = onRequest(
  {
    region: REGION,
    secrets: [LINE_CHANNEL_ACCESS_TOKEN, LINE_CHANNEL_SECRET],
    timeoutSeconds: 60,
    memory: '256MiB',
  },
  async (req, res) => {
    await handleLineWebhook(
      req,
      res,
      getFirestore(),
      LINE_CHANNEL_SECRET.value(),
      LINE_CHANNEL_ACCESS_TOKEN.value()
    );
  }
);

/** 段3-0: 児童と保護者の LINE のつながりを外す（Callable。秘密情報は使わない） */
export const lineUnlink = onCall(
  {region: REGION, cors: true, timeoutSeconds: 30, memory: '256MiB'},
  async (req) => handleLineUnlink(req, getFirestore())
);

/**
 * 10 分ごとの定時の処理（Cloud Scheduler の仕事は 1 つ。日本時間）。
 * 段3-C: 当日の確認を送るため、チャネルアクセストークンを渡す（push に使う。
 * 連絡先の印は記録済みのものを使うので、チャネルシークレットは渡さない）。
 */
export const lineTick = onSchedule(
  {
    schedule: 'every 10 minutes',
    timeZone: 'Asia/Tokyo',
    region: REGION,
    timeoutSeconds: 300,
    memory: '256MiB',
    retryCount: 0,
    secrets: [LINE_CHANNEL_ACCESS_TOKEN],
  },
  async () => {
    await runLineTick(getFirestore(), new Date(), [
      dayConfirmProvider(LINE_CHANNEL_ACCESS_TOKEN.value()),
      weeklyProvider(LINE_CHANNEL_ACCESS_TOKEN.value(), LIFF_ID.value()),
    ]);
  }
);

/**
 * 段3-A: 保護者の入力ページ（LIFF）の問い合わせ。本人は ID トークンを LINE の側で確かめて決める
 * （確かめる部分は本番の LINE のものだけ。切り替えは無い）。連絡先の印にチャネルシークレットを使う。
 */
export const weeklyForm = onRequest(
  {
    region: REGION,
    secrets: [LINE_CHANNEL_SECRET],
    timeoutSeconds: 30,
    memory: '256MiB',
  },
  async (req, res) => {
    res.set('Cache-Control', 'no-store');
    if (req.method !== 'POST') {
      res.status(405).json({ok: false, error: 'method'});
      return;
    }
    const channelId = LINE_LOGIN_CHANNEL_ID.value();
    const r = await handleWeeklyForm(getFirestore(), req.body, {
      verify: lineIdTokenVerifier(channelId),
      channelSecret: LINE_CHANNEL_SECRET.value(),
      liffId: LIFF_ID.value(),
      loginConfigured: /^[0-9]{6,16}$/.test(channelId),
    });
    res.status(r.status).json(r.body);
  }
);

/** 段3-A: 未提出の保護者へ、職員が手で知らせを送り直す（Callable。所属必須・1 人 1 日 1 回） */
export const weeklyResend = onCall(
  {
    region: REGION,
    secrets: [LINE_CHANNEL_ACCESS_TOKEN],
    cors: true,
    timeoutSeconds: 60,
    memory: '256MiB',
  },
  async (req) =>
    handleWeeklyResend(req, getFirestore(), LINE_CHANNEL_ACCESS_TOKEN.value(), LIFF_ID.value())
);

/** 段3-B: 承認の結果（見送り・直し）を保護者へ知らせる（Callable。所属必須。承認そのものはアプリが書く） */
export const weeklyApprovalNotice = onCall(
  {
    region: REGION,
    secrets: [LINE_CHANNEL_ACCESS_TOKEN],
    cors: true,
    timeoutSeconds: 120,
    memory: '256MiB',
  },
  async (req) => handleWeeklyApprovalNotice(req, getFirestore(), LINE_CHANNEL_ACCESS_TOKEN.value())
);

// ステップ2: 個人アカウントの所属（LINE の関数とは別ファイル）
export {
  claimStaffMembership,
  onStaffAccessChanged,
  onStaffAccountChanged,
} from './account';
