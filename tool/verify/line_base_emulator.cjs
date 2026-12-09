#!/usr/bin/env node
// 【検証環境のみ】保護者向け LINE の土台（段3-0）を、ローカルの Firestore エミュレータで確かめる。
//
//   - Functions の本体（functions/lib。npm --prefix functions run build の結果）を、
//     エミュレータの Firestore につないで直接呼ぶ（本物の transaction・create で確かめる）。
//   - LINE への送信は、テストと同じ差し替え（setLineApiForTest）で記録するだけ。外へは送らない。
//   - プロジェクトは demo- で始まるものだけ。接続先はループバックだけ。本番には接続しない。
//   - 外への接続は block_external.cjs で止める（NODE_OPTIONS で読み込む）。
//   - LINE の ID は形式だけの架空の値（'U' + 数字）。出力には伏せた形でしか出さない。
//
// 実行（WSL）:
//   NODE_OPTIONS="--require $(pwd)/tool/verify/block_external.cjs" \
//     node tool/verify/line_base_emulator.cjs
//     既定のプロジェクトは demo-linkday-line-base（検証データ demo-linkday には触れない）。
//     連携コード → 保護者ごとのつながり → 空き枠のお知らせ（きょうだいは 1 通）→ 月の通数の上限 →
//     10 分ごとの処理（時刻を進めて呼ぶ）を通す。
//
//   LINKDAY_LINE_PROJECT=demo-linkday node tool/verify/line_base_emulator.cjs --app
//     検証データの事業所で、ダミーの保護者を連携コードからつなぐ（画面で連携の状態を見る用）。
//     きょうだい（同じ保護者）・保護者 2 人・ブロック中・古い形の連携を作る。
//   LINKDAY_LINE_PROJECT=demo-linkday node tool/verify/line_base_emulator.cjs --app-usage <通数>
//     今月の通数を書く（ホームの知らせを見る用。4,050 以上で出る。0 で消す）。
//   LINKDAY_LINE_PROJECT=demo-linkday node tool/verify/line_base_emulator.cjs --tick <ISO の時刻>
//     10 分ごとの処理を、その時刻として 1 回呼ぶ（段3-0 では送るものは無い）。
'use strict';
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const PROJECT = process.env.LINKDAY_LINE_PROJECT || 'demo-linkday-line-base';
const HOST = process.env.FIRESTORE_EMULATOR_HOST || '127.0.0.1:8080';
if (!PROJECT.startsWith('demo-')) throw new Error('demo- プロジェクト以外では実行しません');
if (!/^(127\.0\.0\.1|localhost|\[::1\]):\d+$/.test(HOST)) {
  throw new Error(`ループバック以外の Firestore には接続しません: ${HOST}`);
}
process.env.FIRESTORE_EMULATOR_HOST = HOST;
process.env.GCLOUD_PROJECT = PROJECT;
delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
process.env.METADATA_SERVER_DETECTION = 'none';

const req = require('node:module').createRequire(path.join(ROOT, 'functions', 'package.json'));
const lib = (m) => require(path.join(ROOT, 'functions', 'lib', m));
const {initializeApp} = req('firebase-admin/app');
const {getFirestore} = req('firebase-admin/firestore');
const {setLineApiForTest} = lib('line/client.js');
const {processWebhookEvents} = lib('lineWebhook.js');
const {handleSendVacancyNotice} = lib('sendVacancyNotice.js');
const {handleSlotPostback} = lib('slotPostback.js');
const {buildPostbackData} = lib('slotMessage.js');
const {makeSlotId} = lib('slots.js');
const {handleLineUnlink} = lib('lineUnlink.js');
const {runLineTick, reserveSendMark} = lib('lineTick.js');
const {monthKeyJst} = lib('line/usage.js');
const {todayKeyJst} = lib('slotSchedule.js');

initializeApp({projectId: PROJECT});
const db = getFirestore();

// LINE への送信は記録するだけ。宛先は伏せた形で持つ
const sent = [];
const mask = (u) => (typeof u === 'string' ? `${u.slice(0, 3)}…${u.slice(-2)}` : u);
setLineApiForTest({
  async pushMessage(_t, to, m) { sent.push({kind: 'push', to: mask(to), m}); return {ok: true, httpStatus: 200}; },
  async pushText(_t, to, text) { sent.push({kind: 'push', to: mask(to), text}); return {ok: true, httpStatus: 200}; },
  async replyText(_t, token, text) { sent.push({kind: 'reply', token, text}); return {ok: true, httpStatus: 200}; },
  async replyMessage(_t, token, m) { sent.push({kind: 'reply', token, m}); return {ok: true, httpStatus: 200}; },
});

const SECRET = 'verify-only-salt'; // 検証用の値（本物のチャネルシークレットではない）
// 形式だけの架空の LINE の ID（実在しない）
const P = (n) => 'U' + String(n).repeat(32).slice(0, 32);
const RAW = [P(1), P(2), P(3), P(5), P(6), P(7)];

let evN = 0;
const textEv = (userId, text) => ({
  type: 'message', replyToken: `rt-${++evN}`, webhookEventId: `verify-${Date.now()}-${evN}`,
  source: {userId, type: 'user'}, message: {type: 'text', text},
});
const unfollowEv = (userId) => ({type: 'unfollow', webhookEventId: `verify-uf-${++evN}`, source: {userId, type: 'user'}});
const callable = (data, uid) => ({data, auth: {uid, token: {}}, rawRequest: {}, acceptsStreaming: false});
const fcol = (fid, c) => db.collection(`facilities/${fid}/${c}`);

const results = [];
const check = (name, ok, detail = '') => {
  results.push({name, ok});
  console.log(`${ok ? 'OK ' : 'NG '} ${name}${detail ? `  (${detail})` : ''}`);
};

let codeN = 0;
/** 連携コードを作って、保護者がそれを LINE で送ったのと同じ処理を通す */
async function linkByCode(userId, customerId, facilityId) {
  const c = `V${String(++codeN).padStart(5, '0')}`.slice(0, 6);
  await db.collection('linking_codes').doc(c).set({
    code: c, customerId, expiresAt: new Date(Date.now() + 86400000),
    ...(facilityId ? {facilityId} : {}),
  });
  const r = await processWebhookEvents(db, 'verify-token', [textEv(userId, c)], SECRET);
  return r[0];
}

async function clearProject() {
  const res = await fetch(`http://${HOST}/emulator/v1/projects/${PROJECT}/databases/(default)/documents`, {method: 'DELETE'});
  if (!res.ok) throw new Error(`clear failed ${res.status}`);
}

/** 生の LINE の ID が lineContacts と古い形の保存先の外に無いこと */
async function rawIdOutsideContacts(fid) {
  const hits = [];
  const cols = ['lineLinkStatus', 'lineMessageLog', 'lineUsage', 'lineSendMarks'];
  for (const c of cols) {
    for (const d of (await fcol(fid, c).get()).docs) {
      const t = JSON.stringify(d.data());
      if (RAW.some((u) => t.includes(u))) hits.push(`${c}/${d.id}`);
    }
  }
  for (const c of ['slots', 'notification_logs']) {
    for (const d of (await db.collection(c).get()).docs) {
      const t = JSON.stringify(d.data());
      if (RAW.some((u) => t.includes(u))) hits.push(`${c}/${d.id}`);
    }
  }
  return hits;
}

async function runIsolated() {
  await clearProject();
  const FAC = 'fac-line-base';
  const OTHER = 'fac-line-other';
  const today = todayKeyJst(new Date());
  const b = db.batch();
  b.set(db.collection('facilities').doc(FAC), {name: '検証用'});
  b.set(db.collection('facilities').doc(OTHER), {name: '別の検証用'});
  b.set(db.collection('memberships').doc('staff-uid'), {facilityId: FAC});
  for (const k of ['k-absent', 'k-sib1', 'k-sib2', 'k-two', 'k-legacy']) {
    b.set(fcol(FAC, 'customers').doc(k), {name: `架空 ${k}`, isActive: true, regularDays: []});
  }
  b.set(fcol(OTHER, 'customers').doc('k-other'), {name: '架空 k-other', isActive: true});
  // 古い形の連携（段3-0 より前）
  b.set(db.collection('line_linkage').doc('k-legacy'), {customerId: 'k-legacy', lineUserId: P(7)});
  b.set(fcol(FAC, 'settings').doc('app'), {lineAutomation: {monthlyLimit: 3}});
  await b.commit();

  // 1. 連携コード: きょうだい（同じ保護者）・保護者 2 人・事業所の無い古いコード・ほかの事業所のコード
  await linkByCode(P(1), 'k-sib1', FAC);
  await linkByCode(P(1), 'k-sib2', FAC);
  await linkByCode(P(2), 'k-two', FAC);
  await linkByCode(P(3), 'k-two', null); // 古いコード（事業所なし）→ 児童のいる事業所を探してつなぐ
  const wrong = await linkByCode(P(5), 'k-other', FAC); // 事業所 FAC に k-other はいない
  const contacts = (await fcol(FAC, 'lineContacts').get()).docs.map((d) => d.data());
  const p1 = contacts.find((c) => (c.childIds || []).includes('k-sib1'));
  check('きょうだい: 同じ保護者に児童 2 人', p1 && p1.childIds.length === 2 && p1.childIds.includes('k-sib2'));
  const two = (await fcol(FAC, 'lineLinkStatus').doc('k-two').get()).data();
  check('保護者 2 人: 上書きせず 2 人つながる', two?.linked === true && two?.contactCount === 2, `${two?.contactCount}`);
  check('事業所の違うコードではつながらない',
    !(await fcol(FAC, 'lineLinkStatus').doc('k-other').get()).exists &&
      !(await fcol(OTHER, 'lineLinkStatus').doc('k-other').get()).exists, wrong?.action ?? '');

  // 2. 空き枠のお知らせ: アプリの送る LINE の ID は使わない。きょうだいは 1 通・ボタンは児童ごと
  sent.length = 0;
  await fcol(FAC, 'attendance').doc(`${today}_k-absent`).set({date: today, customerId: 'k-absent', status: 'absent'});
  const out = await handleSendVacancyNotice(callable({
    date: today, message: '検証用の空き枠のお知らせ',
    recipients: ['k-sib1', 'k-sib2', 'k-two', 'k-legacy'].map((c) => ({customerId: c, lineUserId: P(9), childName: `架空 ${c}`})),
    sourceAbsentCustomerId: 'k-absent',
  }, 'staff-uid'), db, 'verify-token', SECRET);
  const pushes = sent.filter((s) => s.kind === 'push');
  const toSib = pushes.filter((s) => s.to === mask(P(1)));
  check('アプリから渡した LINE の ID には送らない', !pushes.some((s) => s.to === mask(P(9))));
  check('きょうだいは保護者に 1 通', toSib.length === 1, `${toSib.length}`);
  const sibButtons = JSON.stringify(toSib[0]?.m ?? {}).match(/"displayText":"[^"]*さんで応募します"/g)?.length ?? 0;
  check('その 1 通に児童ごとのボタン', sibButtons === 2, `${sibButtons}`);
  // 上限 3 通: 保護者 1・2・3 で 3 通 → 古い形（4 通目）は止まる
  const statusOf = (c) => out.results.find((r) => r.customerId === c)?.status;
  check('月の通数の上限で止める（止めたものは送らない）',
    out.quotaStopped === true && pushes.length === 3 && statusOf('k-legacy') !== 'sent',
    `${pushes.length} 通・${JSON.stringify(out.results.map((r) => `${r.customerId}:${r.status}`))}`);
  const usage = (await fcol(FAC, 'lineUsage').doc(monthKeyJst(new Date())).get()).data();
  check('今月の通数が数えられ、止めた時刻が残る', usage?.count === 3 && !!usage?.stoppedAt, `${usage?.count}`);
  const logLegacy = await db.collection('notification_logs').doc(`${today}_k-legacy`).get();
  check('止めた児童の送信の記録は残さない（上限を上げればもう一度送れる）', !logLegacy.exists);

  // 3. 応募: 保護者 1 がきょうだいの 2 人目のボタンを押す → その児童で確定
  const slotId = makeSlotId(today, 'k-absent');
  const slot = (await db.collection('slots').doc(slotId).get()).data();
  const pb = await handleSlotPostback(db, 'verify-token', {
    type: 'postback', replyToken: 'rt-pb', webhookEventId: `verify-pb-${Date.now()}`,
    source: {userId: P(1)}, postback: {data: buildPostbackData('claim', slotId, slot.linkCode, 'k-sib2')},
  }, SECRET);
  const after = (await db.collection('slots').doc(slotId).get()).data();
  check('きょうだいのボタン: 押した児童で確定', pb.outcome === 'claimed' && after.claimedBy?.customerId === 'k-sib2',
    `${pb.outcome} ${after.claimedBy?.customerId}`);

  // 4. ブロック → つながりは残るが送れない印
  await processWebhookEvents(db, 'verify-token', [unfollowEv(P(2))], SECRET);
  const two2 = (await fcol(FAC, 'lineLinkStatus').doc('k-two').get()).data();
  check('ブロック: その保護者だけブロック中、もう 1 人で連携は続く',
    two2.contacts.filter((c) => c.blocked).length === 1 && two2.linked === true);

  // 5. 外す（担当の事業所の職員だけ）
  const one = two2.contacts.find((c) => !c.blocked);
  const un = await handleLineUnlink(callable({customerId: 'k-two', contactId: one.contactId}, 'staff-uid'), db);
  const two3 = (await fcol(FAC, 'lineLinkStatus').doc('k-two').get()).data();
  check('保護者を 1 人外す', two3.contacts.length === 1 && two3.linked === false, JSON.stringify(un));
  let denied = false;
  try { await handleLineUnlink(callable({customerId: 'k-two'}, 'no-member-uid'), db); } catch (e) { denied = /permission|所属/.test(String(e.code ?? e.message)); }
  check('所属の無い人は外せない', denied);

  // 6. 履歴に生の LINE の ID が無い
  const hits = await rawIdOutsideContacts(FAC);
  check('生の LINE の ID は lineContacts の外に書かれない', hits.length === 0, hits.join(','));
  const logs = (await fcol(FAC, 'lineMessageLog').get()).docs.map((d) => d.data().kind);
  check('履歴: つなぐ・送る・押す・ブロック・外すが残る',
    ['link', 'vacancy', 'postback', 'unfollow', 'unlink'].every((k) => logs.includes(k)), [...new Set(logs)].join(','));

  // 7. 10 分ごとの処理（時刻を進めて呼ぶ）。段3-0 では送るものは無い
  await fcol(FAC, 'settings').doc('app').set({lineAutomation: {enabled: true, monthlyLimit: 3}}, {merge: true});
  const before = sent.length;
  const t1 = await runLineTick(db, new Date('2026-12-12T10:00:00Z')); // 土 19:00（日本時間）
  const t2 = await runLineTick(db, new Date('2026-12-13T02:00:00Z')); // 日 11:00
  const f1 = t1.facilities.find((f) => f.facilityId === FAC);
  check('10 分ごとの処理: 事業所を回り、送るものが無ければ何も送らない',
    f1?.enabled === true && f1.due === 0 && t2.facilities.length >= 2 && sent.length === before);
  // 送る回の印: 同じ回は 2 度目が断られる（本物の create）
  const m1 = await reserveSendMark(db, {facilityId: FAC, markId: '2026-W50_verify', kind: 'verify', now: new Date()});
  const m2 = await reserveSendMark(db, {facilityId: FAC, markId: '2026-W50_verify', kind: 'verify', now: new Date()});
  check('送る回の印: 同じ回は 1 度だけ', m1 === true && m2 === false);
}

/** 検証データの事業所に、ダミーの保護者を連携コードからつなぐ（画面で確かめる用） */
async function runApp() {
  const mem = await db.collection('memberships').get();
  const fid = mem.docs.map((d) => d.data().facilityId).find((f) => typeof f === 'string');
  if (!fid) throw new Error('検証データの所属が見つかりません（seed を先に）');
  const kids = (await fcol(fid, 'customers').where('isActive', '==', true).get()).docs
    .sort((a, b) => a.id.localeCompare(b.id));
  if (kids.length < 6) throw new Error('児童が足りません（seed を先に）');
  const [s1, s2, two, blocked, legacy] = kids.slice(0, 5);
  await linkByCode(P(1), s1.id, fid); // きょうだい
  await linkByCode(P(1), s2.id, fid);
  await linkByCode(P(2), two.id, fid); // 保護者 2 人
  await linkByCode(P(3), two.id, fid);
  await linkByCode(P(5), blocked.id, fid); // ブロック中
  await processWebhookEvents(db, 'verify-token', [unfollowEv(P(5))], SECRET);
  // 古い形の連携（段3-0 より前。最上位の line_linkage と顧客の文書）
  await db.collection('line_linkage').doc(legacy.id).set({customerId: legacy.id, lineUserId: P(7)});
  await fcol(fid, 'customers').doc(legacy.id).set({lineUserId: P(7)}, {merge: true});
  const name = (d) => d.data().name;
  console.log(JSON.stringify({
    facility: '検証データの事業所',
    siblings: [name(s1), name(s2)], twoGuardians: name(two), blocked: name(blocked), legacy: name(legacy),
  }));
  const hits = await rawIdOutsideContacts(fid);
  check('検証データ: 生の LINE の ID は lineContacts の外に書かれない', hits.length === 0, hits.join(','));
}

async function runAppUsage(count) {
  const mem = await db.collection('memberships').get();
  const fid = mem.docs.map((d) => d.data().facilityId).find((f) => typeof f === 'string');
  const ref = fcol(fid, 'lineUsage').doc(monthKeyJst(new Date()));
  if (count <= 0) {
    await ref.delete();
    check('検証データ: 今月の通数を消した', true);
    return;
  }
  await ref.set({month: monthKeyJst(new Date()), count, limit: 4500, ...(count >= 4500 ? {stoppedAt: new Date()} : {})});
  check(`検証データ: 今月の通数を ${count} 通にした`, true);
}

(async () => {
  const arg = (k) => { const i = process.argv.indexOf(k); return i >= 0 ? process.argv[i + 1] : undefined; };
  const appOnly = (k) => { if (PROJECT !== 'demo-linkday') throw new Error(`${k} は LINKDAY_LINE_PROJECT=demo-linkday のときだけ`); };
  if (process.argv.includes('--app')) {
    appOnly('--app');
    await runApp();
  } else if (process.argv.includes('--app-usage')) {
    appOnly('--app-usage');
    await runAppUsage(parseInt(arg('--app-usage') ?? '0', 10));
  } else if (process.argv.includes('--tick')) {
    const at = new Date(arg('--tick') ?? '');
    if (Number.isNaN(at.getTime())) throw new Error('--tick には ISO の時刻を（例: 2026-12-12T10:00:00Z）');
    const r = await runLineTick(db, at);
    console.log(JSON.stringify(r));
    check('10 分ごとの処理を 1 回呼んだ', true);
  } else {
    if (PROJECT === 'demo-linkday') throw new Error('検証データを消さないため、既定のプロジェクトで実行してください');
    await runIsolated();
  }
  const ng = results.filter((r) => !r.ok).length;
  console.log(`LINE への送信（記録のみ・外へは送っていない）: ${sent.length} 件`);
  console.log(ng === 0 ? `すべて OK（${results.length} 件）` : `NG ${ng} 件`);
  process.exit(ng === 0 ? 0 : 1);
})().catch((e) => { console.error('失敗:', e); process.exit(1); });
