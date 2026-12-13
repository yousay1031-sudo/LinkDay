#!/usr/bin/env node
// 【検証環境のみ】週の依頼・入力ページ・提出状況（段3-A）を、ローカルの Firestore エミュレータで確かめる。
//
//   - Functions の本体（functions/lib。npm --prefix functions run build の結果）を、
//     エミュレータの Firestore につないで直接呼ぶ（本物の transaction・create で確かめる）。
//   - LINE への送信は、テストと同じ差し替え（setLineApiForTest）で記録するだけ。外へは送らない。
//   - 入力ページの本人の確かめは偽物（ID トークン "verify:<n>" → 架空の LINE の ID）。本番の入口には無い。
//   - プロジェクトは demo- で始まるものだけ。接続先はループバックだけ。本番には接続しない。
//   - 外への接続は block_external.cjs で止める（NODE_OPTIONS で読み込む）。
//
// 実行（WSL）:
//   NODE_OPTIONS="--require $(pwd)/tool/verify/block_external.cjs" \
//     node tool/verify/weekly_request_emulator.cjs
//     既定のプロジェクトは demo-linkday-weekly（検証データ demo-linkday には触れない）。
//     使わない設定では何も送らない → 土 19:00 に依頼 → 入力ページ（本人の確かめ・自分の児童だけ）→
//     土 21:00・日 18:00 の再送は未提出だけ → 期日のあとは遅れ → 週が始まったら断る → 手での送り直し。
//
//   LINKDAY_LINE_PROJECT=demo-linkday node tool/verify/weekly_request_emulator.cjs --app
//     検証データの事業所で、来週の提出状況を作る（画面で見る用）。設定の「自動送信を使う」
//     「週の依頼を使う」を入れ、期日を「今日の今の時刻の少し前」にする（期日を過ぎた未提出を見るため）。
//     段3-B: 承認の画面で、注意の 4 種類（定員を超える・契約していない曜日・遅れ・職員が変更済み）と
//     「出し直し」がそれぞれ出るようにする（その日の定員を設定で合わせ、1 人の予定を職員が手で変えた形にする）。
'use strict';
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const PROJECT = process.env.LINKDAY_LINE_PROJECT || 'demo-linkday-weekly';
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
const {getFirestore, FieldValue} = req('firebase-admin/firestore');
const {setLineApiForTest} = lib('line/client.js');
const {processWebhookEvents} = lib('lineWebhook.js');
const {runLineTick, jstParts} = lib('lineTick.js');
const {monthKeyJst} = lib('line/usage.js');
const {sanitizeLineAutomation} = lib('line/automationSettings.js');
const wk = lib('weeklyRequest.js');
const ap = lib('weeklyApproval.js');

initializeApp({projectId: PROJECT});
const db = getFirestore();

const sent = [];
const mask = (u) => (typeof u === 'string' ? `${u.slice(0, 3)}…${u.slice(-2)}` : u);
setLineApiForTest({
  async pushMessage(_t, to, m) { sent.push({kind: 'push', to: mask(to), m}); return {ok: true, httpStatus: 200}; },
  async pushText(_t, to, text) { sent.push({kind: 'push', to: mask(to), text}); return {ok: true, httpStatus: 200}; },
  async replyText(_t, token, text) { sent.push({kind: 'reply', token, text}); return {ok: true, httpStatus: 200}; },
  async replyMessage(_t, token, m) { sent.push({kind: 'reply', token, m}); return {ok: true, httpStatus: 200}; },
});
const pushes = () => sent.filter((s) => s.kind === 'push');

const SECRET = 'verify-only-salt'; // 検証用の値（本物ではない）
const TOKEN = 'verify-token'; // 検証用の値（本物ではない）
const LIFF = '1234567890-Verify00'; // 形式だけの架空の値
const P = (n) => 'U' + String(n).repeat(32).slice(0, 32);
const RAW = [1, 2, 3, 4, 5, 6, 7, 8, 9].map(P);
const verify = async (t) => {
  const m = /^verify:([1-9])$/.exec(t);
  return m ? P(m[1]) : null;
};
const form = (body, now) =>
  wk.handleWeeklyForm(db, body, {verify, channelSecret: SECRET, liffId: LIFF, loginConfigured: true, now});

let evN = 0;
const textEv = (userId, text) => ({
  type: 'message', replyToken: `rt-${++evN}`, webhookEventId: `verify-wk-${Date.now()}-${evN}`,
  source: {userId, type: 'user'}, message: {type: 'text', text},
});
const unfollowEv = (userId) => ({type: 'unfollow', webhookEventId: `verify-wk-uf-${++evN}`, source: {userId, type: 'user'}});
const callable = (data, uid) => ({data, auth: {uid, token: {}}, rawRequest: {}, acceptsStreaming: false});
const fcol = (fid, c) => db.collection(`facilities/${fid}/${c}`);

const results = [];
const check = (name, ok, detail = '') => {
  results.push({name, ok});
  console.log(`${ok ? 'OK ' : 'NG '} ${name}${detail ? `  (${detail})` : ''}`);
};

let codeN = 0;
async function linkByCode(userId, customerId, facilityId) {
  const c = `W${String(++codeN).padStart(5, '0')}`.slice(0, 6);
  await db.collection('linking_codes').doc(c).set({
    code: c, customerId, facilityId, expiresAt: new Date(Date.now() + 86400000),
  });
  return (await processWebhookEvents(db, TOKEN, [textEv(userId, c)], SECRET))[0];
}

async function clearProject() {
  const res = await fetch(`http://${HOST}/emulator/v1/projects/${PROJECT}/databases/(default)/documents`, {method: 'DELETE'});
  if (!res.ok) throw new Error(`clear failed ${res.status}`);
}

async function rawIdOutsideContacts(fid) {
  const hits = [];
  for (const c of ['weeklySubmissions', 'weeklyRequests', 'weeklyResendMarks', 'lineLinkStatus', 'lineMessageLog', 'lineUsage', 'lineSendMarks']) {
    for (const d of (await fcol(fid, c).get()).docs) {
      const t = JSON.stringify(d.data());
      if (RAW.some((u) => t.includes(u))) hits.push(`${c}/${d.id}`);
    }
  }
  return hits;
}

const sub = async (fid, week, cid) => (await fcol(fid, 'weeklySubmissions').doc(`${week}_${cid}`).get()).data();
const days6 = (week, use) => week.days.map((date, i) => ({date, use: use[i]}));

async function runIsolated() {
  await clearProject();
  const FAC = 'fac-weekly';
  // 日本時間の 2026-12-12（土）〜12-14（月）
  const at = (day, hm) => {
    const [hh, mm] = hm.split(':').map(Number);
    return new Date(Date.UTC(2026, 11, day, hh - 9, mm));
  };
  const week = wk.targetWeekOf(at(12, '19:00'));
  const b = db.batch();
  b.set(db.collection('facilities').doc(FAC), {name: '検証用'});
  b.set(db.collection('memberships').doc('staff-uid'), {facilityId: FAC});
  for (const k of ['k-sib1', 'k-sib2', 'k-two', 'k-other', 'k-none']) {
    b.set(fcol(FAC, 'customers').doc(k), {name: `架空 ${k}`, isActive: true, regularDays: [1, 3, 5], school: '架空小学校', grade: '小2'});
  }
  b.set(fcol(FAC, 'schools').doc('s1'), {
    name: '架空小学校', types: [{id: 't5', name: '5時間'}], bands: [{id: 'all', name: '全学年', grades: [], times: {t5: '14:25'}}],
  });
  await b.commit();
  await linkByCode(P(1), 'k-sib1', FAC);
  await linkByCode(P(1), 'k-sib2', FAC);
  await linkByCode(P(2), 'k-two', FAC);
  await linkByCode(P(3), 'k-two', FAC);
  await linkByCode(P(4), 'k-other', FAC);
  sent.length = 0;
  const settings = fcol(FAC, 'settings').doc('app');
  const tick = (t, liff = LIFF) => runLineTick(db, t, [wk.weeklyProvider(TOKEN, liff)]);

  // 1. 使わない設定では何も届かない
  for (const [label, la] of [['無い（既定）', null], ['「自動送信を使う」だけ', {enabled: true}], ['「週の依頼を使う」だけ', {weeklyEnabled: true}]]) {
    if (la) await settings.set({lineAutomation: la});
    for (const t of [at(12, '19:00'), at(12, '21:00'), at(13, '18:00')]) await tick(t);
    const docs = (await fcol(FAC, 'weeklySubmissions').get()).size;
    check(`設定が${label}: 保護者に何も送らず、記録も作らない`, sent.length === 0 && docs === 0, `送信 ${sent.length}・記録 ${docs}`);
  }
  await settings.set({lineAutomation: {enabled: true, weeklyEnabled: true}});
  await tick(at(12, '19:00'), '');
  check('両方使う設定でも、入力ページ（LIFF）の ID が無ければ送らない', sent.length === 0);
  let denied = '';
  try { await wk.handleWeeklyResend(callable({customerId: 'k-two'}, 'staff-uid'), db, TOKEN, '', at(12, '19:30')); } catch (e) { denied = String(e.code); }
  check('手での送り直しも、入力ページの準備が無ければ断る', denied === 'failed-precondition' && sent.length === 0, denied);

  // 2. 依頼
  await tick(at(12, '18:50'));
  check('送る時刻より前は送らない', sent.length === 0);
  await tick(at(12, '19:00'));
  const p1 = pushes();
  check('依頼: 4 通（きょうだいで 1 通・保護者 2 人は両方・ほかの家庭）', p1.length === 4, `${p1.length}`);
  const sib = p1.filter((s) => s.to === mask(P(1)));
  const sibText = JSON.stringify(sib[0]?.m ?? {});
  check('きょうだいは 1 通に 2 人の名前・入力ページのボタン',
    sib.length === 1 && sibText.includes('架空 k-sib1さん・架空 k-sib2さん') && sibText.includes(`https://liff.line.me/${LIFF}?f=${FAC}`));
  check('未連携の児童は送らず「LINE 未連携」の記録', (await sub(FAC, week.weekKey, 'k-none'))?.status === 'not_linked');
  await tick(at(12, '19:10'));
  check('同じ回は 2 度送らない', pushes().length === 4);

  // 3. 入力ページ
  const bad = await form({action: 'load', idToken: 'forged', f: FAC}, at(12, '20:00'));
  check('偽の ID トークンは断る（何も読ませない）', bad.status === 401 && !JSON.stringify(bad.body).includes('架空'), `${bad.status}`);
  const none = await form({action: 'load', f: FAC}, at(12, '20:00'));
  check('ID トークンが無いと断る', none.status === 401);
  const l1 = await form({action: 'load', idToken: 'verify:1', f: FAC}, at(12, '20:00'));
  const names = (l1.body.children ?? []).map((c) => c.customerId);
  check('自分の児童だけ読める（きょうだい 2 人。ほかの家庭の児童は出ない）',
    l1.status === 200 && names.join(',') === 'k-sib1,k-sib2' && !JSON.stringify(l1.body).includes('k-two') && !JSON.stringify(l1.body).includes('k-other'),
    names.join(','));
  const mix = await form({
    action: 'submit', idToken: 'verify:1', f: FAC, w: week.weekKey,
    children: [{customerId: 'k-sib1', days: days6(week, [true, true, true, true, true, true])}, {customerId: 'k-other', days: days6(week, [true, true, true, true, true, true])}],
  }, at(12, '20:00'));
  check('ほかの家庭の児童を混ぜた提出は全体を断る（何も書かない）',
    mix.status === 403 && (await sub(FAC, week.weekKey, 'k-sib1'))?.status === 'not_submitted', `${mix.status}`);
  const ok = await form({
    action: 'submit', idToken: 'verify:3', f: FAC, w: week.weekKey,
    children: [{customerId: 'k-two', days: week.days.map((date, i) => (i === 0 ? {date, use: true, typeId: 't5'} : {date, use: i % 2 === 0}))}],
  }, at(12, '20:00'));
  const s2 = await sub(FAC, week.weekKey, 'k-two');
  check('提出: 申請として保存（遅れなし・予定には入れない）',
    ok.status === 200 && s2.status === 'submitted' && s2.late === false && s2.days[0].typeName === '5時間' &&
      (await fcol(FAC, 'scheduleEntries').get()).size === 0);

  // 4. 再送（未提出だけ）
  const before = pushes().length;
  await tick(at(12, '21:00'));
  const re = pushes().slice(before);
  check('再送は未提出の児童の保護者だけ（k-two は 2 人とも送らない）',
    re.length === 2 && !re.some((s) => s.to === mask(P(2)) || s.to === mask(P(3))), `${re.length}`);
  await tick(at(13, '18:00'));
  const req = (await fcol(FAC, 'weeklyRequests').doc(week.weekKey).get()).data();
  check('日曜の再送で「最後の知らせ」の印（ホームの未提出の印に使う）', !!req?.finalReminderAt);

  // 5. 期日のあと・週が始まったあと
  const late = await form({
    action: 'submit', idToken: 'verify:4', f: FAC, w: week.weekKey,
    children: [{customerId: 'k-other', days: days6(week, [false, false, true, false, false, false])}],
  }, at(13, '21:30'));
  check('期日のあとは受け付けて「遅れ」', late.status === 200 && (await sub(FAC, week.weekKey, 'k-other'))?.late === true);
  const closed = await form({
    action: 'submit', idToken: 'verify:1', f: FAC, w: week.weekKey,
    children: [{customerId: 'k-sib1', days: days6(week, [true, true, true, true, true, true])}],
  }, at(14, '08:00'));
  check('週が始まったら断る（施設へ電話）', closed.status === 409, `${closed.status}`);

  // 6. 手での送り直し
  const r1 = await wk.handleWeeklyResend(callable({customerId: 'k-sib1'}, 'staff-uid'), db, TOKEN, LIFF, at(13, '10:00'));
  const r2 = await wk.handleWeeklyResend(callable({customerId: 'k-sib2'}, 'staff-uid'), db, TOKEN, LIFF, at(13, '11:00'));
  check('手での送り直し: 保護者 1 人 1 日 1 回（きょうだいの 2 人目は送らない）',
    r1.sent === 1 && r2.sent === 0 && r2.skipped === 1, `${JSON.stringify(r1)} ${JSON.stringify(r2)}`);
  let noMember = '';
  try { await wk.handleWeeklyResend(callable({customerId: 'k-sib1'}, 'other-uid'), db, TOKEN, LIFF, at(13, '12:00')); } catch (e) { noMember = String(e.code); }
  check('所属の無い人は送り直せない', noMember === 'permission-denied', noMember);

  // 7. 承認の結果の知らせ（段3-B）。承認の欄はアプリが書く形をここで置く
  await form({action: 'submit', idToken: 'verify:1', f: FAC, w: week.weekKey, children: [
    {customerId: 'k-sib1', days: days6(week, [true, false, true, false, true, false])},
    {customerId: 'k-sib2', days: days6(week, [true, false, true, false, true, false])},
  ]}, at(13, '20:00'));
  const setApproval = async (cid, kinds, state) => {
    const x = await sub(FAC, week.weekKey, cid);
    const days = Object.fromEntries(x.days.map((d, i) => [d.date, {
      decision: kinds[i] ?? 'approved', use: d.use, typeId: d.typeId ?? null, typeName: d.typeName ?? null,
      time: kinds[i] === 'modified' ? '16:00' : (d.time ?? null), pickupTime: kinds[i] === 'modified' ? '16:00' : null,
    }]));
    await fcol(FAC, 'weeklySubmissions').doc(`${week.weekKey}_${cid}`).set({approval: {
      revision: x.revision, days, previous: null, previousRevision: null, state, complete: true,
      notify: kinds.some((k) => k && k !== 'approved'), decidedAt: at(13, '22:00'), staffId: 's-v', staffName: '検証の職員',
    }}, {merge: true});
  };
  await setApproval('k-sib1', ['skipped'], 'partial');
  await setApproval('k-sib2', [null, null, 'modified'], 'approved');
  await setApproval('k-other', [], 'approved');
  const notice = (ids) => ap.handleWeeklyApprovalNotice(callable({weekKey: week.weekKey, customerIds: ids}, 'staff-uid'), db, TOKEN, at(13, '22:01'));
  const b0 = pushes().length;
  const n1 = await notice(['k-sib1', 'k-sib2', 'k-other']);
  const np = pushes().slice(b0);
  const npText = JSON.stringify(np[0] ?? {});
  check('承認の結果: 見送り・直しのある家庭だけ・きょうだいは 1 通（すべて申請どおりの家庭には送らない）',
    np.length === 1 && np[0].to === mask(P(1)) && n1.sent === 1 && n1.notNeeded === 1, JSON.stringify(n1));
  check('承認の結果: 文面に児童ごとの見送り・直し', npText.includes('見送りました') && npText.includes('直しました'));
  const n2 = await notice(['k-sib1', 'k-sib2']);
  check('同じ承認は 2 度知らせない', pushes().length === b0 + 1, JSON.stringify(n2));
  const rn = (await sub(FAC, week.weekKey, 'k-sib1'))?.resultNotice;
  check('知らせの記録（送った・止まっていない）', rn?.sent === 1 && rn?.stopped === false, JSON.stringify(rn));
  let otherFac = '';
  try { await ap.handleWeeklyApprovalNotice(callable({weekKey: week.weekKey, customerIds: ['k-sib1']}, 'other-uid'), db, TOKEN); } catch (e) { otherFac = String(e.code); }
  check('承認の結果: 所属の無い人は送れない', otherFac === 'permission-denied', otherFac);
  await form({action: 'submit', idToken: 'verify:1', f: FAC, w: week.weekKey, children: [
    {customerId: 'k-sib1', days: days6(week, [false, false, true, false, true, false])},
  ]}, at(13, '20:30'));
  const rs = await sub(FAC, week.weekKey, 'k-sib1');
  check('承認のあとに出し直すと、承認の欄は残り（前の承認）、申請の回が進む（承認待ちに戻る）',
    rs.revision === 2 && rs.approval?.revision === 1 && rs.approval?.state === 'partial', `rev=${rs.revision} ap=${rs.approval?.revision}`);

  // 8. 通数と生の ID
  const usage = (await fcol(FAC, 'lineUsage').doc(monthKeyJst(at(12, '19:00'))).get()).data();
  check('今月の通数は push の数', usage?.count === pushes().length, `${usage?.count} / ${pushes().length}`);
  const hits = await rawIdOutsideContacts(FAC);
  check('生の LINE の ID は lineContacts の外に書かれない', hits.length === 0, hits.join(','));
}

/** 検証データの事業所で、来週の提出状況を作る（画面で見る用） */
/**
 * アプリの「承認」（WeeklyApprovalService._decideOne）と同じ書き方で、申請どおりにすべての日を承認する。
 *  - 使う日: 予定が無ければ作る（利用曜日なら通常・違えば追加）。お休みなら利用に戻す。時刻の申請があれば入れる
 *  - 使わない日: 利用の予定をお休みにする
 *  - 予定の担当者は「保護者の申請（承認：職員名）」、承認の欄（決めた内容・状態）を書く
 */
async function approveLikeApp(fid, week, kid, staffName, at) {
  const x = await sub(fid, week.weekKey, kid.id);
  const c = kid.data();
  const regular = c.regularDays ?? [];
  const entriesCol = fcol(fid, 'scheduleEntries');
  const mine = (await entriesCol.where('weekKey', '==', week.weekKey).where('customerId', '==', kid.id).get()).docs
    .map((d) => d.data()).filter((e) => e.status !== 'cancelled');
  const times = mine.length ? [mine[0].plannedStartTime ?? null, mine[0].plannedEndTime ?? null] : [null, null];
  const stamp = {updatedAt: FieldValue.serverTimestamp(), updatedByStaffId: null,
    updatedByStaffName: `保護者の申請（承認：${staffName}）`};
  const days = {};
  for (const d of x.days) {
    const dec = d.use
      ? {decision: 'approved', use: true, typeId: d.typeId ?? null, typeName: d.typeName ?? null, time: d.time ?? null, pickupTime: d.time ?? null}
      : {decision: 'approved', use: false, typeId: null, typeName: null, time: null, pickupTime: null};
    days[d.date] = dec;
    const ref = entriesCol.doc(`${d.date}_${kid.id}`);
    const cur = (await ref.get()).data();
    const wd = ((new Date(`${d.date}T00:00:00Z`).getUTCDay() + 6) % 7) + 1;
    const useStatus = regular.includes(wd) ? 'planned' : 'additional';
    if (dec.use) {
      if (!cur) {
        await ref.set({
          date: d.date, weekKey: week.weekKey, customerId: kid.id, customerName: c.name, status: useStatus,
          plannedStartTime: times[0], plannedEndTime: times[1], transportLocationIndex: null, noPickup: false, note: null,
          pickupTime: dec.pickupTime, pickupTimeSource: dec.pickupTime == null ? null : 'guardian',
          ...stamp, createdAt: FieldValue.serverTimestamp(),
        });
      } else {
        const up = {};
        if (cur.status === 'cancelled') up.status = useStatus;
        if (dec.pickupTime != null) Object.assign(up, {pickupTime: dec.pickupTime, pickupTimeSource: 'guardian'});
        await ref.update({...up, ...stamp});
      }
    } else if (cur && cur.status !== 'cancelled') {
      await ref.update({status: 'cancelled', ...stamp});
    }
  }
  await fcol(fid, 'weeklySubmissions').doc(`${week.weekKey}_${kid.id}`).set({approval: {
    revision: x.revision, days, previous: null, previousRevision: null, state: 'approved', complete: true, notify: false,
    decidedAt: at, staffId: null, staffName,
  }, updatedAt: FieldValue.serverTimestamp(), updatedByStaffId: null, updatedByStaffName: staffName}, {merge: true});
}

async function runApp() {
  const mem = await db.collection('memberships').get();
  const fid = mem.docs.map((d) => d.data().facilityId).find((f) => typeof f === 'string');
  if (!fid) throw new Error('検証データの所属が見つかりません（seed を先に）');
  const now = new Date();
  const {weekday, minutes} = jstParts(now);
  if (minutes < 30) throw new Error('日本時間の 0:30 より後に実行してください（期日を今日の少し前にするため）');
  const kids = (await fcol(fid, 'customers').where('isActive', '==', true).get()).docs.sort((a, b) => a.id.localeCompare(b.id));
  if (kids.length < 8) throw new Error('児童が足りません（seed を先に）');
  const [s1, s2, two, late, wait1, wait2, blocked] = kids;
  // 設定: 自動送信と週の依頼を使う。期日を今日の今の時刻の 20 分前にする（期日を過ぎた未提出を見るため）
  const sref = fcol(fid, 'settings').doc('app');
  const cur = ((await sref.get()).data() ?? {}).lineAutomation ?? {};
  const dl = minutes - 20;
  const la = {
    ...cur,
    enabled: true,
    weeklyEnabled: true,
    weeklyDeadline: {weekday, time: `${String(Math.floor(dl / 60)).padStart(2, '0')}:${String(dl % 60).padStart(2, '0')}`},
  };
  await sref.set({lineAutomation: la}, {merge: true});
  const settings = sanitizeLineAutomation(la);
  // 架空の保護者をつなぐ（番号は入力ページの as=）
  await linkByCode(P(1), s1.id, fid); // きょうだい
  await linkByCode(P(1), s2.id, fid);
  await linkByCode(P(2), two.id, fid); // 保護者 2 人
  await linkByCode(P(3), two.id, fid);
  await linkByCode(P(4), late.id, fid);
  await linkByCode(P(5), wait1.id, fid);
  await linkByCode(P(6), wait2.id, fid);
  await linkByCode(P(9), blocked.id, fid); // ブロック中 → LINE 未連携
  // お迎え場所（2026-12-13）: 場所 3 つ・場所 1 つ・ふだんはお迎えなし の児童を、保護者 as=7 につなぐ
  const used = new Set([s1, s2, two, late, wait1, wait2, blocked].map((d) => d.id));
  const rest = kids.filter((d) => !used.has(d.id));
  const nLoc = (d) => (d.data().transportLocations ?? []).filter((l) => l && l.address).length;
  const k3 = rest.find((d) => nLoc(d) === 3 && d.data().usualNoPickup !== true);
  const k1 = rest.find((d) => nLoc(d) === 1 && d.data().usualNoPickup !== true);
  const kn = rest.find((d) => d.data().usualNoPickup === true);
  if (!k3 || !k1 || !kn) throw new Error('お迎え場所の確かめに使う児童が見つかりません（seed を先に）');
  for (const d of [k3, k1, kn]) await linkByCode(P(7), d.id, fid);
  await processWebhookEvents(db, TOKEN, [unfollowEv(P(9))], SECRET);
  const week = wk.targetWeekOf(now);
  // 段3-B: 承認の画面のダミー。来週の予定（seed が定期利用曜日から作る）を見て選ぶ
  const entries = (await fcol(fid, 'scheduleEntries').where('weekKey', '==', week.weekKey).get()).docs.map((d) => d.data());
  const has = (cid, date) => entries.some((e) => e.customerId === cid && e.date === date && e.status !== 'cancelled');
  const i1 = week.days.findIndex((d) => has(s1.id, d)); // 職員が変更済みにする日
  const rd2 = s2.data().regularDays ?? [];
  const i2 = week.days.findIndex((_d, i) => !rd2.includes(i + 1)); // 契約していない曜日
  if (i1 < 0 || i2 < 0) throw new Error('来週の予定が見つかりません（seed を先に）');
  let cap = Math.max(1, entries.filter((e) => e.date === week.days[i2] && e.status !== 'cancelled').length);
  await sref.set({maxStudentsPerDay: cap}, {merge: true}); // その日をちょうど定員に → 足すと超える
  // 依頼（期日の 1 時間前）と、最後の再送（期日の 30 分前）
  const before = new Date(now.getTime() - 80 * 60000);
  await wk.sendWeekly(db, {facilityId: fid, settings, now: before, accessToken: TOKEN, liffId: LIFF, kind: 'request'});
  // きょうだいは期日の前に提出、保護者 2 人の児童は 2 人目が出し直し、もう 1 人は期日のあとに提出（遅れ）
  const pattern = (use) => week.days.map((date, i) => ({date, use: use[i]}));
  const p1 = pattern([true, false, true, false, true, false]);
  p1[i1] = {date: week.days[i1], use: true, time: '15:10'};
  const p2 = pattern([true, true, false, false, true, false]);
  p2[i2] = {date: week.days[i2], use: true};
  await form({action: 'submit', idToken: 'verify:1', f: fid, w: week.weekKey, children: [
    {customerId: s1.id, days: p1},
    {customerId: s2.id, days: p2},
  ]}, new Date(now.getTime() - 60 * 60000));
  // 職員がその日の予定を手で 13:00 にした（申請の 15:10 と違う → 職員が変更済み）
  await fcol(fid, 'scheduleEntries').doc(`${week.days[i1]}_${s1.id}`).set({
    pickupTime: '13:00', pickupTimeSource: 'manual', updatedAt: FieldValue.serverTimestamp(),
    updatedByStaffName: '検証の職員', updatedByStaffId: null,
  }, {merge: true});
  await form({action: 'submit', idToken: 'verify:2', f: fid, w: week.weekKey, children: [
    {customerId: two.id, days: pattern([true, true, true, true, true, false])},
  ]}, new Date(now.getTime() - 50 * 60000));
  // 職員がすべて承認した（アプリの承認と同じ書き方: 予定に入れ・承認の欄を書く）
  // → そのあと 2 人目の保護者が出し直す → 「出し直し」。前に承認して入れた予定は残る
  await approveLikeApp(fid, week, two, '検証の職員', new Date(now.getTime() - 45 * 60000));
  { // 承認で予定が増えたので、定員を数え直す（その日をちょうど定員に）
    const n = (await fcol(fid, 'scheduleEntries').where('date', '==', week.days[i2]).get()).docs
      .filter((d) => d.data().status !== 'cancelled').length;
    cap = Math.max(1, n);
    await sref.set({maxStudentsPerDay: cap}, {merge: true});
  }
  await form({action: 'submit', idToken: 'verify:3', f: fid, w: week.weekKey, children: [
    {customerId: two.id, days: pattern([false, true, false, true, false, true])},
  ]}, new Date(now.getTime() - 40 * 60000));
  // 出し直しで「使わない」にした日のうち、前の承認で入れた予定が利用のまま残っている日（承認の画面で「休む」）
  const restDays = [];
  {
    const x2 = await sub(fid, week.weekKey, two.id);
    for (const d of x2.days) {
      if (d.use || !x2.approval?.days?.[d.date]?.use) continue;
      const e = (await fcol(fid, 'scheduleEntries').doc(`${d.date}_${two.id}`).get()).data();
      if (e && e.status !== 'cancelled') restDays.push(d.date);
    }
  }
  await wk.sendWeekly(db, {
    facilityId: fid, settings, now: new Date(now.getTime() - 30 * 60000), accessToken: TOKEN, liffId: LIFF,
    kind: 'reminder', reminderNo: settings.weeklyReminders.length,
  });
  await form({action: 'submit', idToken: 'verify:4', f: fid, w: week.weekKey, children: [
    {customerId: late.id, days: pattern([false, false, true, false, false, false])},
  ]}, new Date(now.getTime() - 5 * 60000));

  const st = async (c) => (await sub(fid, week.weekKey, c.id)) ?? {};
  const want = [
    [s1, (x) => x.status === 'submitted' && !x.late, '提出済み'],
    [two, (x) => x.status === 'submitted' && x.revision === 2 && x.approval?.revision === 1, '出し直し（承認のあと・2 回目）'],
    [two, () => restDays.length > 0, `出し直し: 前に承認して入れた「利用」を「使わない」にした日（${restDays.join('・')}）→ 印は「休む」`],
    [s1, (x) => x.days?.[i1]?.time === '15:10', `職員が変更済み（${week.days[i1]}: 申請 15:10・予定は手で 13:00）`],
    [s2, (x) => x.days?.[i2]?.use === true, `契約していない曜日・定員を超える（${week.days[i2]}・定員 ${cap}名）`],
    [late, (x) => x.status === 'submitted' && x.late === true, '提出済み・遅れ'],
    [wait1, (x) => x.status === 'not_submitted' && x.noticeCount >= 2, '未提出（期日を過ぎた・依頼と再送。知らせの回数は保護者ごとに数える）'],
    [blocked, (x) => x.status === 'not_linked', 'LINE 未連携（ブロック中）'],
  ];
  for (const [c, ok, label] of want) {
    const x = await st(c);
    check(`検証データ: ${c.data().name}さん → ${label}`, ok(x), `${x.status} late=${x.late} rev=${x.revision} notice=${x.noticeCount}`);
  }
  const req = (await fcol(fid, 'weeklyRequests').doc(week.weekKey).get()).data();
  check('検証データ: 最後の再送の印（ホームの「未提出 N名」が出る）', !!req?.finalReminderAt);
  console.log(JSON.stringify({
    week: week.weekKey, days: `${week.days[0]}〜${week.days[5]}`,
    guardians: {
      'as=1': `${s1.data().name}・${s2.data().name}（きょうだい）`,
      'as=2 / as=3': `${two.data().name}（保護者 2 人）`,
      'as=4': late.data().name, 'as=5': wait1.data().name, 'as=6': wait2.data().name,
      'as=7': `${k3.data().name}（場所 3 つ）・${k1.data().name}（場所 1 つ）・${kn.data().name}（ふだんはお迎えなし）`,
    },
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
  console.log(`LINE への送信（記録のみ・外へは送っていない）: プッシュ ${pushes().length} 件`);
  console.log(ng === 0 ? `すべて OK（${results.length} 件）` : `NG ${ng} 件`);
  process.exit(ng === 0 ? 0 : 1);
})().catch((e) => { console.error('失敗:', e); process.exit(1); });
