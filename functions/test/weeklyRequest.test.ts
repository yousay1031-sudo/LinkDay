/**
 * 段3-A（2026-12-10）: 週の依頼・保護者の入力ページ・提出状況
 *  - 使わない設定（既定）・入力ページの ID が無いときは何も送らない
 *  - 依頼: 保護者ごとに 1 通（きょうだいはまとめる）・保護者 2 人は両方・未連携は送らず記録だけ
 *  - 再送: 未提出の児童のいる保護者にだけ。最後の再送で「最後の知らせ」の印
 *  - 入力ページ: ID トークンが無い・偽物は断る。ほかの家庭の児童は読めない・書けない。
 *    週の月〜土を 1 回ずつ。型はその児童の学校のものだけ。期日のあとは「遅れ」。週が始まったら断る
 *  - 職員の手での送り直し: 所属必須・使わない設定では断る・保護者 1 人 1 日 1 回
 * LINE には送らない（FakeLineApi）。ID はすべて形式だけの架空の値。
 */
import type {CallableRequest} from 'firebase-functions/v2/https';

import {setLineApiForTest} from '../src/line/client';
import {hashLineUserId} from '../src/slots';
import {runLineTick} from '../src/lineTick';
import {
  DEFAULT_LINE_AUTOMATION,
  sanitizeLineAutomation,
} from '../src/line/automationSettings';
import {
  deadlineLabel,
  handleWeeklyForm,
  handleWeeklyResend,
  lineIdTokenVerifier,
  targetWeekOf,
  weeklyProvider,
  type WeeklyFormDeps,
} from '../src/weeklyRequest';
import {FakeFirestore} from './fakeFirestore';
import {FakeLineApi} from './fakeLineApi';

const SECRET = 'dummy-channel-secret-for-test';
const TOKEN = 'dummy-access-token-for-test';
const LIFF = '1234567890-AbcdEfgh'; // 形式だけの架空の値
const FAC = 'fac-x';
const OTHER = 'fac-y';
const WEEK = '2026-W51'; // 12/14（月）〜
const DAYS = ['2026-12-14', '2026-12-15', '2026-12-16', '2026-12-17', '2026-12-18', '2026-12-19'];
const CUR = ['2026-12-07', '2026-12-08', '2026-12-09', '2026-12-10', '2026-12-11', '2026-12-12'];
// 形式だけの架空の LINE の ID（実在しない）
const P1 = 'U' + '1'.repeat(32); // きょうだい kid-a・kid-b
const P2 = 'U' + '2'.repeat(32); // kid-c の最初の保護者
const P3 = 'U' + '3'.repeat(32); // kid-c の 2 人目の保護者
const P4 = 'U' + '4'.repeat(32); // ほかの家庭（kid-g）
const P5 = 'U' + '5'.repeat(32); // ブロック中（kid-h）
const h = (u: string) => hashLineUserId(u, SECRET);
/** 日本時間の 2026-12-{day} の時刻 */
const at = (day: number, hm: string) => {
  const [hh, mm] = hm.split(':').map((s) => parseInt(s, 10));
  return new Date(Date.UTC(2026, 11, day, hh - 9, mm));
};
const SAT = (hm: string) => at(12, hm);
const SUN = (hm: string) => at(13, hm);

let db: FakeFirestore;
let line: FakeLineApi;
const fcol = (c: string, f = FAC) => `facilities/${f}/${c}`;

function kid(id: string, extra: Record<string, unknown> = {}, f = FAC) {
  db.seed(fcol('customers', f), id, {name: `架空 ${id}`, isActive: true, regularDays: [1, 3, 5], ...extra});
}

function contact(user: string, kids: string[], linkedAt: Date, blocked = false, f = FAC) {
  const cid = h(user);
  db.seed(fcol('lineContacts', f), cid, {contactId: cid, lineUserId: user, childIds: kids, linkedAt, blocked});
  for (const k of kids) {
    const cur = db.get(fcol('lineLinkStatus', f), k);
    const list = ((cur?.contacts as unknown[]) ?? []).concat([{contactId: cid, linkedAt, blocked}]);
    db.seed(fcol('lineLinkStatus', f), k, {customerId: k, linked: true, contactCount: list.length, contacts: list});
  }
}

function settings(la: Record<string, unknown>) {
  db.seed(fcol('settings'), 'app', {lineAutomation: la});
}

const ON = {enabled: true, weeklyEnabled: true};

function seed() {
  kid('kid-a', {school: '架空小学校', grade: '小3'});
  kid('kid-b', {school: ' 架空小学校 ', grade: '小1'});
  kid('kid-c');
  kid('kid-d'); // 未連携
  kid('kid-e', {isActive: false}); // 在籍終了（P1 につながったまま）
  kid('kid-g');
  kid('kid-h'); // ブロック中の保護者だけ
  db.seed(fcol('schools'), 's1', {
    name: '架空小学校',
    types: [
      {id: 't5', name: '5時間'},
      {id: 't6', name: '6時間'},
    ],
    bands: [
      {id: 'all', name: '全学年', grades: [], times: {t5: '14:25', t6: '15:15'}},
      {id: 'b2', name: '低学年', grades: ['小1', '小2'], times: {t5: '13:40'}},
    ],
  });
  contact(P1, ['kid-a', 'kid-b', 'kid-e'], new Date('2026-12-01T00:00:00Z'));
  contact(P2, ['kid-c'], new Date('2026-12-02T00:00:00Z'));
  contact(P3, ['kid-c'], new Date('2026-12-03T00:00:00Z'));
  contact(P4, ['kid-g'], new Date('2026-12-04T00:00:00Z'));
  contact(P5, ['kid-h'], new Date('2026-12-05T00:00:00Z'), true);
  db.seed('memberships', 'staff-1', {facilityId: FAC});
  // 別の事業所（同じ保護者 P1 がつながっていない）
  kid('kid-z', {}, OTHER);
}

const tick = (t: Date, liff = LIFF) =>
  runLineTick(db.asFirestore(), t, [weeklyProvider(TOKEN, liff)]);
const pushesTo = (u: string) => line.pushMessageCalls.filter((c) => c.lineUserId === u);
const sub = (k: string) => db.get(fcol('weeklySubmissions'), `${WEEK}_${k}`);

/** 偽の確かめ: "tok:<LINE の ID>" だけを本人と認める（それ以外は偽物） */
const fakeVerify = async (t: string) => (t.startsWith('tok:') ? t.slice(4) : null);
const deps = (now: Date, extra: Partial<WeeklyFormDeps> = {}): WeeklyFormDeps => ({
  verify: fakeVerify,
  channelSecret: SECRET,
  liffId: LIFF,
  loginConfigured: true,
  now,
  ...extra,
});
const form = (body: Record<string, unknown>, now = SAT('20:00'), extra: Partial<WeeklyFormDeps> = {}) =>
  handleWeeklyForm(db.asFirestore(), body, deps(now, extra));

const daysInput = (use: boolean[], extra: (i: number) => Record<string, unknown> = () => ({})) =>
  DAYS.map((date, i) => ({date, use: use[i], ...(use[i] ? extra(i) : {})}));

const req = (data: unknown, uid = 'staff-1') =>
  ({data, auth: {uid, token: {}}, rawRequest: {}, acceptsStreaming: false}) as unknown as CallableRequest<unknown>;
const resend = (customerId: string, now = SUN('10:00'), uid = 'staff-1', liff = LIFF) =>
  handleWeeklyResend(req({customerId}, uid), db.asFirestore(), TOKEN, liff, now);

beforeEach(() => {
  db = new FakeFirestore();
  line = new FakeLineApi();
  setLineApiForTest(line);
  seed();
});

afterAll(() => setLineApiForTest(null));

describe('使わない設定では何も届かない', () => {
  it('既定の設定では土日の送る時刻を通しても何も送らず、記録も作らない', async () => {
    for (const t of [SAT('19:00'), SAT('21:00'), SUN('18:00'), SUN('21:10')]) await tick(t);
    expect(line.pushCalls).toHaveLength(0);
    expect(line.pushMessageCalls).toHaveLength(0);
    expect(db.docs(fcol('weeklySubmissions'))).toEqual({});
    expect(db.docs(fcol('weeklyRequests'))).toEqual({});
    expect(db.docs(fcol('lineSendMarks'))).toEqual({});
  });

  it('「自動送信を使う」だけ・「週の依頼を使う」だけでは送らない', async () => {
    settings({enabled: true});
    await tick(SAT('19:00'));
    settings({enabled: false, weeklyEnabled: true});
    await tick(SAT('21:00'));
    expect(line.pushMessageCalls).toHaveLength(0);
    expect(db.docs(fcol('weeklySubmissions'))).toEqual({});
  });

  it('両方入っていても、入力ページ（LIFF）の ID が無ければ送らない', async () => {
    settings(ON);
    await tick(SAT('19:00'), '');
    expect(line.pushMessageCalls).toHaveLength(0);
    expect(db.docs(fcol('lineSendMarks'))).toEqual({});
  });

  it('手での送り直しも、使わない設定では断る（送らない）', async () => {
    await expect(resend('kid-c')).rejects.toMatchObject({code: 'failed-precondition'});
    expect(line.pushMessageCalls).toHaveLength(0);
  });

  it('設定の既定値: 使わない・土 19:00・再送 土 21:00 と 日 18:00・期日 日 21:00', () => {
    const s = sanitizeLineAutomation(undefined);
    expect(s.weeklyEnabled).toBe(false);
    expect(s.weeklyRequest).toEqual({weekday: 6, time: '19:00'});
    expect(s.weeklyReminders).toEqual([
      {weekday: 6, time: '21:00'},
      {weekday: 7, time: '18:00'},
    ]);
    expect(s.weeklyDeadline).toEqual({weekday: 7, time: '21:00'});
    expect(sanitizeLineAutomation({weeklyEnabled: 'yes'}).weeklyEnabled).toBe(false);
    expect(DEFAULT_LINE_AUTOMATION.templates.weeklyRequest).toContain('{deadline}');
  });
});

describe('依頼と再送', () => {
  beforeEach(() => settings(ON));

  it('対象の週は次の週の月〜土。期日は今の週の日曜 21:00', () => {
    expect(targetWeekOf(SAT('19:00'))).toEqual({weekKey: WEEK, days: DAYS});
    expect(targetWeekOf(SUN('23:59')).weekKey).toBe(WEEK);
    expect(targetWeekOf(at(14, '00:00')).weekKey).toBe('2026-W52');
    expect(deadlineLabel(SUN('21:00'))).toBe('12/13（日）21:00');
  });

  it('送る時刻より前は送らない。19:00 に保護者ごとに 1 通（きょうだいは 1 通・保護者 2 人は両方）', async () => {
    await tick(SAT('18:50'));
    expect(line.pushMessageCalls).toHaveLength(0);
    await tick(SAT('19:00'));
    expect(pushesTo(P1)).toHaveLength(1);
    expect(pushesTo(P2)).toHaveLength(1);
    expect(pushesTo(P3)).toHaveLength(1);
    expect(pushesTo(P4)).toHaveLength(1);
    expect(pushesTo(P5)).toHaveLength(0); // ブロック中
    expect(line.pushMessageCalls).toHaveLength(4);
    const m = JSON.stringify(pushesTo(P1)[0].message);
    expect(m).toContain('架空 kid-aさん・架空 kid-bさん');
    expect(m).not.toContain('kid-e'); // 在籍終了
    expect(m).toContain(`https://liff.line.me/${LIFF}?f=${FAC}`);
    expect(m).toContain('期日: 12/13（日）21:00');
    expect(m).toContain('12/14（月）〜12/19（土）');
    // 同じ回は 2 度送らない
    await tick(SAT('19:10'));
    expect(line.pushMessageCalls).toHaveLength(4);
  });

  it('提出の記録: つながっている児童は未提出、未連携・ブロック中だけの児童は「LINE 未連携」。知らせた回数', async () => {
    await tick(SAT('19:00'));
    expect(sub('kid-a')).toMatchObject({status: 'not_submitted', noticeCount: 1, customerName: '架空 kid-a'});
    expect(sub('kid-c')).toMatchObject({status: 'not_submitted', noticeCount: 2}); // 保護者 2 人に送った
    expect(sub('kid-d')).toMatchObject({status: 'not_linked', noticeCount: 0});
    expect(sub('kid-h')).toMatchObject({status: 'not_linked'});
    expect(sub('kid-e')).toBeUndefined();
    expect(db.get(fcol('weeklyRequests'), WEEK)).toMatchObject({requestSent: 4});
  });

  it('再送は未提出の児童のいる保護者にだけ（2 人のどちらかが出せば、2 人とも送らない）。最後の再送で印', async () => {
    await tick(SAT('19:00'));
    const r = await form({
      action: 'submit',
      idToken: `tok:${P3}`,
      f: FAC,
      w: WEEK,
      children: [{customerId: 'kid-c', days: daysInput([true, false, true, false, true, false])}],
    });
    expect(r.status).toBe(200);
    line.pushMessageCalls = [];
    await tick(SAT('21:00'));
    expect(pushesTo(P1)).toHaveLength(1);
    expect(pushesTo(P4)).toHaveLength(1);
    expect(pushesTo(P2)).toHaveLength(0);
    expect(pushesTo(P3)).toHaveLength(0);
    expect(JSON.stringify(pushesTo(P1)[0].message)).toContain('【再送】');
    expect(db.get(fcol('weeklyRequests'), WEEK)?.finalReminderAt).toBeUndefined();
    expect(sub('kid-a')?.noticeCount).toBe(2);
    await tick(SUN('18:00'));
    expect(pushesTo(P1)).toHaveLength(2);
    expect(db.get(fcol('weeklyRequests'), WEEK)?.finalReminderAt).toEqual(SUN('18:00'));
  });
});

describe('入力ページ（本人の確かめと、自分の児童だけ）', () => {
  beforeEach(() => settings(ON));

  it('準備ができていないとき（LIFF の ID・LINE ログインのチャネルが無い）は「準備中」と答えて止まる', async () => {
    const c = await form({action: 'config'}, SAT('20:00'), {liffId: ''});
    expect(c.body).toMatchObject({configured: false});
    expect(String(c.body.message)).toContain('準備中');
    const l = await form({action: 'load', idToken: `tok:${P1}`, f: FAC}, SAT('20:00'), {loginConfigured: false});
    expect(l.status).toBe(503);
    expect((await form({action: 'config'})).body).toMatchObject({configured: true, liffId: LIFF});
  });

  it('ID トークンが無い・偽物・長すぎるときは断る（何も読ませない）', async () => {
    for (const idToken of [undefined, '', 'forged-token', 'x'.repeat(5000)]) {
      const r = await form({action: 'load', idToken, f: FAC});
      expect(r.status).toBe(401);
      expect(JSON.stringify(r.body)).not.toContain('架空');
    }
    // 確かめた結果が LINE の ID の形でなければ断る
    const r = await form({action: 'load', idToken: 'tok:not-a-line-id', f: FAC});
    expect(r.status).toBe(401);
  });

  it('自分の児童だけが読める（ほかの家庭の児童・在籍終了の児童の名前は出ない）', async () => {
    const r = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    expect(r.status).toBe(200);
    const kids = r.body.children as Array<Record<string, unknown>>;
    expect(kids.map((k) => k.customerId)).toEqual(['kid-a', 'kid-b']);
    const all = JSON.stringify(r.body);
    for (const other of ['kid-c', 'kid-d', 'kid-e', 'kid-g', 'kid-h']) expect(all).not.toContain(other);
    expect(r.body.week).toMatchObject({weekKey: WEEK});
    expect((r.body.week as {days: unknown[]}).days).toHaveLength(6);
    expect(r.body.deadlineLabel).toBe('12/13（日）21:00');
    expect(r.body.late).toBe(false);
  });

  it('つながっていない事業所・ブロック中・つながりの無い LINE は断る', async () => {
    expect((await form({action: 'load', idToken: `tok:${P1}`, f: OTHER})).status).toBe(403);
    expect((await form({action: 'load', idToken: `tok:${P5}`, f: FAC})).status).toBe(403);
    expect((await form({action: 'load', idToken: `tok:U${'9'.repeat(32)}`, f: FAC})).status).toBe(403);
    expect((await form({action: 'load', idToken: `tok:${P1}`, f: '../x'})).status).toBe(403);
  });

  it('ほかの家庭の児童を 1 人でも混ぜた提出は、全体を断る（何も書かない）', async () => {
    const r = await form({
      action: 'submit',
      idToken: `tok:${P1}`,
      f: FAC,
      w: WEEK,
      children: [
        {customerId: 'kid-a', days: daysInput([true, true, true, true, true, true])},
        {customerId: 'kid-c', days: daysInput([false, false, false, false, false, false])},
      ],
    });
    expect(r.status).toBe(403);
    expect(sub('kid-a')).toBeUndefined();
    expect(sub('kid-c')).toBeUndefined();
    // 在籍終了の児童も書けない
    const r2 = await form({
      action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK,
      children: [{customerId: 'kid-e', days: daysInput([true, true, true, true, true, true])}],
    });
    expect(r2.status).toBe(403);
    // 偽の ID トークンでは書けない
    const r3 = await form({
      action: 'submit', idToken: 'forged', f: FAC, w: WEEK,
      children: [{customerId: 'kid-a', days: daysInput([true, true, true, true, true, true])}],
    });
    expect(r3.status).toBe(401);
    expect(sub('kid-a')).toBeUndefined();
  });

  it('下校の型はその児童の学校・学年のもの（学年のまとまりの下校時刻）', async () => {
    const r = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const kids = r.body.children as Array<{customerId: string; types: unknown}>;
    expect(kids[0].types).toEqual([
      {id: 't5', name: '5時間', dismissal: '14:25'},
      {id: 't6', name: '6時間', dismissal: '15:15'},
    ]);
    expect(kids[1].types).toEqual([
      {id: 't5', name: '5時間', dismissal: '13:40'},
      {id: 't6', name: '6時間', dismissal: null},
    ]);
    const c = await form({action: 'load', idToken: `tok:${P2}`, f: FAC});
    expect((c.body.children as Array<{types: unknown}>)[0].types).toEqual([]); // 学校の登録なし
  });

  it('「先週と同じ」の元: 今の週の予定（無ければ利用曜日）', async () => {
    for (const [i, d] of CUR.entries()) {
      if (i === 1 || i === 4) {
        db.seed(fcol('scheduleEntries'), `${d}_kid-a`, {
          date: d, customerId: 'kid-a', status: i === 4 ? 'cancelled' : 'planned', pickupTime: '14:35',
        });
      }
    }
    const r = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const kids = r.body.children as Array<{lastWeek: Array<{date: string; use: boolean; time: string | null}>}>;
    expect(kids[0].lastWeek.map((d) => d.use)).toEqual([false, true, false, false, false, false]);
    expect(kids[0].lastWeek[1]).toMatchObject({date: DAYS[1], time: '14:35'});
    expect(kids[1].lastWeek.map((d) => d.use)).toEqual([true, false, true, false, true, false]); // 利用曜日
  });

  it('提出: 申請として保存（予定には入れない）。何度でも直せる。保護者 2 人は後に出した方', async () => {
    const days = daysInput([true, false, true, false, true, false], (i) =>
      i === 0 ? {typeId: 't6'} : i === 2 ? {time: '15:30'} : {}
    );
    const r = await form({action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK, children: [{customerId: 'kid-a', days}]});
    expect(r.status).toBe(200);
    expect(r.body.late).toBe(false);
    const s = sub('kid-a')!;
    expect(s).toMatchObject({status: 'submitted', late: false, revision: 1, submittedBy: h(P1)});
    expect((s.days as unknown[])[0]).toEqual({date: DAYS[0], use: true, typeId: 't6', typeName: '6時間', time: null});
    expect((s.days as unknown[])[2]).toEqual({date: DAYS[2], use: true, typeId: null, typeName: null, time: '15:30'});
    expect(JSON.stringify(s)).not.toContain(P1); // 生の LINE の ID は書かない
    expect(db.docs(fcol('scheduleEntries'))).toEqual({}); // 予定には入れない
    await form({action: 'submit', idToken: `tok:${P2}`, f: FAC, w: WEEK, children: [{customerId: 'kid-c', days: daysInput([true, true, true, true, true, true])}]});
    await form({action: 'submit', idToken: `tok:${P3}`, f: FAC, w: WEEK, children: [{customerId: 'kid-c', days: daysInput([false, false, false, false, false, true])}]}, SAT('20:05'));
    const c = sub('kid-c')!;
    expect(c).toMatchObject({revision: 2, submittedBy: h(P3)});
    expect((c.days as Array<{use: boolean}>).map((d) => d.use)).toEqual([false, false, false, false, false, true]);
    // 読み直すと、出した中身が返る
    const l = await form({action: 'load', idToken: `tok:${P2}`, f: FAC});
    expect((l.body.children as Array<{submitted: boolean}>)[0].submitted).toBe(true);
  });

  it('入力の形がおかしいものは断る（日が足りない・週の外・ほかの学校の型・型と時刻の両方・時刻の形）', async () => {
    const bad = [
      daysInput([true, true, true, true, true, true]).slice(0, 5),
      [...daysInput([true, true, true, true, true]).slice(0, 5), {date: '2026-12-20', use: true}],
      daysInput([true, false, false, false, false, false], () => ({typeId: 'x9'})),
      daysInput([true, false, false, false, false, false], () => ({typeId: 't5', time: '15:00'})),
      daysInput([true, false, false, false, false, false], () => ({time: '25:00'})),
      DAYS.map((date) => ({date, use: 'yes'})),
    ];
    for (const days of bad) {
      const r = await form({action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK, children: [{customerId: 'kid-a', days}]});
      expect(r.status).toBe(400);
    }
    expect(sub('kid-a')).toBeUndefined();
  });

  it('期日のあとの入力は受け付けて「遅れ」。対象の週が始まったら断る', async () => {
    const days = daysInput([true, true, false, false, false, false]);
    const r = await form({action: 'submit', idToken: `tok:${P4}`, f: FAC, w: WEEK, children: [{customerId: 'kid-g', days}]}, SUN('21:30'));
    expect(r.status).toBe(200);
    expect(r.body.late).toBe(true);
    expect(sub('kid-g')).toMatchObject({status: 'submitted', late: true});
    const l = await form({action: 'load', idToken: `tok:${P4}`, f: FAC}, SUN('21:30'));
    expect(l.body.late).toBe(true);
    const closed = await form({action: 'submit', idToken: `tok:${P4}`, f: FAC, w: WEEK, children: [{customerId: 'kid-g', days}]}, at(14, '08:00'));
    expect(closed.status).toBe(409);
    expect(String(closed.body.message)).toContain('施設へお電話');
  });
});

describe('職員の手での送り直し', () => {
  beforeEach(() => settings(ON));

  it('ログインと所属が要る', async () => {
    await expect(
      handleWeeklyResend({...req({customerId: 'kid-c'}), auth: undefined} as never, db.asFirestore(), TOKEN, LIFF, SUN('10:00'))
    ).rejects.toMatchObject({code: 'unauthenticated'});
    await expect(resend('kid-c', SUN('10:00'), 'nobody')).rejects.toMatchObject({code: 'permission-denied'});
    await expect(resend('kid-z')).rejects.toMatchObject({code: 'not-found'}); // ほかの事業所の児童
    expect(line.pushMessageCalls).toHaveLength(0);
  });

  it('未提出の児童の保護者（2 人とも）に送る。保護者 1 人 1 日 1 回まで。翌日はまた送れる', async () => {
    const r1 = await resend('kid-c', SAT('10:00'));
    expect(r1).toEqual({sent: 2, skipped: 0, stopped: 0});
    expect(pushesTo(P2)).toHaveLength(1);
    expect(JSON.stringify(pushesTo(P2)[0].message)).toContain('入力ページを開く');
    const r2 = await resend('kid-c', SAT('15:00'));
    expect(r2).toEqual({sent: 0, skipped: 2, stopped: 0});
    expect(line.pushMessageCalls).toHaveLength(2);
    expect(sub('kid-c')?.noticeCount).toBe(2);
    // 翌日はまた送れる
    expect(await resend('kid-c', SUN('09:00'))).toEqual({sent: 2, skipped: 0, stopped: 0});
    expect(sub('kid-c')?.noticeCount).toBe(4);
    line.pushMessageCalls = [];
    // きょうだいの片方で送ると、同じ保護者には同じ日にもう送らない
    expect(await resend('kid-a')).toEqual({sent: 1, skipped: 0, stopped: 0});
    expect(await resend('kid-b')).toEqual({sent: 0, skipped: 1, stopped: 0});
  });

  it('提出済み・未連携・入力ページの準備が無いときは断る', async () => {
    await form({action: 'submit', idToken: `tok:${P4}`, f: FAC, w: WEEK, children: [{customerId: 'kid-g', days: daysInput([true, true, true, true, true, true])}]});
    await expect(resend('kid-g')).rejects.toMatchObject({code: 'failed-precondition'});
    await expect(resend('kid-d')).rejects.toMatchObject({code: 'failed-precondition'});
    await expect(resend('kid-c', SUN('10:00'), 'staff-1', '')).rejects.toMatchObject({code: 'failed-precondition'});
    expect(line.pushMessageCalls).toHaveLength(0);
  });
});

describe('本番の ID トークンの確かめ（LINE の検証の API。通信は偽物に差し替え）', () => {
  const okFetch = (body: Record<string, unknown>, ok = true) =>
    (async () => ({ok, json: async () => body})) as unknown as typeof fetch;

  it('宛先のチャネルが合い、sub が LINE の ID の形なら本人の ID を返す', async () => {
    const calls: Array<{url: string; body: string}> = [];
    const f = (async (url: string, init: {body: string}) => {
      calls.push({url, body: init.body});
      return {ok: true, json: async () => ({aud: '1234567', sub: P1, exp: Date.now() / 1000 + 600})};
    }) as unknown as typeof fetch;
    expect(await lineIdTokenVerifier('1234567', f)('id-token-x')).toBe(P1);
    expect(calls[0].url).toBe('https://api.line.me/oauth2/v2.1/verify');
    expect(calls[0].body).toContain('client_id=1234567');
    expect(calls[0].body).toContain('id_token=id-token-x');
  });

  it('LINE が断った・宛先のチャネルが違う・期限切れ・チャネルの ID が無いときは null', async () => {
    expect(await lineIdTokenVerifier('1234567', okFetch({error_description: 'Invalid IdToken.'}, false))('t')).toBeNull();
    expect(await lineIdTokenVerifier('1234567', okFetch({aud: '7654321', sub: P1}))('t')).toBeNull();
    expect(await lineIdTokenVerifier('1234567', okFetch({aud: '1234567', sub: P1, exp: 1}))('t')).toBeNull();
    expect(await lineIdTokenVerifier('', okFetch({aud: '', sub: P1}))('t')).toBeNull();
    const thrower = (async () => {
      throw new Error('network');
    }) as unknown as typeof fetch;
    expect(await lineIdTokenVerifier('1234567', thrower)('t')).toBeNull();
  });
});

describe('お迎え場所（2026-12-13）', () => {
  // 住所・座標は形だけの架空の値（ページにも通信にも出ないことを確かめる）
  const loc = (address: string, label: string | null, lat: number | null = null) =>
    ({address, lat, lng: lat === null ? null : 143.2, status: 'resolved', formattedAddress: null, types: [], label});
  beforeEach(() => {
    settings(ON);
    // kid-a: 場所 3 つ（ふだんは 2 番目。3 番目は呼び名が空）
    kid('kid-a', {
      school: '架空小学校', grade: '小3', usualPickupIndex: 1, usualNoPickup: false,
      transportLocations: [loc('架空市 一丁目 1', '自宅', 42.9), loc('架空市 二丁目 2', '祖父母宅'), loc('架空市 三丁目 3', null)],
    });
    // kid-b: 場所 1 つ（選ぶ欄を出さない）
    kid('kid-b', {school: ' 架空小学校 ', grade: '小1', transportLocations: [loc('架空市 四丁目 4', '自宅')]});
    // kid-c: ふだんはお迎えなし（場所 1 つ）
    kid('kid-c', {usualNoPickup: true, usualPickupIndex: null, transportLocations: [loc('架空市 五丁目 5', '')]});
  });

  it('読み込み: 場所は番号と呼び名だけ（住所・座標は出さない）。ふだんのお迎え先も渡す', async () => {
    const r = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const kids = r.body.children as Array<Record<string, unknown>>;
    expect(kids[0].places).toEqual([
      {index: 0, label: '自宅'},
      {index: 1, label: '祖父母宅'},
      {index: 2, label: '場所3'},
    ]);
    expect(kids[0].usual).toBe(1);
    expect(kids[1].places).toEqual([{index: 0, label: '自宅'}]);
    expect(kids[1].usual).toBe(0);
    const all = JSON.stringify(r.body);
    for (const x of ['架空市', '丁目', '42.9', '143.2', '"lat"', '"lng"', '"address"']) expect(all).not.toContain(x);
    const c = await form({action: 'load', idToken: `tok:${P2}`, f: FAC});
    const kc = (c.body.children as Array<Record<string, unknown>>)[0];
    expect(kc.places).toEqual([{index: 0, label: '場所1'}]);
    expect(kc.usual).toBe('none');
  });

  it('提出: 使う日ごとに場所の番号かお迎えなしを保存（呼び名の写しも）。場所の無い日は指定なし', async () => {
    const days = daysInput([true, false, true, false, true, false], (i) =>
      i === 0 ? {pickup: 2} : i === 2 ? {pickup: 'none'} : {}
    );
    const r = await form({action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK, children: [{customerId: 'kid-a', days}]});
    expect(r.status).toBe(200);
    const s = sub('kid-a')!.days as Array<Record<string, unknown>>;
    expect(s[0]).toEqual({date: DAYS[0], use: true, typeId: null, typeName: null, time: null, pickup: 2, pickupLabel: '場所3'});
    expect(s[2]).toMatchObject({pickup: 'none', pickupLabel: 'お迎えなし（自分で来ます）'});
    expect(s[4]).toEqual({date: DAYS[4], use: true, typeId: null, typeName: null, time: null}); // 指定なし
    expect(s[1]).toEqual({date: DAYS[1], use: false, typeId: null, typeName: null, time: null});
    expect(JSON.stringify(sub('kid-a'))).not.toContain('架空市');
    // 読み直すと、出した場所が返る
    const l = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const back = (l.body.children as Array<{days: Array<Record<string, unknown>>}>)[0].days;
    expect(back[0].pickup).toBe(2);
    expect(back[2].pickup).toBe('none');
  });

  it('その児童に登録の無い番号・形の違う値は断る（何も書かない）', async () => {
    for (const bad of [3, 5, -1, 1.5, '1', 'nothing', true, {index: 1}]) {
      const r = await form({
        action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK,
        children: [{customerId: 'kid-a', days: daysInput([true, false, false, false, false, false], () => ({pickup: bad}))}],
      });
      expect(r.status).toBe(400);
    }
    // 場所 1 つの児童に 2 番目は無い
    const r2 = await form({
      action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK,
      children: [{customerId: 'kid-b', days: daysInput([true, false, false, false, false, false], () => ({pickup: 1}))}],
    });
    expect(r2.status).toBe(400);
    // 使わない日でも、登録の無い番号は断る（使わない日の場所は保存しない）
    const r3 = await form({
      action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK,
      children: [{customerId: 'kid-a', days: DAYS.map((date) => ({date, use: false, pickup: 9}))}],
    });
    expect(r3.status).toBe(400);
    expect(sub('kid-a')).toBeUndefined();
    const ok = await form({
      action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK,
      children: [{customerId: 'kid-a', days: DAYS.map((date) => ({date, use: false, pickup: 1}))}],
    });
    expect(ok.status).toBe(200);
    expect(JSON.stringify(sub('kid-a')!.days)).not.toContain('pickup');
  });

  it('古い入力ページ（場所を送らない）の申請も今までどおり受け付ける（場所は指定なし）', async () => {
    // 古いページが送る形そのもの（pickup の項目が無い）
    const old = daysInput([true, true, false, false, true, false], (i) => (i === 0 ? {typeId: 't6'} : {time: null, typeId: null}));
    const r = await form({action: 'submit', idToken: `tok:${P1}`, f: FAC, w: WEEK, children: [
      {customerId: 'kid-a', days: old},
      {customerId: 'kid-b', days: old},
    ]});
    expect(r.status).toBe(200);
    for (const k of ['kid-a', 'kid-b']) {
      const d = sub(k)!.days as Array<Record<string, unknown>>;
      expect(d.every((x) => !('pickup' in x) && !('pickupLabel' in x))).toBe(true);
    }
    // 読み込みの答えに足した項目（places・usual）は、古いページは読まない（今までの項目はそのまま）
    const l = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const k0 = (l.body.children as Array<Record<string, unknown>>)[0];
    for (const key of ['customerId', 'name', 'types', 'submitted', 'submittedAt', 'late', 'days', 'lastWeek']) {
      expect(k0).toHaveProperty(key);
    }
  });

  it('「先週と同じ」: 先週の申請の場所を渡す（今は登録の無い番号・申請に場所が無い日は渡さない）', async () => {
    const curWeek = '2026-W50';
    db.seed(fcol('weeklySubmissions'), `${curWeek}_kid-a`, {
      weekKey: curWeek, customerId: 'kid-a', status: 'submitted', revision: 1,
      days: CUR.map((date, i) => ({
        date, use: i < 4, typeId: null, typeName: null, time: null,
        ...(i === 0 ? {pickup: 2} : i === 1 ? {pickup: 'none'} : i === 2 ? {pickup: 7} : {}),
      })),
    });
    const r = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const lw = (r.body.children as Array<{lastWeek: Array<Record<string, unknown>>}>)[0].lastWeek;
    expect(lw[0]).toMatchObject({date: DAYS[0], use: true, pickup: 2});
    expect(lw[1]).toMatchObject({date: DAYS[1], use: true, pickup: 'none'});
    expect(lw[2].pickup).toBeUndefined(); // 今は登録の無い番号
    expect(lw[3].pickup).toBeUndefined(); // 申請に場所が無い
  });
});

describe('入力ページの実物の決まり（liff/public/form_logic.js）とつなぐ（2026-12-13）', () => {
  // ページの決まりをそのまま読み込む（画面の部品は使わない）
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  const Page = require('../../liff/public/form_logic.js') as {
    initialState: (l: unknown) => unknown;
    applyLastWeek: (s: unknown, l: unknown, c?: string) => unknown;
    setDay: (s: unknown, c: string, d: string, p: Record<string, unknown>) => unknown;
    validate: (s: unknown, l: unknown) => string[];
    toPayload: (s: unknown, l: unknown, f: string, t: string) => Record<string, unknown>;
  };
  const loc = (address: string, label: string | null) => ({address, lat: null, lng: null, status: 'unresolved', label});
  beforeEach(() => {
    settings(ON);
    kid('kid-a', {school: '架空小学校', grade: '小3', usualPickupIndex: 1,
      transportLocations: [loc('架空市 一丁目', '自宅'), loc('架空市 二丁目', '祖父母宅'), loc('架空市 三丁目', '')]});
    kid('kid-b', {school: ' 架空小学校 ', grade: '小1', transportLocations: [loc('架空市 四丁目', '自宅')]});
  });

  /** 読み込み → 先週と同じ → （変える）→ 送る を、ページの決まりで行う */
  async function roundTrip(strip: boolean, edit?: (s: unknown) => unknown) {
    const l = await form({action: 'load', idToken: `tok:${P1}`, f: FAC});
    const body = JSON.parse(JSON.stringify(l.body)) as {children: Array<Record<string, unknown>>; week: {weekKey: string}};
    // strip: 古い Function の答え（places・usual が無い）として読ませる
    if (strip) for (const c of body.children) { delete c.places; delete c.usual; }
    let s = Page.applyLastWeek(Page.initialState(body), body);
    if (edit) s = edit(s);
    expect(Page.validate(s, body)).toEqual([]);
    const payload = Page.toPayload(s, body, FAC, `tok:${P1}`);
    return {payload, res: await form(payload)};
  }

  it('新しいページ × 新しい Function: 選んだ場所が申請に入る（場所 1 つの児童は指定なし）', async () => {
    const {res} = await roundTrip(false, (s) => Page.setDay(s, 'kid-a', DAYS[2], {pickup: 'none'}));
    expect(res.status).toBe(200);
    const a = sub('kid-a')!.days as Array<Record<string, unknown>>;
    expect(a.filter((d) => d.use).map((d) => d.pickup)).toEqual([1, 'none', 1]);
    const b = sub('kid-b')!.days as Array<Record<string, unknown>>;
    expect(b.some((d) => 'pickup' in d)).toBe(false);
  });

  it('新しいページ × 古い Function（Function をあとに出す）: 場所を送らず、今までと同じ申請になる', async () => {
    const {payload, res} = await roundTrip(true);
    expect(JSON.stringify(payload)).not.toContain('pickup');
    expect(res.status).toBe(200);
    for (const k of ['kid-a', 'kid-b']) {
      expect((sub(k)!.days as Array<Record<string, unknown>>).some((d) => 'pickup' in d)).toBe(false);
    }
  });
});
