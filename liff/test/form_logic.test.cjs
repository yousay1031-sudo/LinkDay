// 週の入力ページの中身の決まり（段3-A）。実行: node --test liff/test/*.test.cjs
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const F = require('../public/form_logic.js');

const DAYS = ['2026-12-14', '2026-12-15', '2026-12-16', '2026-12-17', '2026-12-18', '2026-12-19'];
const LABELS = ['12/14（月）', '12/15（火）', '12/16（水）', '12/17（木）', '12/18（金）', '12/19（土）'];
const types = [
  {id: 't5', name: '5時間', dismissal: '14:25'},
  {id: 't6', name: '6時間', dismissal: null},
];
const load = () => ({
  week: {weekKey: '2026-W51', days: DAYS.map((date, i) => ({date, label: LABELS[i]}))},
  deadlineLabel: '12/13（日）21:00',
  late: false,
  children: [
    {
      customerId: 'kid-a',
      name: '架空 一',
      types,
      submitted: false,
      days: null,
      lastWeek: DAYS.map((date, i) => ({
        date,
        use: i % 2 === 0,
        typeId: i === 0 ? 't5' : null,
        time: i === 2 ? '15:30' : null,
      })),
    },
    {
      customerId: 'kid-b',
      name: '架空 二',
      types: [],
      submitted: true,
      days: DAYS.map((date, i) => ({date, use: i === 5, typeId: null, time: null})),
      lastWeek: DAYS.map((date) => ({date, use: true, typeId: null, time: null})),
    },
  ],
});

test('最初は、出したものがあればその内容、無ければ未選択', () => {
  const s = F.initialState(load());
  assert.deepEqual(s.children[0].days.map((d) => d.use), [null, null, null, null, null, null]);
  assert.deepEqual(s.children[1].days.map((d) => d.use), [false, false, false, false, false, true]);
});

test('未選択の日・型を選んでいない日・時刻の無い日があれば送れない', () => {
  const l = load();
  let s = F.initialState(l);
  const e = F.validate(s, l);
  assert.equal(e.length, 6);
  assert.match(e[0], /架空 一さん 12\/14（月）: 使う・使わないを選んでください/);
  s = F.applyLastWeek(s, l, 'kid-a');
  assert.deepEqual(F.validate(s, l), []);
  s = F.setDay(s, 'kid-a', DAYS[1], {use: true, mode: 'type', typeId: null});
  s = F.setDay(s, 'kid-a', DAYS[3], {use: true, mode: 'time', time: ''});
  const e2 = F.validate(s, l);
  assert.equal(e2.length, 2);
  assert.match(e2[0], /時間割を選んでください/);
  assert.match(e2[1], /お迎えの時刻（時と分）を選んでください/);
});

test('「先週と同じ」で一度に入る（全員・1 人だけ）', () => {
  const l = load();
  const all = F.applyLastWeek(F.initialState(l), l);
  assert.deepEqual(all.children[0].days.map((d) => d.use), [true, false, true, false, true, false]);
  assert.deepEqual(all.children[0].days[0], {date: DAYS[0], use: true, mode: 'type', typeId: 't5', time: null});
  assert.deepEqual(all.children[0].days[2], {date: DAYS[2], use: true, mode: 'time', typeId: null, time: '15:30'});
  assert.deepEqual(all.children[1].days.map((d) => d.use), [true, true, true, true, true, true]);
  const one = F.applyLastWeek(F.initialState(l), l, 'kid-b');
  assert.equal(one.children[0].days[0].use, null);
});

test('先週の型が今の学校の型に無ければ、型は入れない', () => {
  const l = load();
  l.children[0].lastWeek[0].typeId = 'old';
  const s = F.applyLastWeek(F.initialState(l), l);
  assert.deepEqual(s.children[0].days[0], {date: DAYS[0], use: true, mode: 'none', typeId: null, time: null});
});

test('使わないにすると時間割を消す。型から時刻に変えると型を消す', () => {
  const l = load();
  let s = F.applyLastWeek(F.initialState(l), l);
  s = F.setDay(s, 'kid-a', DAYS[0], {use: false});
  assert.deepEqual(s.children[0].days[0], {date: DAYS[0], use: false, mode: 'none', typeId: null, time: null});
  s = F.setDay(s, 'kid-a', DAYS[2], {mode: 'type', typeId: 't6'});
  assert.deepEqual(s.children[0].days[2], {date: DAYS[2], use: true, mode: 'type', typeId: 't6', time: null});
});

test('送る形（Function の決まりと同じ: 月〜土を 1 回ずつ。型か時刻のどちらか）', () => {
  const l = load();
  const s = F.applyLastWeek(F.initialState(l), l);
  const p = F.toPayload(s, l, 'fac-x', 'id-token');
  assert.equal(p.action, 'submit');
  assert.equal(p.w, '2026-W51');
  assert.equal(p.f, 'fac-x');
  assert.equal(p.children.length, 2);
  assert.deepEqual(p.children[0].days[0], {date: DAYS[0], use: true, typeId: 't5', time: null});
  assert.deepEqual(p.children[0].days[1], {date: DAYS[1], use: false});
  assert.deepEqual(p.children[0].days[2], {date: DAYS[2], use: true, typeId: null, time: '15:30'});
  assert.deepEqual(p.children[1].days[0], {date: DAYS[0], use: true, typeId: null, time: null});
  assert.deepEqual(p.children[0].days.map((d) => d.date), DAYS);
});

test('見直しの表の文', () => {
  const l = load();
  const s = F.applyLastWeek(F.initialState(l), l);
  const sum = F.summary(s, l);
  assert.equal(sum[0].name, '架空 一');
  assert.deepEqual(sum[0].rows.slice(0, 3), [
    {label: '12/14（月）', text: '使う・5時間（下校 14:25）'},
    {label: '12/15（火）', text: '使わない'},
    {label: '12/16（水）', text: '使う・お迎え 15:30'},
  ]);
  assert.equal(sum[1].rows[0].text, '使う（時間割は施設にお任せ）');
  assert.equal(F.typeLabel(types[1]), '6時間');
});

test('お迎えの時刻は「時」と「分」の一覧（時は 11〜18、分は 5 分きざみ）', () => {
  assert.deepEqual(F.hourOptions(null), ['11', '12', '13', '14', '15', '16', '17', '18']);
  assert.equal(F.minuteOptions(null).length, 12);
  assert.equal(F.minuteOptions(null)[1], '05');
  assert.equal(F.minuteOptions(null)[11], '55');
  assert.deepEqual(F.splitTime('15:30'), {h: '15', m: '30'});
  assert.deepEqual(F.splitTime('9:05'), {h: '09', m: '05'});
  assert.deepEqual(F.splitTime(null), {h: '', m: ''});
  assert.equal(F.joinTime('15', '30'), '15:30');
  assert.equal(F.joinTime('', ''), null);
});

test('時だけ・分だけ選んだ途中では送れない（両方そろえば送れる）', () => {
  const l = load();
  let s = F.applyLastWeek(F.initialState(l), l);
  s = F.setDay(s, 'kid-a', DAYS[1], {use: true, mode: 'time', time: F.joinTime('15', '')});
  assert.deepEqual(F.splitTime(s.children[0].days[1].time), {h: '15', m: ''});
  let e = F.validate(s, l);
  assert.equal(e.length, 1);
  assert.match(e[0], /12\/15（火）: お迎えの時刻（時と分）を選んでください/);
  s = F.setDay(s, 'kid-a', DAYS[1], {time: F.joinTime('', '40')});
  assert.equal(F.validate(s, l).length, 1);
  s = F.setDay(s, 'kid-a', DAYS[1], {time: F.joinTime('16', '40')});
  assert.deepEqual(F.validate(s, l), []);
  assert.deepEqual(F.toPayload(s, l, 'f', 't').children[0].days[1], {date: DAYS[1], use: true, typeId: null, time: '16:40'});
});

test('5 分きざみでない・範囲の外の保存済みの時刻は、一覧に足してそのまま残す', () => {
  const l = load();
  l.children[0].days = DAYS.map((date, i) => ({date, use: true, typeId: null, time: i === 0 ? '14:42' : i === 1 ? '10:30' : '19:05'}));
  const s = F.initialState(l);
  assert.equal(s.children[0].days[0].time, '14:42');
  assert.ok(F.minuteOptions('14:42').includes('42'));
  assert.deepEqual(F.minuteOptions('14:42').slice(8, 10), ['40', '42']);
  assert.equal(F.hourOptions('10:30')[0], '10');
  assert.equal(F.hourOptions('19:05').at(-1), '19');
  assert.deepEqual(F.validate(s, l), []);
  const p = F.toPayload(s, l, 'f', 't');
  assert.deepEqual(p.children[0].days.slice(0, 3).map((d) => d.time), ['14:42', '10:30', '19:05']);
});

// ── お迎え場所（2026-12-13）──
const placeLoad = () => {
  const l = load();
  // kid-a: 場所 3 つ・ふだんは 2 番目。kid-b: 場所 1 つ。kid-c: ふだんはお迎えなし（場所 1 つ）
  l.children[0].places = [{index: 0, label: '自宅'}, {index: 1, label: '祖父母宅'}, {index: 2, label: '場所3'}];
  l.children[0].usual = 1;
  l.children[1].places = [{index: 0, label: '自宅'}];
  l.children[1].usual = 0;
  l.children.push({
    customerId: 'kid-c', name: '架空 三', types: [], submitted: false, days: null,
    places: [{index: 0, label: '場所1'}], usual: 'none',
    lastWeek: DAYS.map((date) => ({date, use: true, typeId: null, time: null})),
  });
  return l;
};

test('お迎え場所: 選ぶ欄を出すのは、場所が 2 つ以上か、ふだんがお迎えなしの児童だけ', () => {
  const l = placeLoad();
  assert.equal(F.choosable(l.children[0]), true);
  assert.equal(F.choosable(l.children[1]), false);
  assert.equal(F.choosable(l.children[2]), true);
  assert.equal(F.fixedPlaceLabel(l.children[1]), '自宅');
  assert.equal(F.fixedPlaceLabel(l.children[0]), null);
  // 選択肢: 場所の順、最後にお迎えなし。ふだんに「いつも」
  assert.deepEqual(F.placeOptions(l.children[0]), [
    {value: 0, label: '自宅', usual: false},
    {value: 1, label: '祖父母宅', usual: true},
    {value: 2, label: '場所3', usual: false},
    {value: 'none', label: 'お迎えなし（自分で来ます）', usual: false},
  ]);
  assert.deepEqual(F.placeOptions(l.children[2]).map((o) => [o.value, o.usual]), [[0, false], ['none', true]]);
  // ふだんが決まっていない・登録の無い番号なら最初の場所。場所が無ければ選ぶ欄も呼び名も無い
  assert.equal(F.usualPlace({places: [{index: 0, label: 'a'}, {index: 1, label: 'b'}], usual: null}), 0);
  assert.equal(F.usualPlace({places: [{index: 0, label: 'a'}, {index: 1, label: 'b'}], usual: 5}), 0);
  assert.equal(F.fixedPlaceLabel({places: [], usual: null}), null);
  assert.equal(F.fixedPlaceLabel({places: [], usual: 'none'}), 'お迎えなし（自分で来ます）');
});

test('お迎え場所: 最初はふだんの場所。選んだ場所は、使わない日にしても覚えておく', () => {
  const l = placeLoad();
  let s = F.initialState(l);
  assert.deepEqual(s.children[0].days.map((d) => d.pickup), [1, 1, 1, 1, 1, 1]);
  assert.equal('pickup' in s.children[1].days[0], false, '場所 1 つの児童は場所を持たない');
  assert.deepEqual(s.children[2].days.map((d) => d.pickup), ['none', 'none', 'none', 'none', 'none', 'none']);
  s = F.setDay(s, 'kid-a', DAYS[0], {use: true, mode: 'none'});
  s = F.setDay(s, 'kid-a', DAYS[0], {pickup: 2});
  s = F.setDay(s, 'kid-a', DAYS[0], {use: false});
  assert.equal(s.children[0].days[0].pickup, 2);
  s = F.setDay(s, 'kid-a', DAYS[0], {use: true, mode: 'none'});
  assert.equal(s.children[0].days[0].pickup, 2);
});

test('お迎え場所: 送る形。選ぶ欄を出した児童の使う日だけ送る（ほかは送らない＝施設の予定のまま）', () => {
  const l = placeLoad();
  let s = F.applyLastWeek(F.initialState(l), l);
  s = F.setDay(s, 'kid-a', DAYS[2], {pickup: 'none'});
  s = F.setDay(s, 'kid-c', DAYS[1], {pickup: 0});
  assert.deepEqual(F.validate(s, l), []);
  const p = F.toPayload(s, l, 'f', 't');
  assert.deepEqual(p.children[0].days[0], {date: DAYS[0], use: true, typeId: 't5', time: null, pickup: 1});
  assert.deepEqual(p.children[0].days[1], {date: DAYS[1], use: false});
  assert.deepEqual(p.children[0].days[2], {date: DAYS[2], use: true, typeId: null, time: '15:30', pickup: 'none'});
  assert.deepEqual(p.children[1].days[0], {date: DAYS[0], use: true, typeId: null, time: null}, '場所 1 つは送らない');
  assert.deepEqual(p.children[2].days.slice(0, 2).map((d) => d.pickup), ['none', 0]);
  // 住所は持たない・送らない
  assert.equal(JSON.stringify(p).includes('address'), false);
});

test('お迎え場所: 先週と同じ（先週の申請の場所。無ければふだん）と、出したものの読み直し', () => {
  const l = placeLoad();
  l.children[0].lastWeek[0].pickup = 0;
  l.children[0].lastWeek[2].pickup = 9; // 今は登録の無い番号 → ふだん
  l.children[0].days = DAYS.map((date, i) => ({date, use: true, typeId: null, time: null, ...(i === 3 ? {pickup: 'none'} : {})}));
  const s0 = F.initialState(l);
  assert.deepEqual(s0.children[0].days.map((d) => d.pickup), [1, 1, 1, 'none', 1, 1]);
  const s = F.applyLastWeek(s0, l, 'kid-a');
  assert.deepEqual(s.children[0].days.map((d) => d.pickup), [0, 1, 1, 1, 1, 1]);
});

test('お迎え場所: 見直しの表に場所を出し、ふだんと違う日に印', () => {
  const l = placeLoad();
  let s = F.applyLastWeek(F.initialState(l), l);
  s = F.setDay(s, 'kid-a', DAYS[2], {pickup: 0});
  const sum = F.summary(s, l);
  assert.deepEqual(sum[0].rows[0], {label: '12/14（月）', text: '使う・5時間（下校 14:25）', place: '祖父母宅', differs: false});
  assert.deepEqual(sum[0].rows[1], {label: '12/15（火）', text: '使わない'});
  assert.deepEqual(sum[0].rows[2], {label: '12/16（水）', text: '使う・お迎え 15:30', place: '自宅', differs: true});
  assert.deepEqual(sum[1].rows[0], {label: '12/14（月）', text: '使う（時間割は施設にお任せ）', place: '自宅', differs: false});
  assert.equal(sum[2].rows[0].place, 'お迎えなし（自分で来ます）');
});

test('お迎え場所: 古い Function（場所を返さない）とつないでも、今までと同じ形で送る', () => {
  const l = load(); // places・usual が無い
  const s = F.applyLastWeek(F.initialState(l), l);
  assert.equal(s.children[0].days.some((d) => 'pickup' in d), false);
  const p = F.toPayload(s, l, 'f', 't');
  assert.equal(JSON.stringify(p).includes('pickup'), false);
  assert.equal(F.summary(s, l)[0].rows.some((r) => 'place' in r), false);
});
