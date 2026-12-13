/**
 * 段3-B（2026-12-10）: 承認の結果の知らせ・出し直しで承認を残す・承認で入れた予定を当日の確認が使う
 *  - 見送りか直しがあり、すべての日を決めたときだけ、保護者ごとに 1 通（きょうだいは 1 通・保護者 2 人は両方）
 *  - すべて申請どおり・まだ決めていない日がある・古い申請の承認・送り済みには送らない
 *  - 月の上限で止まったら送らず、止まったことを残す（承認はそのまま）
 *  - 使わない設定では送らない。所属の無い人は断る
 *  - 保護者が出し直しても approval は残る（承認待ちに戻る。revision が新しくなる）
 * LINE には送らない（FakeLineApi）。ID はすべて形式だけの架空の値。
 */
import type {CallableRequest} from 'firebase-functions/v2/https';

import {setLineApiForTest} from '../src/line/client';
import {hashLineUserId} from '../src/slots';
import {runLineTick} from '../src/lineTick';
import {monthKeyJst} from '../src/line/usage';
import {dayConfirmProvider} from '../src/dayConfirm';
import {handleWeeklyApprovalNotice, resultLines} from '../src/weeklyApproval';
import {handleWeeklyForm} from '../src/weeklyRequest';
import {FakeFirestore} from './fakeFirestore';
import {FakeLineApi} from './fakeLineApi';

const SECRET = 'dummy-channel-secret-for-test';
const TOKEN = 'dummy-access-token-for-test';
const FAC = 'fac-x';
const WEEK = '2026-W51';
const DAYS = ['2026-12-14', '2026-12-15', '2026-12-16', '2026-12-17', '2026-12-18', '2026-12-19'];
const P1 = 'U' + '1'.repeat(32); // きょうだい kid-a・kid-b
const P2 = 'U' + '2'.repeat(32); // kid-c の保護者 1
const P3 = 'U' + '3'.repeat(32); // kid-c の保護者 2
const h = (u: string) => hashLineUserId(u, SECRET);
const at = (day: number, hm: string) => {
  const [hh, mm] = hm.split(':').map((s) => parseInt(s, 10));
  return new Date(Date.UTC(2026, 11, day, hh - 9, mm));
};
const NOW = at(13, '10:00');

let db: FakeFirestore;
let line: FakeLineApi;
const fcol = (c: string) => `facilities/${FAC}/${c}`;

function contact(user: string, kids: string[], linkedAt: Date) {
  const cid = h(user);
  db.seed(fcol('lineContacts'), cid, {contactId: cid, lineUserId: user, childIds: kids, linkedAt, blocked: false});
  for (const k of kids) {
    const cur = db.get(fcol('lineLinkStatus'), k);
    const list = ((cur?.contacts as unknown[]) ?? []).concat([{contactId: cid, linkedAt, blocked: false}]);
    db.seed(fcol('lineLinkStatus'), k, {customerId: k, linked: true, contactCount: list.length, contacts: list});
  }
}

const reqDays = () =>
  DAYS.map((date, i) => ({date, use: i < 3, typeId: i === 0 ? 't5' : null, typeName: i === 0 ? '5時間' : null, time: i === 1 ? '15:30' : null}));

/** 承認（アプリが書く形）。decisions: 日 → 'approved' | 'modified' | 'skipped' */
function approval(decisions: Record<string, string>, extra: Record<string, unknown> = {}, revision = 1) {
  const days: Record<string, unknown> = {};
  const rq = reqDays();
  for (const [date, decision] of Object.entries(decisions)) {
    const r = rq.find((x) => x.date === date)!;
    days[date] =
      decision === 'modified'
        ? {decision, use: true, typeId: null, typeName: null, time: '16:00', pickupTime: '16:00'}
        : {decision, use: r.use, typeId: r.typeId, typeName: r.typeName, time: r.time, pickupTime: r.time};
  }
  const complete = Object.keys(decisions).length === DAYS.length;
  const notify = Object.values(decisions).some((d) => d !== 'approved');
  return {
    revision,
    days,
    previous: null,
    state: complete ? 'approved' : 'pending',
    complete,
    notify: complete && notify,
    decidedAt: new Date('2026-12-13T00:00:00Z'),
    staffId: 's-a',
    staffName: '職員 冬子',
    ...extra,
  };
}

function submission(k: string, appr: Record<string, unknown> | null, revision = 1) {
  db.seed(fcol('weeklySubmissions'), `${WEEK}_${k}`, {
    weekKey: WEEK,
    customerId: k,
    customerName: `架空 ${k}`,
    status: 'submitted',
    days: reqDays(),
    revision,
    approval: appr,
  });
}

const allApproved = Object.fromEntries(DAYS.map((d) => [d, 'approved']));
const withSkip = {...allApproved, [DAYS[0]]: 'skipped', [DAYS[1]]: 'modified'};

const req = (data: unknown, uid = 'staff-1') =>
  ({data, auth: {uid, token: {}}, rawRequest: {}, acceptsStreaming: false}) as unknown as CallableRequest<unknown>;
const notice = (ids: string[], uid = 'staff-1') =>
  handleWeeklyApprovalNotice(req({weekKey: WEEK, customerIds: ids}, uid), db.asFirestore(), TOKEN, NOW);
const textsTo = (u: string) => line.pushCalls.filter((c) => c.lineUserId === u).map((c) => c.text ?? '');

beforeEach(() => {
  db = new FakeFirestore();
  line = new FakeLineApi();
  setLineApiForTest(line);
  for (const k of ['kid-a', 'kid-b', 'kid-c']) {
    db.seed(fcol('customers'), k, {name: `架空 ${k}`, isActive: true, regularDays: [1, 3, 5]});
  }
  contact(P1, ['kid-a', 'kid-b'], new Date('2026-12-01T00:00:00Z'));
  contact(P2, ['kid-c'], new Date('2026-12-02T00:00:00Z'));
  contact(P3, ['kid-c'], new Date('2026-12-03T00:00:00Z'));
  db.seed('memberships', 'staff-1', {facilityId: FAC});
  db.seed(fcol('settings'), 'app', {lineAutomation: {enabled: true, weeklyEnabled: true}});
});

describe('承認の結果の知らせ', () => {
  it('見送り・直しの文（申請と決めた内容）', () => {
    const lines = resultLines({days: reqDays(), approval: approval(withSkip)});
    expect(lines).toEqual([
      '12/14（月）: 見送りました（申請: 使う・5時間）',
      '12/15（火）: 「使う・お迎え 16:00」に直しました（申請: 使う・お迎え 15:30）',
    ]);
  });

  it('きょうだいは 1 通にまとめる。保護者 2 人は両方に送る。月の通数に数える', async () => {
    submission('kid-a', approval(withSkip));
    submission('kid-b', approval({...allApproved, [DAYS[2]]: 'skipped'}));
    submission('kid-c', approval(withSkip));
    const r = await notice(['kid-a', 'kid-b', 'kid-c']);
    expect(r).toEqual({sent: 3, stopped: 0, notNeeded: 0, disabled: false, noContact: 0});
    expect(textsTo(P1)).toHaveLength(1);
    expect(textsTo(P1)[0]).toContain('■ 架空 kid-aさん');
    expect(textsTo(P1)[0]).toContain('■ 架空 kid-bさん');
    expect(textsTo(P1)[0]).toContain('12/16（水）: 見送りました');
    expect(textsTo(P1)[0].startsWith('来週の利用予定を施設で確かめました。')).toBe(true);
    expect(textsTo(P2)).toHaveLength(1);
    expect(textsTo(P3)).toHaveLength(1);
    expect(db.get(fcol('lineUsage'), monthKeyJst(NOW))?.count).toBe(3);
    expect(db.get(fcol('weeklySubmissions'), `${WEEK}_kid-a`)?.resultNotice).toMatchObject({sent: 1, stopped: false});
  });

  it('すべて申請どおり・まだ決めていない日がある・古い申請の承認には送らない。同じ承認に 2 度送らない', async () => {
    submission('kid-a', approval(allApproved));
    submission('kid-b', approval({[DAYS[0]]: 'skipped'}));
    submission('kid-c', approval(withSkip, {}, 1), 2); // 出し直し（承認は前の申請のもの）
    expect(await notice(['kid-a', 'kid-b', 'kid-c'])).toMatchObject({sent: 0, notNeeded: 3});
    expect(line.pushCalls).toHaveLength(0);
    submission('kid-a', approval(withSkip));
    expect((await notice(['kid-a'])).sent).toBe(1);
    expect((await notice(['kid-a'])).sent).toBe(0);
    expect(line.pushCalls).toHaveLength(1);
  });

  it('月の上限で止まったら送らず、止まったことを残す（承認はそのまま）。上限を上げれば送り直せる', async () => {
    db.seed(fcol('settings'), 'app', {lineAutomation: {enabled: true, weeklyEnabled: true, monthlyLimit: 0}});
    submission('kid-a', approval(withSkip));
    const r = await notice(['kid-a']);
    expect(r.sent).toBe(0);
    expect(r.stopped).toBe(1);
    expect(line.pushCalls).toHaveLength(0);
    const s = db.get(fcol('weeklySubmissions'), `${WEEK}_kid-a`)!;
    expect(s.resultNotice).toMatchObject({stopped: true, sent: 0});
    expect((s.approval as Record<string, unknown>).complete).toBe(true);
    db.seed(fcol('settings'), 'app', {lineAutomation: {enabled: true, weeklyEnabled: true}});
    expect((await notice(['kid-a'])).sent).toBe(1);
  });

  it('使わない設定（既定・自動送信だけ・週の依頼だけ）では送らない', async () => {
    submission('kid-a', approval(withSkip));
    for (const la of [{}, {enabled: true}, {weeklyEnabled: true}]) {
      db.seed(fcol('settings'), 'app', {lineAutomation: la});
      expect((await notice(['kid-a'])).disabled).toBe(true);
    }
    expect(line.pushCalls).toHaveLength(0);
  });

  it('所属の無い人・ログインしていない人・ほかの事業所の児童は送れない', async () => {
    submission('kid-a', approval(withSkip));
    await expect(notice(['kid-a'], 'nobody')).rejects.toMatchObject({code: 'permission-denied'});
    await expect(
      handleWeeklyApprovalNotice(
        {data: {weekKey: WEEK, customerIds: ['kid-a']}} as unknown as CallableRequest<unknown>,
        db.asFirestore(),
        TOKEN,
        NOW
      )
    ).rejects.toMatchObject({code: 'unauthenticated'});
    db.seed('memberships', 'staff-2', {facilityId: 'fac-y'});
    db.seed('facilities/fac-y/settings', 'app', {lineAutomation: {enabled: true, weeklyEnabled: true}});
    expect((await notice(['kid-a'], 'staff-2')).notNeeded).toBe(1);
    await expect(notice([])).rejects.toMatchObject({code: 'invalid-argument'});
    expect(line.pushCalls).toHaveLength(0);
  });
});

describe('出し直し', () => {
  it('保護者が出し直しても、職員の承認と知らせの記録は残る（revision が新しくなり承認待ちに戻る）', async () => {
    submission('kid-c', approval(withSkip));
    db.seed(fcol('weeklySubmissions'), `${WEEK}_kid-c`, {
      ...db.get(fcol('weeklySubmissions'), `${WEEK}_kid-c`),
      resultNotice: {key: 'k', sent: 1, stopped: false},
    });
    const r = await handleWeeklyForm(
      db.asFirestore(),
      {
        action: 'submit',
        idToken: `tok:${P2}`,
        f: FAC,
        w: WEEK,
        children: [{customerId: 'kid-c', days: DAYS.map((date, i) => ({date, use: i === 4}))}],
      },
      {
        verify: async (t) => (t.startsWith('tok:') ? t.slice(4) : null),
        channelSecret: SECRET,
        liffId: '1234567890-AbcdEfgh',
        loginConfigured: true,
        now: NOW,
      }
    );
    expect(r.status).toBe(200);
    const s = db.get(fcol('weeklySubmissions'), `${WEEK}_kid-c`)!;
    expect(s.revision).toBe(2);
    expect((s.approval as Record<string, unknown>).revision).toBe(1);
    expect(s.resultNotice).toMatchObject({key: 'k'});
    expect((s.days as Array<{use: boolean}>).map((d) => d.use)).toEqual([false, false, false, false, true, false]);
  });
});

describe('承認で入れた予定を、当日の確認が使う', () => {
  it('保護者の申請で入れた予定（追加・お迎えの時刻）に、その時刻で当日の確認を送る', async () => {
    db.seed(fcol('settings'), 'app', {lineAutomation: {enabled: true, dayConfirmEnabled: true}});
    db.seed(fcol('scheduleWeeks'), WEEK, {weekKey: WEEK});
    // 火曜は契約していない曜日 → 承認で「追加」の予定を作った（アプリの書き込みと同じ形）
    db.seed(fcol('scheduleEntries'), `2026-12-15_kid-c`, {
      date: '2026-12-15',
      weekKey: WEEK,
      customerId: 'kid-c',
      customerName: '架空 kid-c',
      status: 'additional',
      pickupTime: '15:45',
      pickupTimeSource: 'guardian',
      noPickup: false,
      updatedByStaffName: '保護者の申請（承認：職員 冬子）',
    });
    await runLineTick(db.asFirestore(), at(15, '11:00'), [dayConfirmProvider(TOKEN)]);
    const m = line.pushMessageCalls.filter((c) => c.lineUserId === P2).map((c) => JSON.stringify(c.message));
    expect(m).toHaveLength(1);
    expect(m[0]).toContain('15:45にお迎えに上がる予定');
    expect(db.get(fcol('pickupConfirmations'), '2026-12-15_kid-c')?.pickupTime).toBe('15:45');
  });
});

describe('お迎え先を直したときの知らせ（2026-12-13）', () => {
  const places = [{index: 0, label: '自宅'}, {index: 1, label: '祖父母宅'}];
  const days = () => reqDays().map((d, i) => (i === 2 ? {...d, pickup: 0, pickupLabel: '自宅'} : d));
  const decided = (extra: Record<string, unknown>) => ({
    ...approval(allApproved),
    notify: true, // 直した日がある
    days: {
      ...approval(allApproved).days as Record<string, unknown>,
      [DAYS[2]]: {decision: 'modified', use: true, typeId: null, typeName: null, time: null, pickupTime: null, ...extra},
    },
  });

  it('お迎え先だけを直した日は、お迎え先の行だけ', () => {
    expect(resultLines({days: days(), approval: decided({pickup: 1, pickupLabel: '祖父母宅'})}, places)).toEqual([
      '12/16（水）: お迎え先を「祖父母宅」に直しました（申請: 自宅）',
    ]);
    expect(resultLines({days: days(), approval: decided({pickup: 'none'})}, places)).toEqual([
      '12/16（水）: お迎え先を「お迎えなし（自分で来ます）」に直しました（申請: 自宅）',
    ]);
  });

  it('時刻とお迎え先の両方を直した日は 2 行。同じ場所のまま直した日は今までの行だけ', () => {
    expect(resultLines({days: days(), approval: decided({time: '16:00', pickupTime: '16:00', pickup: 1})}, places)).toEqual([
      '12/16（水）: 「使う・お迎え 16:00」に直しました（申請: 使う）',
      '12/16（水）: お迎え先を「祖父母宅」に直しました（申請: 自宅）',
    ]);
    expect(resultLines({days: days(), approval: decided({time: '16:00', pickupTime: '16:00', pickup: 0})}, places)).toEqual([
      '12/16（水）: 「使う・お迎え 16:00」に直しました（申請: 使う）',
    ]);
  });

  it('申請に場所が無い日（古い入力ページ）・お休みに直した日には、お迎え先の行を出さない', () => {
    expect(resultLines({days: reqDays(), approval: decided({pickup: 1})}, places)).toEqual([
      '12/16（水）: 「使う」に直しました（申請: 使う）',
    ]);
    expect(resultLines({days: days(), approval: decided({use: false, pickup: 1})}, places)).toEqual([
      '12/16（水）: 「使わない」に直しました（申請: 使う）',
    ]);
  });

  it('送る文に、児童の今の呼び名でお迎え先の行が入る', async () => {
    db.seed(fcol('customers'), 'kid-c', {
      name: '架空 kid-c', isActive: true, regularDays: [1, 3, 5],
      transportLocations: [{address: '架空市 一丁目', label: '自宅'}, {address: '架空市 二丁目', label: ''}],
    });
    db.seed(fcol('weeklySubmissions'), `${WEEK}_kid-c`, {
      weekKey: WEEK, customerId: 'kid-c', customerName: '架空 kid-c', status: 'submitted', revision: 1,
      days: days(), approval: decided({pickup: 1}),
    });
    const r = await notice(['kid-c']);
    expect(r.sent).toBe(2);
    const t = textsTo(P2)[0];
    expect(t).toContain('12/16（水）: お迎え先を「場所2」に直しました（申請: 自宅）');
    expect(t).not.toContain('架空市');
  });
});
