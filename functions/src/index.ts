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
  LINE_CHANNEL_ACCESS_TOKEN,
  LINE_CHANNEL_SECRET,
  REGION,
} from './config';
import {handleSendVacancyNotice} from './sendVacancyNotice';
import {handleLineWebhook} from './lineWebhook';
import {handleLineUnlink} from './lineUnlink';
import {runLineTick} from './lineTick';
import {dayConfirmProvider} from './dayConfirm';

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
    ]);
  }
);

// ステップ2: 個人アカウントの所属（LINE の関数とは別ファイル）
export {
  claimStaffMembership,
  onStaffAccessChanged,
  onStaffAccountChanged,
} from './account';
