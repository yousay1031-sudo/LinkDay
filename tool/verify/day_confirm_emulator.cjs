#!/usr/bin/env node
// 【検証環境のみ】利用当日の確認（段3-C）を、ローカルの Firestore エミュレータで確かめる。
//
//   - Functions の本体（functions/lib。npm --prefix functions run build の結果）を、
//     エミュレータの Firestore につないで直接呼ぶ（本物の transaction で確かめる）。
//   - LINE への送信は、テストと同じ差し替え（setLineApiForTest）で記録するだけ。外へは送らない。
//   - プロジェクトは demo- で始まるものだけ。接続先はループバックだけ。本番には接続しない。
//   - 外への接続は block_external.cjs で止める（NODE_OPTIONS で読み込む）。
//   - LINE の ID は形式だけの架空の値（'U' + 数字）。出力には伏せた形でしか出さない。
//
// 実行（WSL）:
//   NODE_OPTIONS="--require $(pwd)/tool/verify/block_external.cjs" \
//     node tool/verify/day_confirm_emulator.cjs
//     既定のプロジェクトは demo-linkday-day-confirm（検証データ demo-linkday には触れない）。
//     設定が「使わない」なら何も送らない → 送る（きょうだいは 1 通・保護者 2 人は最初に連携した人）→
//     はい・いいえ → 中止（予定と出席）→ 取り消し → 再送 → 電話待ち、を時刻を進めて通す。
//
//   LINKDAY_LINE_PROJECT=demo-linkday node tool/verify/day_confirm_emulator.cjs --app
//     検証データの事業所で、今日の当日の確認の状態を作る（画面で見る用）:
//     送った・はい・中止・電話待ち・LINE 未連携。設定の「当日の確認」を「使う」にする。
'use strict';
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const PROJECT = process.env.LINKDAY_LINE_PROJECT || 'demo-linkday-day-confirm';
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
const {runLineTick} = lib('lineTick.js');
const {monthKeyJst} = lib('line/usage.js');
const {todayKeyJst} = lib('slotSchedule.js');
const dc = lib('dayConfirm.js');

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
const pushes = () => sent.filter((s) => s.kind === 'push');

const SECRET = 'verify-only-salt'; // 検証用の値（本物のチャネルシークレットではない）
const TOKEN = 'verify-token'; // 検証用の値（本物のアクセストークンではない）
// 形式だけの架空の LINE の ID（実在しない）
const P = (n) => 'U' + String(n).repeat(32).slice(0, 32);
const RAW = [1, 2, 3, 5, 6, 8, 9].map(P);

let evN = 0;
const textEv = (userId, text) => ({
  type: 'message', replyToken: `rt-${++evN}`, webhookEventId: `verify-dc-${Date.now()}-${evN}`,
  source: {userId, type: 'user'}, message: {type: 'text', text},
});
const fcol = (fid, c) => db.collection(`facilities/${fid}/${c}`);

const results = [];
const check = (name, ok, detail = '') => {
  results.push({name, ok});
  console.log(`${ok ? 'OK ' : 'NG '} ${name}${detail ? `  (${detail})` : ''}`);
};

let codeN = 0;
/** 連携コードを作って、保護者がそれを LINE で送ったのと同じ処理を通す */
async function linkByCode(userId, customerId, facilityId) {
  const c = `D${String(++codeN).padStart(5, '0')}`.slice(0, 6);
  await db.collection('linking_codes').doc(c).set({
    code: c, customerId, facilityId, expiresAt: new Date(Date.now() + 86400000),
  });
  return (await processWebhookEvents(db, TOKEN, [textEv(userId, c)], SECRET))[0];
}

/** 保護者がボタンを押す（署名を確かめたあとの処理を、その時刻として呼ぶ） */
async function press(userId, facilityId, dateKey, customerId, reply, now) {
  return dc.handleDayConfirmPostback(db, TOKEN, {
    replyToken: `rt-${++evN}`, webhookEventId: `verify-dcpb-${Date.now()}-${evN}`,
    source: {userId}, postback: {data: dc.buildDayConfirmData({facilityId, dateKey, customerId, reply})},
  }, SECRET, now);
}

async function clearProject() {
  const res = await fetch(`http://${HOST}/emulator/v1/projects/${PROJECT}/databases/(default)/documents`, {method: 'DELETE'});
  if (!res.ok) throw new Error(`clear failed ${res.status}`);
}

/** 生の LINE の ID が lineContacts の外に無いこと */
async function rawIdOutsideContacts(fid) {
  const hits = [];
  for (const c of ['pickupConfirmations', 'lineConfirmTargets', 'lineLinkStatus', 'lineMessageLog', 'lineUsage', 'lineSendMarks', 'scheduleEntries', 'attendance']) {
    for (const d of (await fcol(fid, c).get()).docs) {
      const t = JSON.stringify(d.data());
      if (RAW.some((u) => t.includes(u))) hits.push(`${c}/${d.id}`);
    }
  }
  return hits;
}

const tick = (at) => runLineTick(db, at, [dc.dayConfirmProvider(TOKEN)]);
const conf = async (fid, dateKey, cid) =>
  (await fcol(fid, 'pickupConfirmations').doc(`${dateKey}_${cid}`).get()).data();

async function runIsolated() {
  await clearProject();
  const FAC = 'fac-day-confirm';
  const D = '2026-12-14'; // 月曜
  const at = (hm) => dc.jstAt(D, hm);
  const b = db.batch();
  b.set(db.collection('facilities').doc(FAC), {name: '検証用'});
  const kids = {
    'k-a': '14:40', 'k-b': null, 'k-sib1': '15:00', 'k-sib2': '15:00', 'k-two': '15:20', 'k-none': '14:00',
  };
  for (const [k, time] of Object.entries(kids)) {
    b.set(fcol(FAC, 'customers').doc(k), {name: `架空 ${k}`, isActive: true, regularDays: [1, 2, 3, 4, 5]});
    b.set(fcol(FAC, 'scheduleEntries').doc(`${D}_${k}`), {
      date: D, customerId: k, customerName: `架空 ${k}`, weekKey: '2026-W51', status: 'planned',
      ...(time ? {pickupTime: time} : {}),
    });
  }
  b.set(fcol(FAC, 'attendance').doc(`${D}_k-b`), {date: D, customerId: 'k-b', customerName: '架空 k-b', status: 'scheduled'});
  await b.commit();
  await linkByCode(P(5), 'k-a', FAC);
  await linkByCode(P(6), 'k-b', FAC);
  await linkByCode(P(1), 'k-sib1', FAC); // きょうだい（同じ保護者）
  await linkByCode(P(1), 'k-sib2', FAC);
  await linkByCode(P(2), 'k-two', FAC); // 保護者 2 人（最初に連携した P(2) に送る）
  await new Promise((r) => setTimeout(r, 20));
  await linkByCode(P(3), 'k-two', FAC);
  sent.length = 0;
  const settings = fcol(FAC, 'settings').doc('app');
  const nothing = async (label) => {
    const r = await tick(at('11:00'));
    const docs = (await fcol(FAC, 'pickupConfirmations').get()).size;
    check(`設定が${label}: 保護者に何も送らず、記録も作らない`, sent.length === 0 && docs === 0,
      `送信 ${sent.length}・記録 ${docs}・${JSON.stringify(r.facilities.map((f) => f.due))}`);
  };

  // 1. 設定が「使わない」なら何も送らない（既定・大元だけ・当日の確認だけ）
  await nothing('無い（既定）');
  await settings.set({lineAutomation: {enabled: true}});
  await nothing('「自動送信を使う」だけ');
  await settings.set({lineAutomation: {enabled: false, dayConfirmEnabled: true}});
  await nothing('「当日の確認を使う」だけ');

  // 2. 両方「使う」: 11:00 に送る
  await settings.set({lineAutomation: {enabled: true, dayConfirmEnabled: true}});
  await tick(at('10:50'));
  check('送る時刻より前は送らない', sent.length === 0);
  await tick(at('11:00'));
  const p1 = pushes();
  check('送る: 4 通（k-a・k-b・きょうだいで 1 通・保護者 2 人の児童は 1 通）', p1.length === 4, `${p1.length}`);
  const sib = p1.filter((s) => s.to === mask(P(1)));
  const sibText = JSON.stringify(sib[0]?.m ?? {});
  check('きょうだいは 1 通に 2 人分のボタン', sib.length === 1 && sibText.includes('架空 k-sib1') && sibText.includes('架空 k-sib2'));
  check('保護者 2 人: 最初に連携した保護者だけに送る',
    p1.some((s) => s.to === mask(P(2))) && !p1.some((s) => s.to === mask(P(3))));
  const ta = JSON.stringify(p1.find((s) => s.to === mask(P(5)))?.m ?? {});
  const tb = JSON.stringify(p1.find((s) => s.to === mask(P(6)))?.m ?? {});
  check('お迎えの時刻のある児童は時刻入りの文面', ta.includes('14:40にお迎えに上がる予定'));
  check('時刻の無い児童は時刻の無い文面', tb.includes('本日ご利用予定です。ご利用でよろしいでしょうか。'));
  check('LINE 未連携の児童は送らず「未連携」の記録', (await conf(FAC, D, 'k-none'))?.status === 'not_linked');
  await tick(at('11:10'));
  check('同じ日は 2 度送らない（10 分後の処理）', pushes().length === 4);

  // 3. 返事
  const ra = await press(P(5), FAC, D, 'k-a', 'y', at('11:05'));
  check('はい → 確認済み', ra.outcome === 'yes' && (await conf(FAC, D, 'k-a'))?.status === 'yes', ra.outcome);
  const rx = await press(P(9), FAC, D, 'k-a', 'n', at('11:05'));
  check('ほかの人のボタンは受け付けない', rx.outcome === 'not_yours', rx.outcome);
  const rn = await press(P(6), FAC, D, 'k-b', 'n', at('11:06'));
  const lastReply = sent.filter((s) => s.kind === 'reply').pop();
  check('いいえ → 「本当によろしいですか」を返信で',
    rn.outcome === 'confirm_no' && JSON.stringify(lastReply?.m ?? {}).includes('本当によろしいですか'), rn.outcome);
  const rc = await press(P(6), FAC, D, 'k-b', 'cx', at('11:07'));
  const eb = (await fcol(FAC, 'scheduleEntries').doc(`${D}_k-b`).get()).data();
  const ab = (await fcol(FAC, 'attendance').doc(`${D}_k-b`).get()).data();
  check('中止 → 予定はお休み・出席は欠席（理由付き）',
    rc.outcome === 'cancelled' && eb.status === 'cancelled' && ab.status === 'absent' &&
      ab.absenceReason === '保護者が LINE で中止（当日）', `${rc.outcome} ${eb.status} ${ab.status}`);
  const rr = await press(P(6), FAC, D, 'k-b', 'y', at('11:30'));
  const eb2 = (await fcol(FAC, 'scheduleEntries').doc(`${D}_k-b`).get()).data();
  const ab2 = (await fcol(FAC, 'attendance').doc(`${D}_k-b`).get()).data();
  check('締め切り前の取り消し → 予定と出席を元に戻す',
    rr.outcome === 'restored' && eb2.status === 'planned' && ab2.status === 'scheduled', rr.outcome);
  await press(P(6), FAC, D, 'k-b', 'cx', at('11:31'));
  const late = await press(P(6), FAC, D, 'k-b', 'y', at('13:01'));
  check('締め切り（時刻の無い児童は 13:00）を過ぎた取り消しは受け付けない', late.outcome === 'after_cutoff', late.outcome);

  // 4. 返事が無い → 再送 → 電話待ち
  const before = pushes().length;
  await tick(at('12:01'));
  check('60 分たっても返事が無い → 1 回再送（きょうだい・保護者 2 人の児童）',
    pushes().length === before + 2 && (await conf(FAC, D, 'k-sib1'))?.status === 'resent' &&
      (await conf(FAC, D, 'k-two'))?.status === 'resent', `${pushes().length - before}`);
  await tick(at('12:11'));
  check('再送は 1 度だけ', pushes().length === before + 2);
  await tick(at('13:02'));
  const w = await conf(FAC, D, 'k-two');
  check('再送しても返事が無い → 電話待ち（送らない）',
    w?.status === 'phone_wait' && w?.phoneWaitReason === 'no_answer' && pushes().length === before + 2);
  check('はい・中止の児童は電話待ちにしない',
    (await conf(FAC, D, 'k-a'))?.status === 'yes' && (await conf(FAC, D, 'k-b'))?.status === 'cancelled');

  // 5. 通数: 返信は数えない。生の LINE の ID は書かない
  const usage = (await fcol(FAC, 'lineUsage').doc(monthKeyJst(at('11:00'))).get()).data();
  check('今月の通数はプッシュだけを数える（返信は数えない）', usage?.count === pushes().length,
    `通数 ${usage?.count}・プッシュ ${pushes().length}・返信 ${sent.length - pushes().length}`);
  const hits = await rawIdOutsideContacts(FAC);
  check('生の LINE の ID は lineContacts の外に書かれない', hits.length === 0, hits.join(','));
}

/** 検証データの事業所で、今日の当日の確認の状態を作る（画面で見る用） */
async function runApp() {
  const mem = await db.collection('memberships').get();
  const fid = mem.docs.map((d) => d.data().facilityId).find((f) => typeof f === 'string');
  if (!fid) throw new Error('検証データの所属が見つかりません（seed を先に）');
  const D = todayKeyJst(new Date());
  const at = (hm) => dc.jstAt(D, hm);
  const targets = await dc.listDayTargets(db, fid, D);
  if (targets.length < 5) throw new Error(`今日の予定のある児童が足りません（${targets.length} 名。seed を先に）`);
  const [yes, cancel, wait, later] = targets;
  // 当日の確認を「使う」（ほかの設定はそのまま）
  const sref = fcol(fid, 'settings').doc('app');
  const cur = ((await sref.get()).data() ?? {}).lineAutomation ?? {};
  await sref.set({lineAutomation: {...cur, enabled: true, dayConfirmEnabled: true}}, {merge: true});
  const settings = lib('line/automationSettings.js')
    .sanitizeLineAutomation({...cur, enabled: true, dayConfirmEnabled: true});
  await linkByCode(P(8), yes.customerId, fid);
  await linkByCode(P(8), cancel.customerId, fid); // きょうだい（同じ保護者）
  await linkByCode(P(9), wait.customerId, fid);
  // 1 回目（11:00）: 連携した 3 名に送る。ほかは「LINE 未連携」
  await dc.sendDayConfirmations(db, {facilityId: fid, settings, now: at('11:00'), accessToken: TOKEN});
  await press(P(8), fid, D, yes.customerId, 'y', at('11:05'));
  await press(P(8), fid, D, cancel.customerId, 'n', at('11:06'));
  await press(P(8), fid, D, cancel.customerId, 'cx', at('11:07'));
  await dc.followUpDayConfirmations(db, {facilityId: fid, settings, now: at('12:01'), accessToken: TOKEN});
  await dc.followUpDayConfirmations(db, {facilityId: fid, settings, now: at('13:02'), accessToken: TOKEN});
  // あとから連携した児童に送る（「送った」を見る用）
  await linkByCode(P(5), later.customerId, fid);
  await fcol(fid, 'pickupConfirmations').doc(`${D}_${later.customerId}`).delete();
  await dc.sendDayConfirmations(db, {facilityId: fid, settings, now: at('13:05'), accessToken: TOKEN});

  const st = async (c) => (await conf(fid, D, c.customerId))?.status;
  const want = [[yes, 'yes', 'はい'], [cancel, 'cancelled', '中止'], [wait, 'phone_wait', '電話待ち'], [later, 'sent', '送った']];
  for (const [c, s, label] of want) {
    const got = await st(c);
    check(`検証データ: ${c.name}さん → ${label}`, got === s, got);
  }
  const notLinked = (await fcol(fid, 'pickupConfirmations').where('date', '==', D).get()).docs
    .filter((d) => d.data().status === 'not_linked').map((d) => d.data().customerName);
  check('検証データ: LINE 未連携の児童がいる', notLinked.length > 0, `${notLinked.length} 名`);
  const att = (await fcol(fid, 'attendance').doc(`${D}_${cancel.customerId}`).get()).data();
  console.log(JSON.stringify({
    date: D, yes: yes.name, cancelled: cancel.name, phoneWait: wait.name, sent: later.name,
    notLinked: notLinked.length, cancelledAttendance: att?.status ?? '（出席の記録なし）',
  }));
  const hits = await rawIdOutsideContacts(fid);
  check('検証データ: 生の LINE の ID は lineContacts の外に書かれない', hits.length === 0, hits.join(','));
}

(async () => {
  if (process.argv.includes('--app')) {
    if (PROJECT !== 'demo-linkday') throw new Error('--app は LINKDAY_LINE_PROJECT=demo-linkday のときだけ');
    await runApp();
  } else {
    if (PROJECT === 'demo-linkday') throw new Error('検証データを消さないため、既定のプロジェクトで実行してください');
    await runIsolated();
  }
  const ng = results.filter((r) => !r.ok).length;
  console.log(`LINE への送信（記録のみ・外へは送っていない）: プッシュ ${pushes().length} 件・返信 ${sent.length - pushes().length} 件`);
  console.log(ng === 0 ? `すべて OK（${results.length} 件）` : `NG ${ng} 件`);
  process.exit(ng === 0 ? 0 : 1);
})().catch((e) => { console.error('失敗:', e); process.exit(1); });
