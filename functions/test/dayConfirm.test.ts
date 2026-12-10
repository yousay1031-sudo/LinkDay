/**
 * 段3-C（2026-12-10）: 利用当日の確認
 *  - 使わない設定では何も送らない（既定）
 *  - 送る時刻に 1 度だけ・保護者ごとに 1 通（きょうだいはまとめる）・保護者 2 人は 1 人だけ・未連携は送らない
 *  - お迎えの時刻の有無で文面を変える
 *  - 再送 → 電話待ち
 *  - はい／いいえ → 本当によろしいですか → 中止（予定・出席を 1 つの transaction で）
 *  - 締め切りまでの選び直し・中止の取り消し（空き枠が埋まっていれば電話）
 *  - 返事への応答は reply（通数に数えない）
 * LINE には送らない（FakeLineApi）。ID はすべて形式だけの架空の値。
 */
import {setLineApiForTest} from '../src/line/client';
import {processWebhookEvents} from '../src/lineWebhook';
import {hashLineUserId, makeSlotId} from '../src/slots';
import {runLineTick} from '../src/lineTick';
import {monthKeyJst} from '../src/line/usage';
import {
  DAY_CANCEL_REASON,
  MSG_DC_AFTER_CUTOFF,
  MSG_DC_NOT_YOURS,
  answerDayConfirm,
  buildDayConfirmData,
  cutoffOf,
  dayConfirmProvider,
  handleDayConfirmPostback,
  isDayConfirmData,
  parseDayConfirmData,
} from '../src/dayConfirm';
import {
  DEFAULT_LINE_AUTOMATION,
  sanitizeLineAutomation,
} from '../src/line/automationSettings';
import {todayKeyJst} from '../src/slotSchedule';
import {FakeFirestore} from './fakeFirestore';
import {FakeLineApi} from './fakeLineApi';

const SECRET = 'dummy-channel-secret-for-test';
const TOKEN = 'dummy-access-token-for-test';
const FAC = 'fac-x';
const DATE = '2026-12-10'; // 木曜
const WEEK = '2026-W50';
// 形式だけの架空の LINE の ID（実在しない）
const P1 = 'U' + '1'.repeat(32); // きょうだい kid-a・kid-b
const P2 = 'U' + '2'.repeat(32); // kid-c の最初の保護者
const P3 = 'U' + '3'.repeat(32); // kid-c の 2 人目の保護者
const P4 = 'U' + '4'.repeat(32); // ほかの家庭（kid-g）
const h = (u: string) => hashLineUserId(u, SECRET);
/** 日本時間の 2026-12-10 の時刻 */
const at = (hm: string) => {
  const [hh, mm] = hm.split(':').map((s) => parseInt(s, 10));
  return new Date(Date.UTC(2026, 11, 10, hh - 9, mm));
};

let db: FakeFirestore;
let line: FakeLineApi;

const fcol = (c: string) => `facilities/${FAC}/${c}`;

function kid(id: string, extra: Record<string, unknown> = {}) {
  db.seed(fcol('customers'), id, {name: `架空 ${id}`, isActive: true, regularDays: [4], ...extra});
}

function entry(id: string, extra: Record<string, unknown> = {}) {
  db.seed(fcol('scheduleEntries'), `${DATE}_${id}`, {
    date: DATE,
    weekKey: WEEK,
    customerId: id,
    customerName: `架空 ${id}`,
    status: 'planned',
    ...extra,
  });
}

/** 保護者のつながりを直接作る（連携した時刻を決めるため） */
function contact(user: string, kids: string[], linkedAt: Date, blocked = false) {
  const cid = h(user);
  db.seed(fcol('lineContacts'), cid, {
    contactId: cid,
    lineUserId: user,
    childIds: kids,
    linkedAt,
    blocked,
  });
  for (const k of kids) {
    const cur = db.get(fcol('lineLinkStatus'), k);
    const list = ((cur?.contacts as unknown[]) ?? []).concat([{contactId: cid, linkedAt, blocked}]);
    db.seed(fcol('lineLinkStatus'), k, {customerId: k, linked: true, contactCount: list.length, contacts: list});
  }
}

function settings(la: Record<string, unknown>) {
  db.seed(fcol('settings'), 'app', {lineAutomation: la});
}

const ON = {enabled: true, dayConfirmEnabled: true};

function seedDay() {
  db.seed(fcol('scheduleWeeks'), WEEK, {weekKey: WEEK});
  for (const k of ['kid-a', 'kid-b', 'kid-c', 'kid-d', 'kid-e', 'kid-f', 'kid-g']) kid(k);
  entry('kid-a', {pickupTime: '14:40'});
  entry('kid-b', {noPickup: true});
  entry('kid-c', {pickupTime: '15:10'});
  entry('kid-d'); // 未連携
  entry('kid-e', {status: 'cancelled'}); // お休み → 送らない
  entry('kid-f', {status: 'additional'}); // 出席で欠席済み → 送らない
  db.seed(fcol('attendance'), `${DATE}_kid-f`, {date: DATE, customerId: 'kid-f', status: 'absent'});
  contact(P1, ['kid-a', 'kid-b'], new Date('2026-12-01T00:00:00Z'));
  contact(P2, ['kid-c'], new Date('2026-12-02T00:00:00Z'));
  contact(P3, ['kid-c'], new Date('2026-12-03T00:00:00Z'));
  contact(P4, ['kid-g'], new Date('2026-12-04T00:00:00Z'));
}

const conf = (k: string) => db.get(fcol('pickupConfirmations'), `${DATE}_${k}`);
const tick = (hm: string) => runLineTick(db.asFirestore(), at(hm), [dayConfirmProvider(TOKEN)]);
const pushesTo = (u: string) => line.pushMessageCalls.filter((c) => c.lineUserId === u);
const usage = () => db.get(fcol('lineUsage'), monthKeyJst(at('11:00')))?.count ?? 0;

let evN = 0;
async function press(user: string, customerId: string, r: 'y' | 'n' | 'cx' | 'keep', hm: string) {
  return handleDayConfirmPostback(
    db.asFirestore(),
    TOKEN,
    {
      replyToken: `rt-${++evN}`,
      webhookEventId: `ev-${evN}`,
      source: {userId: user},
      postback: {data: buildDayConfirmData({facilityId: FAC, dateKey: DATE, customerId, reply: r})},
    },
    SECRET,
    at(hm)
  );
}

beforeEach(() => {
  db = new FakeFirestore();
  line = new FakeLineApi();
  setLineApiForTest(line);
  seedDay();
});

afterAll(() => setLineApiForTest(null));

describe('使わない設定では何も届かない', () => {
  it('既定の設定（自動送信も当日の確認も使わない）では 1 日中何も送らず、記録も作らない', async () => {
    for (const hm of ['10:50', '11:00', '11:10', '12:00', '13:00', '15:00']) await tick(hm);
    expect(line.pushCalls).toHaveLength(0);
    expect(line.replyCalls).toHaveLength(0);
    expect(db.docs(fcol('pickupConfirmations'))).toEqual({});
    expect(db.docs(fcol('lineSendMarks'))).toEqual({});
  });

  it('自動送信を使っても、当日の確認を使わなければ送らない', async () => {
    settings({enabled: true});
    await tick('11:00');
    await tick('12:10');
    expect(line.pushCalls).toHaveLength(0);
    expect(db.docs(fcol('pickupConfirmations'))).toEqual({});
  });

  it('当日の確認を使っても、自動送信全体を止めていれば送らない', async () => {
    settings({enabled: false, dayConfirmEnabled: true});
    await tick('11:00');
    expect(line.pushCalls).toHaveLength(0);
  });

  it('設定の既定値: 使わない・11:00・60 分後に 1 回・お迎えの 60 分前・時刻の無い児童は 13:00', () => {
    const s = sanitizeLineAutomation(undefined);
    expect(s.enabled).toBe(false);
    expect(s.dayConfirmEnabled).toBe(false);
    expect(s.dayConfirmTime).toBe('11:00');
    expect(s.dayConfirmResendIntervalMinutes).toBe(60);
    expect(s.dayConfirmResendCount).toBe(1);
    expect(s.dayConfirmChangeCutoffMinutes).toBe(60);
    expect(s.dayConfirmNoTimeCutoff).toBe('13:00');
    expect(s.templates.dayConfirmNoTime).toBe(DEFAULT_LINE_AUTOMATION.templates.dayConfirmNoTime);
    const bad = sanitizeLineAutomation({dayConfirmEnabled: 'yes', dayConfirmNoTimeCutoff: '25:99', templates: {dayConfirmNoTime: '  '}});
    expect(bad.dayConfirmEnabled).toBe(false);
    expect(bad.dayConfirmNoTimeCutoff).toBe('13:00');
    expect(bad.templates.dayConfirmNoTime).toBe(DEFAULT_LINE_AUTOMATION.templates.dayConfirmNoTime);
  });
});

describe('送る', () => {
  beforeEach(() => settings(ON));

  it('送る時刻の前は送らない。時刻を過ぎた最初の回に 1 度だけ送る', async () => {
    await tick('10:50');
    expect(line.pushCalls).toHaveLength(0);
    await tick('11:00');
    const n = line.pushCalls.length;
    expect(n).toBeGreaterThan(0);
    await tick('11:10');
    await tick('11:20');
    expect(line.pushCalls).toHaveLength(n);
  });

  it('きょうだいは 1 通・児童ごとにはい／いいえ。保護者 2 人は最初に連携した 1 人だけ。未連携には送らない', async () => {
    await tick('11:00');
    expect(pushesTo(P1)).toHaveLength(1);
    const m = JSON.stringify(pushesTo(P1)[0].message);
    expect(m.match(/"label":"はい"/g)).toHaveLength(2);
    expect(m.match(/"label":"いいえ"/g)).toHaveLength(2);
    expect(pushesTo(P2)).toHaveLength(1);
    expect(pushesTo(P3)).toHaveLength(0);
    expect(line.pushCalls).toHaveLength(2);
    expect(conf('kid-a')?.status).toBe('sent');
    expect(conf('kid-c')?.contactId).toBe(h(P2));
    expect(conf('kid-d')?.status).toBe('not_linked');
    expect(conf('kid-e')).toBeUndefined();
    expect(conf('kid-f')).toBeUndefined();
    expect(conf('kid-g')).toBeUndefined(); // 予定の無い児童
    expect(usage()).toBe(2);
  });

  it('お迎えの時刻があれば時刻入り、お迎えなしは時刻を書かない文', async () => {
    await tick('11:00');
    const m = JSON.stringify(pushesTo(P1)[0].message);
    expect(m).toContain('14:40にお迎えに上がる予定');
    expect(m).toContain('本日ご利用予定です。ご利用でよろしいでしょうか。');
    expect(conf('kid-a')?.pickupTime).toBe('14:40');
    expect(conf('kid-b')?.pickupTime).toBeNull();
    expect(conf('kid-b')?.noPickup).toBe(true);
  });

  it('お迎えの時刻は前の週の同じ曜日から引き継ぐ（アプリと同じ）', async () => {
    entry('kid-d');
    db.seed(fcol('scheduleEntries'), `2026-12-03_kid-d`, {date: '2026-12-03', customerId: 'kid-d', status: 'planned', pickupTime: '15:30'});
    contact(P4, ['kid-g', 'kid-d'], new Date('2026-12-04T00:00:00Z'));
    await tick('11:00');
    expect(conf('kid-d')?.pickupTime).toBe('15:30');
    expect(JSON.stringify(pushesTo(P4)[0].message)).toContain('15:30');
  });

  it('職員が選んだ保護者に送る（児童ごとに選び直せる）', async () => {
    db.seed(fcol('lineConfirmTargets'), 'kid-c', {customerId: 'kid-c', contactId: h(P3)});
    await tick('11:00');
    expect(pushesTo(P3)).toHaveLength(1);
    expect(pushesTo(P2)).toHaveLength(0);
  });

  it('ブロック中の保護者は飛ばし、もう 1 人に送る', async () => {
    db.seed(fcol('lineContacts'), h(P2), {...db.get(fcol('lineContacts'), h(P2)), blocked: true});
    await tick('11:00');
    expect(pushesTo(P2)).toHaveLength(0);
    expect(pushesTo(P3)).toHaveLength(1);
  });

  it('職員が先に電話で確認した児童には送らない', async () => {
    db.seed(fcol('pickupConfirmations'), `${DATE}_kid-c`, {date: DATE, customerId: 'kid-c', status: 'phone_ok'});
    await tick('11:00');
    expect(pushesTo(P2)).toHaveLength(0);
    expect(conf('kid-c')?.status).toBe('phone_ok');
  });

  it('週間利用計画の無い週は、利用曜日から対象を決める', async () => {
    db.clear();
    settings(ON);
    kid('kid-x', {regularDays: [4]});
    kid('kid-y', {regularDays: [1]});
    contact(P1, ['kid-x', 'kid-y'], new Date('2026-12-01T00:00:00Z'));
    await tick('11:00');
    expect(conf('kid-x')?.status).toBe('sent');
    expect(conf('kid-y')).toBeUndefined();
  });

  it('月の上限で送れなければ「電話待ち」（理由: 上限）', async () => {
    settings({...ON, monthlyLimit: 1});
    await tick('11:00');
    expect(line.pushCalls).toHaveLength(1);
    const stopped = ['kid-a', 'kid-c'].map((k) => conf(k)).find((c) => c?.status === 'phone_wait');
    expect(stopped?.phoneWaitReason).toBe('quota');
  });

  it('記録・履歴に生の LINE の ID を書かない', async () => {
    await tick('11:00');
    await press(P1, 'kid-a', 'n', '11:30');
    await press(P1, 'kid-a', 'cx', '11:31');
    for (const c of ['pickupConfirmations', 'lineMessageLog', 'scheduleEntries', 'attendance']) {
      const t = JSON.stringify(db.docs(fcol(c)));
      for (const u of [P1, P2, P3, P4]) expect(t).not.toContain(u);
    }
  });
});

describe('再送・電話待ち', () => {
  beforeEach(() => settings(ON));

  it('60 分たっても返事が無ければ 1 回再送し、さらに 60 分で電話待ち', async () => {
    await tick('11:00');
    await tick('11:50');
    expect(line.pushCalls).toHaveLength(2);
    await tick('12:00');
    expect(line.pushCalls).toHaveLength(4);
    expect(JSON.stringify(pushesTo(P1)[1].message)).toContain('【再送】');
    expect(conf('kid-a')?.status).toBe('resent');
    expect(conf('kid-a')?.sendCount).toBe(2);
    await tick('12:10');
    expect(line.pushCalls).toHaveLength(4); // 同じ回を 2 度送らない
    await tick('13:00');
    expect(conf('kid-a')?.status).toBe('phone_wait');
    expect(conf('kid-a')?.phoneWaitReason).toBe('no_answer');
    expect(line.pushCalls).toHaveLength(4);
  });

  it('返事のあった児童には再送しない', async () => {
    await tick('11:00');
    await press(P1, 'kid-a', 'y', '11:20');
    await press(P1, 'kid-b', 'y', '11:21');
    await tick('12:00');
    expect(pushesTo(P1)).toHaveLength(1);
    expect(pushesTo(P2)).toHaveLength(2);
  });

  it('再送 0 回の設定なら、60 分で電話待ち', async () => {
    settings({...ON, dayConfirmResendCount: 0});
    await tick('11:00');
    await tick('12:00');
    expect(line.pushCalls).toHaveLength(2);
    expect(conf('kid-c')?.status).toBe('phone_wait');
  });

  it('「いいえ」のまま確かめない確認も、間隔が過ぎたら電話待ち', async () => {
    await tick('11:00');
    await press(P2, 'kid-c', 'n', '11:30');
    await tick('12:20');
    expect(conf('kid-c')?.status).toBe('confirming_no');
    await tick('12:30');
    expect(conf('kid-c')?.status).toBe('phone_wait');
  });
});

describe('返事', () => {
  beforeEach(async () => {
    settings(ON);
    db.seed(fcol('attendance'), `${DATE}_kid-c`, {date: DATE, customerId: 'kid-c', status: 'scheduled', absenceReason: null});
    await tick('11:00');
    line.reset();
  });

  it('はい → 確認済み。返事は reply（通数は増えない）', async () => {
    const before = usage();
    const r = await press(P2, 'kid-c', 'y', '11:15');
    expect(r.outcome).toBe('yes');
    expect(conf('kid-c')?.status).toBe('yes');
    expect(conf('kid-c')?.answerSource).toBe('line');
    expect(line.replyCalls).toHaveLength(1);
    expect(line.pushCalls).toHaveLength(0);
    expect(usage()).toBe(before);
  });

  it('いいえ → 本当によろしいですか（中止する／利用する）→ 中止で予定はお休み・出席は欠席（理由付き）', async () => {
    const r1 = await press(P2, 'kid-c', 'n', '11:15');
    expect(r1.outcome).toBe('confirm_no');
    const flex = JSON.stringify(line.replyMessageCalls[0].message);
    expect(flex).toContain('本当によろしいですか。本日のご利用は中止となります。');
    expect(flex).toContain('当日の中止や不在は');
    expect(flex).toContain('"label":"中止する"');
    expect(flex).toContain('"label":"利用する"');
    // まだ予定は変えない
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.status).toBe('planned');

    const r2 = await press(P2, 'kid-c', 'cx', '11:16');
    expect(r2.outcome).toBe('cancelled');
    expect(conf('kid-c')?.status).toBe('cancelled');
    const e = db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)!;
    expect(e.status).toBe('cancelled');
    expect((e.lineDayCancel as Record<string, unknown>).source).toBe('line');
    const a = db.get(fcol('attendance'), `${DATE}_kid-c`)!;
    expect(a.status).toBe('absent');
    expect(a.absenceReason).toBe(DAY_CANCEL_REASON);
    expect(r2.reply).toContain('中止しました');
    expect(r2.reply).toContain('当日の中止や不在は');
    expect(line.pushCalls).toHaveLength(0);
  });

  it('「利用する」→ はいと同じ（予定は変えない）', async () => {
    await press(P2, 'kid-c', 'n', '11:15');
    const r = await press(P2, 'kid-c', 'keep', '11:16');
    expect(r.outcome).toBe('kept');
    expect(conf('kid-c')?.status).toBe('yes');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.status).toBe('planned');
  });

  it('締め切りまでは中止を取り消せる（予定・出席を元に戻す）', async () => {
    await press(P2, 'kid-c', 'n', '11:15');
    await press(P2, 'kid-c', 'cx', '11:16');
    const r = await press(P2, 'kid-c', 'y', '13:00');
    expect(r.outcome).toBe('restored');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.status).toBe('planned');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.lineDayCancel).toBeUndefined();
    expect(db.get(fcol('attendance'), `${DATE}_kid-c`)?.status).toBe('scheduled');
    expect(conf('kid-c')?.status).toBe('yes');
  });

  it('空き枠がほかの人で埋まっていれば、取り消さずに「施設へお電話ください」', async () => {
    await press(P2, 'kid-c', 'n', '11:15');
    await press(P2, 'kid-c', 'cx', '11:16');
    db.seed('slots', makeSlotId(DATE, 'kid-c'), {status: 'filled', facilityId: FAC});
    const r = await press(P2, 'kid-c', 'y', '12:00');
    expect(r.outcome).toBe('slot_taken');
    expect(r.reply).toContain('施設へお電話ください');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.status).toBe('cancelled');
  });

  it('締め切り（お迎えの 60 分前）を過ぎたら、中止も取り消しも LINE ではできない', async () => {
    // kid-c のお迎えは 15:10 → 締め切り 14:10
    const r1 = await press(P2, 'kid-c', 'n', '14:11');
    expect(r1.outcome).toBe('after_cutoff');
    expect(r1.reply).toBe(MSG_DC_AFTER_CUTOFF);
    expect(conf('kid-c')?.status).toBe('sent');
    // はいは締め切りのあとでも受け付ける
    expect((await press(P2, 'kid-c', 'y', '14:30')).outcome).toBe('yes');
  });

  it('時刻の無い児童の締め切りは設定の時刻（既定 13:00）', () => {
    const s = sanitizeLineAutomation(ON);
    expect(cutoffOf(DATE, {pickupTime: null, noPickup: true}, s).toISOString()).toBe(at('13:00').toISOString());
    expect(cutoffOf(DATE, {pickupTime: '15:10', noPickup: false}, s).toISOString()).toBe(at('14:10').toISOString());
  });

  it('職員が電話で中止にした児童は、LINE からは変えられない', async () => {
    const cur = conf('kid-c')!;
    db.seed(fcol('pickupConfirmations'), `${DATE}_kid-c`, {
      ...cur,
      status: 'cancelled',
      staffAction: {kind: 'phone_cancel', staffName: '架空 職員'},
    });
    const r = await press(P2, 'kid-c', 'y', '11:30');
    expect(r.outcome).toBe('staff_handled');
    expect(conf('kid-c')?.status).toBe('cancelled');
  });

  it('つながっていない保護者のボタン（書き換え）は受け付けない', async () => {
    const r = await press(P4, 'kid-c', 'cx', '11:30');
    expect(r.outcome).toBe('not_yours');
    expect(r.reply).toBe(MSG_DC_NOT_YOURS);
    expect(conf('kid-c')?.status).toBe('sent');
  });

  it('2 人目の保護者が答えても受け付ける（つながっている保護者）', async () => {
    const r = await press(P3, 'kid-c', 'y', '11:30');
    expect(r.outcome).toBe('yes');
  });

  it('入室の記録があれば LINE では中止できない', async () => {
    db.seed(fcol('attendance'), `${DATE}_kid-c`, {date: DATE, customerId: 'kid-c', status: 'present', checkInTime: at('11:20')});
    await press(P2, 'kid-c', 'n', '11:25');
    const r = await press(P2, 'kid-c', 'cx', '11:26');
    expect(r.outcome).toBe('checked_in');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-c`)?.status).toBe('planned');
  });

  it('同じ知らせが 2 度届いても 1 度だけ処理する', async () => {
    const ev = {
      replyToken: 'rt-dup',
      webhookEventId: 'ev-dup',
      source: {userId: P2},
      postback: {data: buildDayConfirmData({facilityId: FAC, dateKey: DATE, customerId: 'kid-c', reply: 'y'})},
    };
    await handleDayConfirmPostback(db.asFirestore(), TOKEN, ev, SECRET, at('11:30'));
    const r = await handleDayConfirmPostback(db.asFirestore(), TOKEN, ev, SECRET, at('11:30'));
    expect(r.outcome).toBe('duplicate_webhook');
    expect(line.replyCalls).toHaveLength(1);
  });
});

describe('週間利用計画の無い週の中止', () => {
  it('週を利用曜日から作り、その児童だけお休みにする（ほかの児童の予定は消えない）', async () => {
    db.clear();
    settings(ON);
    kid('kid-x', {regularDays: [4]});
    kid('kid-z', {regularDays: [2, 4]});
    contact(P1, ['kid-x'], new Date('2026-12-01T00:00:00Z'));
    await tick('11:00');
    await press(P1, 'kid-x', 'n', '11:10');
    const r = await answerDayConfirm(db.asFirestore(), {
      facilityId: FAC, dateKey: DATE, customerId: 'kid-x', reply: 'cx', now: at('11:11'),
    });
    expect(r.outcome).toBe('cancelled');
    expect(db.get(fcol('scheduleWeeks'), WEEK)).toBeDefined();
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-x`)?.status).toBe('cancelled');
    expect(db.get(fcol('scheduleEntries'), `${DATE}_kid-z`)?.status).toBe('planned');
    expect(db.get(fcol('scheduleEntries'), `2026-12-08_kid-z`)?.status).toBe('planned');
  });
});

describe('ボタンのデータ', () => {
  it('当日の確認のボタンと空き枠のボタンを見分ける。おかしい値は受け付けない', () => {
    const d = buildDayConfirmData({facilityId: FAC, dateKey: DATE, customerId: 'kid-a', reply: 'y'});
    expect(isDayConfirmData(d)).toBe(true);
    expect(parseDayConfirmData(d)).toEqual({facilityId: FAC, dateKey: DATE, customerId: 'kid-a', reply: 'y'});
    expect(isDayConfirmData(JSON.stringify({v: 1, a: 'claim', s: 'x', c: 'y'}))).toBe(false);
    expect(parseDayConfirmData(d.replace('"r":"y"', '"r":"delete"'))).toBeNull();
    expect(parseDayConfirmData(d.replace(FAC, '../x'))).toBeNull();
    expect(parseDayConfirmData('{')).toBeNull();
  });

  it('webhook の postback は当日の確認の処理へ振り分ける（空き枠の処理へは行かない）', async () => {
    settings(ON);
    const today = todayKeyJst(new Date());
    const res = await processWebhookEvents(db.asFirestore(), TOKEN, [{
      type: 'postback',
      replyToken: 'rt-w',
      webhookEventId: 'ev-w',
      source: {userId: P4, type: 'user'},
      postback: {data: buildDayConfirmData({facilityId: FAC, dateKey: today, customerId: 'kid-g', reply: 'y'})},
    }], SECRET);
    expect(res[0].type).toBe('postback');
    // 記録が無い → 「見つかりません」（空き枠の「LINE連携が確認できませんでした」ではない）
    expect(res[0].reply).toContain('この確認は見つかりませんでした');
  });
});
