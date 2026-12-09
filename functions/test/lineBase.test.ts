/**
 * 段3-0（2026-12-09）: 保護者向け LINE の土台
 *  - 保護者ごとのつながり（きょうだい・保護者 2 人・ブロック・古い連携コード）
 *  - 空き枠のお知らせの送り先は Functions が引く（アプリから渡された ID は使わない）・保護者ごとに 1 通
 *  - 月の通数の上限・記録（生の LINE の ID を書かない）
 *  - 応募のボタン（きょうだいの児童ごとのボタン）・「埋まりました」は保護者ごとに 1 通
 *  - つながりを外す（Callable）
 *  - 10 分ごとの処理の骨組み・送る回の印・設定の丸め
 * LINE には送らない（FakeLineApi）。ID はすべて形式だけの架空の値。
 */
import type {CallableRequest} from 'firebase-functions/v2/https';

import {setLineApiForTest} from '../src/line/client';
import {processWebhookEvents, MSG_LINKED, MSG_WRONG_CODE} from '../src/lineWebhook';
import {handleSendVacancyNotice} from '../src/sendVacancyNotice';
import {handleSlotPostback} from '../src/slotPostback';
import {buildPostbackData, parsePostbackData, childButtonLabel} from '../src/slotMessage';
import {hashLineUserId, makeSlotId} from '../src/slots';
import {handleLineUnlink} from '../src/lineUnlink';
import {resolveRecipients} from '../src/line/contacts';
import {monthKeyJst} from '../src/line/usage';
import {
  dueWeekly,
  jstParts,
  reserveSendMark,
  runLineTick,
  weeklyOccurrence,
  type TickJobProvider,
} from '../src/lineTick';
import {
  DEFAULT_LINE_AUTOMATION,
  sanitizeLineAutomation,
} from '../src/line/automationSettings';
import {FakeFirestore} from './fakeFirestore';
import {FakeLineApi} from './fakeLineApi';

const SECRET = 'dummy-channel-secret-for-test';
const TOKEN = 'dummy-access-token-for-test';
const FAC = 'fac-x';
const OTHER = 'fac-y';
const DATE = '2026-12-10';
const ABSENT = 'kid-absent';
// 形式だけの架空の LINE の ID（実在しない）
const P1 = 'U' + '1'.repeat(32); // 保護者 1（きょうだい kid-a・kid-b）
const P2 = 'U' + '2'.repeat(32); // 保護者 2（kid-a のもう 1 人の保護者）
const P3 = 'U' + '3'.repeat(32); // 保護者 3（kid-c）
const h = (u: string) => hashLineUserId(u, SECRET);

let db: FakeFirestore;
let line: FakeLineApi;

const kid = (id: string, fac = FAC, extra: Record<string, unknown> = {}) =>
  db.seed(`facilities/${fac}/customers`, id, {name: `架空 ${id}`, isActive: true, ...extra});

const code = (c: string, customerId: string, facilityId?: string) =>
  db.seed('linking_codes', c, {
    code: c,
    customerId,
    expiresAt: new Date(Date.now() + 86400000),
    ...(facilityId ? {facilityId} : {}),
  });

const msg = (userId: string, text: string, n = 1) => ({
  type: 'message',
  replyToken: `rt-${n}`,
  source: {userId, type: 'user'},
  message: {type: 'text', text},
});

async function link(userId: string, c: string, customerId: string, fac: string | null = FAC) {
  code(c, customerId, fac ?? undefined);
  return processWebhookEvents(db.asFirestore(), TOKEN, [msg(userId, c)], SECRET);
}

const req = (data: unknown, uid = 'staff-1') =>
  ({data, auth: {uid, token: {}}, rawRequest: {}, acceptsStreaming: false}) as unknown as CallableRequest<unknown>;

/** 生の LINE の ID が lineContacts 以外の保存先に書かれていないこと */
function expectNoRawIdOutsideContacts() {
  for (const [col, docs] of db.store.entries()) {
    if (col.endsWith('/lineContacts')) continue;
    if (col === 'line_linkage' || col === 'linking_codes') continue; // 古い形（このテストでは書かない）
    const text = JSON.stringify([...docs.values()]);
    for (const u of [P1, P2, P3]) {
      expect({col, has: text.includes(u)}).toEqual({col, has: false});
    }
  }
}

beforeEach(() => {
  db = new FakeFirestore();
  line = new FakeLineApi();
  setLineApiForTest(line);
  db.seed('facilities', FAC, {name: '検証用'});
  db.seed('facilities', OTHER, {name: '別の事業所'});
  db.seed('memberships', 'staff-1', {facilityId: FAC});
  db.seed('memberships', 'staff-other', {facilityId: OTHER});
  for (const id of ['kid-a', 'kid-b', 'kid-c', ABSENT]) kid(id);
  kid('kid-z', OTHER);
});
afterEach(() => setLineApiForTest(null));

describe('保護者ごとのつながり', () => {
  test('連携コードに書かれた事業所に、保護者の文書と児童の連携状況を作る（最上位の line_linkage には書かない）', async () => {
    const r = await link(P1, 'AAA111', 'kid-a');
    expect(r[0].reply).toBe(MSG_LINKED);
    expect(r[0].linkedCustomerId).toBe('kid-a');
    const c = db.get(`facilities/${FAC}/lineContacts`, h(P1))!;
    expect(c.lineUserId).toBe(P1);
    expect(c.childIds).toEqual(['kid-a']);
    const s = db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!;
    expect([s.linked, s.contactCount]).toEqual([true, 1]);
    expect(db.docs('line_linkage')).toEqual({});
    expect(db.docs('linking_codes')).toEqual({}); // 使ったコードは消す
    expectNoRawIdOutsideContacts();
  });

  test('同じ保護者が 2 人目の児童のコードを送ると、児童の一覧に足す（きょうだい）', async () => {
    await link(P1, 'AAA111', 'kid-a');
    await link(P1, 'BBB222', 'kid-b');
    const c = db.get(`facilities/${FAC}/lineContacts`, h(P1))!;
    expect(c.childIds).toEqual(['kid-a', 'kid-b']);
    expect(Object.keys(db.docs(`facilities/${FAC}/lineContacts`))).toHaveLength(1);
    expect(db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-b')!.linked).toBe(true);
  });

  test('保護者が 2 人でも上書きしない（児童の連携状況に 2 人並ぶ）', async () => {
    await link(P1, 'AAA111', 'kid-a');
    await link(P2, 'CCC333', 'kid-a');
    const s = db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!;
    expect(s.contactCount).toBe(2);
    expect((s.contacts as Array<{contactId: string}>).map((x) => x.contactId).sort()).toEqual(
      [h(P1), h(P2)].sort()
    );
    expect(db.get(`facilities/${FAC}/lineContacts`, h(P1))!.lineUserId).toBe(P1);
    expect(db.get(`facilities/${FAC}/lineContacts`, h(P2))!.lineUserId).toBe(P2);
  });

  test('コードの事業所にいない児童（書き換えられたコード）はつながない', async () => {
    const r = await link(P1, 'DDD444', 'kid-z', FAC); // kid-z は別の事業所の児童
    expect(r[0].reply).toBe(MSG_WRONG_CODE);
    expect(db.docs(`facilities/${FAC}/lineContacts`)).toEqual({});
    expect(db.docs(`facilities/${OTHER}/lineContacts`)).toEqual({});
  });

  test('事業所の無い古いコード（再読み込み前のアプリが発行）は、児童がいる 1 つの事業所につなぐ', async () => {
    await link(P3, 'EEE555', 'kid-z', null);
    expect(db.get(`facilities/${OTHER}/lineContacts`, h(P3))!.childIds).toEqual(['kid-z']);
    expect(db.docs('line_linkage')).toEqual({});
  });

  test('事業所の無い古いコードで、児童がどの事業所にもいなければ、今までどおり line_linkage に書く', async () => {
    await link(P3, 'FFF666', 'kid-unknown', null);
    expect(db.get('line_linkage', 'kid-unknown')!.lineUserId).toBe(P3);
  });

  test('ブロック（unfollow）で連携していない扱いになり、友だちに戻す（follow）と戻る', async () => {
    await link(P1, 'AAA111', 'kid-a');
    await processWebhookEvents(db.asFirestore(), TOKEN, [{type: 'unfollow', source: {userId: P1}}], SECRET);
    expect(db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!.linked).toBe(false);
    const r1 = await resolveRecipients(db.asFirestore(), FAC, ['kid-a']);
    expect(r1.notLinked).toEqual(['kid-a']);
    await processWebhookEvents(db.asFirestore(), TOKEN, [{type: 'follow', replyToken: 'rt', source: {userId: P1}}], SECRET);
    expect(db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!.linked).toBe(true);
    const log = Object.values(db.docs(`facilities/${FAC}/lineMessageLog`)).map((x) => x.kind);
    expect(log).toEqual(expect.arrayContaining(['link', 'unfollow', 'follow']));
    expectNoRawIdOutsideContacts();
  });
});

describe('空き枠のお知らせ: 送り先は Functions が引く', () => {
  const send = (recipients: unknown[], uid = 'staff-1', extra: Record<string, unknown> = {}) =>
    handleSendVacancyNotice(
      req({date: DATE, message: '空きが出ました。', recipients, sourceAbsentCustomerId: ABSENT, ...extra}, uid),
      db.asFirestore(),
      TOKEN,
      SECRET
    );

  beforeEach(async () => {
    await link(P1, 'AAA111', 'kid-a', FAC);
    await link(P1, 'BBB222', 'kid-b', FAC);
    await link(P2, 'CCC333', 'kid-a', FAC);
    await link(P3, 'GGG777', 'kid-c', FAC);
    line.reset();
  });

  test('きょうだいは保護者ごとに 1 通。児童ごとの応募ボタンが付く。保護者 2 人ならそれぞれに届く', async () => {
    const out = await send([
      {customerId: 'kid-a', childName: '架空 kid-a'},
      {customerId: 'kid-b', childName: '架空 kid-b'},
      {customerId: 'kid-c', childName: '架空 kid-c'},
    ]);
    expect(out.sentCount).toBe(3);
    // P1（a・b）・P2（a）・P3（c）の 3 通
    expect(line.pushMessageCalls.map((c) => c.lineUserId).sort()).toEqual([P1, P2, P3].sort());
    const p1 = line.pushMessageCalls.find((c) => c.lineUserId === P1)!.message as {
      contents: {footer: {contents: Array<{action: {data: string; label: string}}>}};
    };
    const buttons = p1.contents.footer.contents;
    expect(buttons.map((b) => parsePostbackData(b.action.data)!.childId)).toEqual(['kid-a', 'kid-b']);
    expect(buttons.every((b) => b.action.label.length <= 20)).toBe(true);
    // 1 人だけの保護者は今までどおりボタン 1 つ（児童は付けない）
    const p3 = line.pushMessageCalls.find((c) => c.lineUserId === P3)!.message as {
      contents: {footer: {contents: Array<{action: {data: string}}>}};
    };
    expect(p3.contents.footer.contents).toHaveLength(1);
    expect(parsePostbackData(p3.contents.footer.contents[0].action.data)!.childId).toBeUndefined();
    // 通知を受けた児童に、その保護者の印が付く（同じ児童に 2 人）
    const slot = db.get('slots', makeSlotId(DATE, ABSENT))!;
    const nl = slot.notifiedList as Array<{customerId: string; lineUserIdHash: string}>;
    expect(nl.filter((n) => n.customerId === 'kid-a').map((n) => n.lineUserIdHash).sort()).toEqual(
      [h(P1), h(P2)].sort()
    );
    // 月の通数・記録
    expect(db.get(`facilities/${FAC}/lineUsage`, monthKeyJst(new Date()))!.count).toBe(3);
    const logs = Object.values(db.docs(`facilities/${FAC}/lineMessageLog`)).filter((x) => x.kind === 'vacancy');
    expect(logs).toHaveLength(3);
    expect(logs.every((x) => x.status === 'sent')).toBe(true);
    // 二重送信の記録に生の LINE の ID は書かない
    expect(db.get('notification_logs', `${DATE}_kid-a`)!.lineUserId).toBeUndefined();
    expectNoRawIdOutsideContacts();
  });

  test('アプリから渡された LINE の ID は使わない（つながりの保護者へ送る）', async () => {
    const forged = 'U' + 'e'.repeat(32);
    await send([{customerId: 'kid-c', lineUserId: forged, childName: '架空'}]);
    expect(line.pushCalls.map((c) => c.lineUserId)).toEqual([P3]);
  });

  test('ほかの事業所の児童・連携していない児童には送らない', async () => {
    kid('kid-d');
    const out = await send([
      {customerId: 'kid-z', childName: '架空'},
      {customerId: 'kid-d', childName: '架空'},
    ]);
    expect(line.pushCalls).toHaveLength(0);
    expect(out.invalidCount).toBe(2);
    expect(out.results.map((r) => r.error)).toEqual([
      'LINE が連携されていません。',
      'この事業所の在籍中の児童ではありません。',
    ]);
  });

  test('古い形の連携（line_linkage・顧客の文書の lineUserId）も送り先として読む', async () => {
    const legacy1 = 'U' + '4'.repeat(32);
    const legacy2 = 'U' + '5'.repeat(32);
    kid('kid-l1');
    kid('kid-l2', FAC, {lineUserId: legacy2});
    db.seed('line_linkage', 'kid-l1', {customerId: 'kid-l1', lineUserId: legacy1});
    const out = await send([
      {customerId: 'kid-l1', childName: '架空'},
      {customerId: 'kid-l2', childName: '架空'},
    ]);
    expect(out.sentCount).toBe(2);
    expect(line.pushCalls.map((c) => c.lineUserId).sort()).toEqual([legacy1, legacy2].sort());
  });

  test('月の通数の上限を超えるものは送らずに止め、あとで送り直せるように記録を消す', async () => {
    db.seed(`facilities/${FAC}/settings`, 'app', {lineAutomation: {monthlyLimit: 1}});
    const out = await send([
      {customerId: 'kid-c', childName: '架空 kid-c'},
      {customerId: 'kid-b', childName: '架空 kid-b'},
    ]);
    expect(line.pushCalls).toHaveLength(1);
    expect(out.quotaStopped).toBe(true);
    expect(out.sentCount).toBe(1);
    expect(out.failedCount).toBe(1);
    const usage = db.get(`facilities/${FAC}/lineUsage`, monthKeyJst(new Date()))!;
    expect(usage.count).toBe(1);
    expect(usage.stoppedAt).toBeInstanceOf(Date);
    const stopped = Object.values(db.docs(`facilities/${FAC}/lineMessageLog`)).filter((x) => x.status === 'stopped_quota');
    expect(stopped).toHaveLength(1);
    // 止めた児童の二重送信の記録は残さない（上限を上げれば送り直せる）
    const stoppedKid = out.results.find((r) => r.status === 'failed')!.customerId;
    expect(db.get('notification_logs', `${DATE}_${stoppedKid}`)).toBeUndefined();
  });

  test('送れなかった push（LINE が 2xx 以外）は月の通数に数えない', async () => {
    line.failUserIds.add(P3);
    await send([{customerId: 'kid-c', childName: '架空'}]);
    expect(db.get(`facilities/${FAC}/lineUsage`, monthKeyJst(new Date()))!.count).toBe(0);
  });
});

describe('応募のボタン（きょうだい）・「埋まりました」', () => {
  const sid = makeSlotId(DATE, ABSENT);
  const press = (userId: string, n: number, childId?: string, action: 'claim' | 'release' = 'claim') => {
    const slot = db.get('slots', sid)!;
    return handleSlotPostback(
      db.asFirestore(),
      TOKEN,
      {
        type: 'postback',
        replyToken: `rt-${n}`,
        webhookEventId: `ev-${n}`,
        source: {userId},
        postback: {data: buildPostbackData(action, sid, slot.linkCode as string, childId)},
      },
      SECRET
    );
  };

  beforeEach(async () => {
    await link(P1, 'AAA111', 'kid-a', FAC);
    await link(P1, 'BBB222', 'kid-b', FAC);
    await link(P3, 'GGG777', 'kid-c', FAC);
    await handleSendVacancyNotice(
      req({
        date: DATE,
        message: '空きが出ました。',
        recipients: ['kid-a', 'kid-b', 'kid-c'].map((customerId) => ({customerId, childName: customerId})),
        sourceAbsentCustomerId: ABSENT,
      }),
      db.asFirestore(),
      TOKEN,
      SECRET
    );
    line.reset();
  });

  test('ボタンの児童で応募が確定する。ほかの保護者には「埋まりました」を保護者ごとに 1 通', async () => {
    const r = await press(P1, 1, 'kid-b');
    expect(r.outcome).toBe('claimed');
    expect((db.get('slots', sid)!.claimedBy as {customerId: string}).customerId).toBe('kid-b');
    // 確定した保護者（P1）には取り消しボタン 1 通。きょうだいの kid-a 分の「埋まりました」は送らない
    const toP1 = line.pushCalls.filter((c) => c.lineUserId === P1);
    expect(toP1).toHaveLength(1);
    expect(toP1[0].text).toContain('キャンセルする');
    expect(line.pushCalls.filter((c) => c.lineUserId === P3)).toHaveLength(1);
    const kinds = Object.values(db.docs(`facilities/${FAC}/lineMessageLog`)).map((x) => `${x.direction}:${x.kind}`);
    expect(kinds).toEqual(expect.arrayContaining(['in:postback', 'out:claimed', 'out:filled']));
    expectNoRawIdOutsideContacts();
  });

  test('ほかの保護者の児童をボタンの値に入れても確定しない（改ざん）', async () => {
    const r = await press(P3, 2, 'kid-a');
    expect(r.outcome).toBe('not_notified');
    expect(db.get('slots', sid)!.status).toBe('open');
  });

  test('取り消しは、確定した保護者が押したときだけ（確定した児童を取り消す）', async () => {
    await press(P1, 3, 'kid-a');
    expect((await press(P3, 4, undefined, 'release')).outcome).toBe('release_denied');
    expect((await press(P1, 5, undefined, 'release')).outcome).toBe('released');
  });

  test('児童の付いていない古いボタン（1 人分）も今までどおり押せる', async () => {
    const r = await press(P3, 6);
    expect(r.outcome).toBe('claimed');
    expect((db.get('slots', sid)!.claimedBy as {customerId: string}).customerId).toBe('kid-c');
  });
});

describe('つながりを外す（lineUnlink）', () => {
  beforeEach(async () => {
    await link(P1, 'AAA111', 'kid-a', FAC);
    await link(P1, 'BBB222', 'kid-b', FAC);
    await link(P2, 'CCC333', 'kid-a', FAC);
  });

  test('ログインと所属が要る', async () => {
    await expect(
      handleLineUnlink({...req({customerId: 'kid-a'}), auth: undefined} as never, db.asFirestore())
    ).rejects.toMatchObject({code: 'unauthenticated'});
    await expect(handleLineUnlink(req({customerId: 'kid-a'}, 'nobody'), db.asFirestore())).rejects.toMatchObject({
      code: 'permission-denied',
    });
  });

  test('保護者を 1 人だけ外す。児童が残らない保護者の文書は消す（生の ID を残さない）', async () => {
    const r = await handleLineUnlink(req({customerId: 'kid-a', contactId: h(P2)}), db.asFirestore());
    expect(r).toEqual({removed: 1, remaining: 1});
    expect(db.get(`facilities/${FAC}/lineContacts`, h(P2))).toBeUndefined();
    expect(db.get(`facilities/${FAC}/lineContacts`, h(P1))!.childIds).toEqual(['kid-a', 'kid-b']);
    const r2 = await handleLineUnlink(req({customerId: 'kid-a'}), db.asFirestore());
    expect(r2).toEqual({removed: 1, remaining: 0});
    expect(db.get(`facilities/${FAC}/lineContacts`, h(P1))!.childIds).toEqual(['kid-b']);
    expect(db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!.linked).toBe(false);
  });

  test('ほかの事業所の職員は外せない（所属の事業所の児童だけ）', async () => {
    const r = await handleLineUnlink(req({customerId: 'kid-a'}, 'staff-other'), db.asFirestore());
    expect(r).toEqual({removed: 0, remaining: 0});
    expect(db.get(`facilities/${FAC}/lineLinkStatus`, 'kid-a')!.contactCount).toBe(2);
  });

  test('おかしい値は受け付けない', async () => {
    await expect(handleLineUnlink(req({customerId: 'a/b'}), db.asFirestore())).rejects.toMatchObject({
      code: 'invalid-argument',
    });
    await expect(
      handleLineUnlink(req({customerId: 'kid-a', contactId: 'xyz'}), db.asFirestore())
    ).rejects.toMatchObject({code: 'invalid-argument'});
  });
});

describe('10 分ごとの処理の骨組み', () => {
  // 2026-12-12（土）19:05 日本時間 = 10:05 UTC
  const SAT_1905 = new Date(Date.UTC(2026, 11, 12, 10, 5));

  test('日本時間で曜日・時刻を数える', () => {
    expect(jstParts(new Date(Date.UTC(2026, 11, 12, 15, 30)))).toEqual({
      dateKey: '2026-12-13', // UTC 15:30 は日本時間の翌日 0:30
      weekday: 7,
      minutes: 30,
    });
    const o = weeklyOccurrence({weekday: 6, time: '19:00'}, SAT_1905);
    expect(o.at.toISOString()).toBe('2026-12-12T10:00:00.000Z');
    expect(o.weekKey).toBe('2026-W50');
    expect(dueWeekly({weekday: 6, time: '19:00'}, SAT_1905)).toBe('2026-W50');
    expect(dueWeekly({weekday: 6, time: '19:10'}, SAT_1905)).toBeNull(); // まだ
    expect(dueWeekly({weekday: 6, time: '15:00'}, SAT_1905)).toBeNull(); // 3 時間より前の回は送らない
  });

  test('送るものが無いときは何も送らずに終わる（使う設定でも、使わない設定でも）', async () => {
    db.seed(`facilities/${FAC}/settings`, 'app', {lineAutomation: {enabled: true}});
    const r = await runLineTick(db.asFirestore(), SAT_1905);
    expect(r.facilities.map((f) => [f.facilityId, f.enabled, f.due, f.ran])).toEqual([
      [FAC, true, 0, 0],
      [OTHER, false, 0, 0],
    ]);
    expect(line.pushCalls).toHaveLength(0);
    expect(db.docs(`facilities/${FAC}/lineSendMarks`)).toEqual({});
  });

  test('送る回の印で、同じ回は 1 度だけ送る（10 分ごとの処理が重なっても）', async () => {
    db.seed(`facilities/${FAC}/settings`, 'app', {lineAutomation: {enabled: true}});
    let runs = 0;
    const provider: TickJobProvider = async (_db, _f, s, now) => {
      const week = dueWeekly(s.weeklyRequest, now);
      return week === null
        ? []
        : [{markId: `${week}_weeklyRequest`, kind: 'weeklyRequest', run: async () => ({sent: ++runs, stopped: 0})}];
    };
    const r1 = await runLineTick(db.asFirestore(), SAT_1905, [provider]);
    const r2 = await runLineTick(db.asFirestore(), new Date(SAT_1905.getTime() + 10 * 60000), [provider]);
    expect(runs).toBe(1);
    expect(r1.facilities[0].ran).toBe(1);
    expect(r2.facilities[0].skippedByMark).toBe(1);
    expect(db.get(`facilities/${FAC}/lineSendMarks`, '2026-W50_weeklyRequest')!.status).toBe('done');
    // 使わない設定の事業所では仕事を挙げない
    expect(r1.facilities[1].due).toBe(0);
  });

  test('送る回の印は create で作る（2 度目は false）・おかしい名前は使わない', async () => {
    const p = {facilityId: FAC, markId: '2026-W50_x', kind: 'x', now: SAT_1905};
    expect(await reserveSendMark(db.asFirestore(), p)).toBe(true);
    expect(await reserveSendMark(db.asFirestore(), p)).toBe(false);
    await expect(reserveSendMark(db.asFirestore(), {...p, markId: '../x'})).rejects.toThrow();
  });
});

describe('設定の丸め', () => {
  test('無い・おかしい値は既定値、範囲の外は丸める', () => {
    expect(sanitizeLineAutomation(undefined)).toEqual(DEFAULT_LINE_AUTOMATION);
    const s = sanitizeLineAutomation({
      enabled: 'yes',
      weeklyRequest: {weekday: 9, time: '25:00'},
      weeklyReminders: [{weekday: 6, time: '9:5'}, {weekday: 7, time: '7:05'}, {}, {}, {}],
      dayConfirmTime: '11:3',
      dayConfirmResendIntervalMinutes: 3,
      dayConfirmResendCount: 99,
      dayConfirmChangeCutoffMinutes: 62,
      templates: {dayConfirm: '  ', policy: 'x'.repeat(2000)},
      monthlyLimit: -5,
    });
    expect(s.enabled).toBe(false);
    expect(s.weeklyRequest).toEqual({weekday: 6, time: '19:00'});
    expect(s.weeklyReminders).toHaveLength(3);
    expect(s.weeklyReminders[1]).toEqual({weekday: 7, time: '07:05'});
    expect(s.weeklyReminders[0].time).toBe('21:00'); // 9:5 は時刻ではない
    expect(s.dayConfirmTime).toBe('11:00');
    expect(s.dayConfirmResendIntervalMinutes).toBe(15);
    expect(s.dayConfirmResendCount).toBe(3);
    expect(s.dayConfirmChangeCutoffMinutes).toBe(60);
    expect(s.templates.dayConfirm).toBe(DEFAULT_LINE_AUTOMATION.templates.dayConfirm);
    expect(s.templates.policy).toHaveLength(1000);
    expect(s.monthlyLimit).toBe(0);
  });

  test('児童ごとのボタンの文字は 20 文字に収める', () => {
    expect(childButtonLabel('架空 はなこ')).toBe('架空 はなこさんで応募');
    expect(childButtonLabel('あ'.repeat(30)).length).toBe(20);
  });
});
