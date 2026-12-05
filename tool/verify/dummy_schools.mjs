// 学校の下校時刻の表と、時間割の入力で型を選んである週（段2。2026-12-05）。
// 学校名は dummy_customers.mjs の SCHOOLS と同じ架空の名前。
// 保存の形は lib/models/school_timetable.dart の toFirestoreData と、
// lib/services/timetable_service.dart の TimetableService.save と同じ。
import { SCHOOLS, schoolOf } from './dummy_customers.mjs';
import { buildDemoWeeks, ymd } from './dummy_schedule.mjs';

const TYPES = [
  { id: 't4', name: '4時間' },
  { id: 't5', name: '5時間' },
  { id: 't6', name: '6時間' },
];

/**
 * 学校の表 4 校（文書の名前は固定: dummy-school-1〜4）
 * - 検証第一小学校: 低学年（小1〜小3）と高学年で時刻が違う。低学年の 6時間は空（選べない）
 * - 検証第二小学校: 迎えに行くまでの分を 15 分に変えている。型「短縮」を足してある
 * - 第五中学校（検証用）: 4時間は空
 * - 検証高等学校: 4時間は空
 */
export function buildDemoSchools() {
  const band = (id, name, grades, times) => ({ id, name, grades, times });
  return [
    {
      id: 'dummy-school-1',
      data: {
        name: SCHOOLS[0],
        offsetMinutes: null,
        types: TYPES,
        bands: [
          band('all', '高学年', [], { t4: '12:45', t5: '14:35', t6: '15:25' }),
          band('low', '低学年', ['小1', '小2', '小3'], { t4: '12:30', t5: '14:20' }),
        ],
      },
    },
    {
      id: 'dummy-school-2',
      data: {
        name: SCHOOLS[1],
        offsetMinutes: 15,
        types: [...TYPES, { id: 't7', name: '短縮' }],
        bands: [band('all', '全学年', [], { t4: '12:40', t5: '14:30', t6: '15:20', t7: '13:10' })],
      },
    },
    {
      id: 'dummy-school-3',
      data: {
        name: SCHOOLS[2],
        offsetMinutes: null,
        types: TYPES,
        bands: [band('all', '全学年', [], { t5: '14:50', t6: '15:40' })],
      },
    },
    {
      id: 'dummy-school-4',
      data: {
        name: SCHOOLS[3],
        offsetMinutes: null,
        types: TYPES,
        bands: [band('all', '全学年', [], { t5: '14:40', t6: '15:30' })],
      },
    },
  ];
}

/** 行の印（lib/services/timetable_service.dart の TimetableRowKey.id と同じ FNV-1a 32 ビット） */
export function rowKeyId(school, grade) {
  let h = 0x811c9dc5;
  const s = `${school}|${grade}`;
  for (let i = 0; i < s.length; i++) {
    h = (h ^ s.charCodeAt(i)) >>> 0;
    h = (h * 0x193 + (h % 0x100) * 0x1000000) % 0x100000000;
  }
  return h.toString(16).padStart(8, '0');
}

/**
 * その週（今日を含む週）の月〜土に、利用の予定がある「学校 × 学年」の行ごとに型を選んだもの。
 * 予定のお迎えの時刻には入れていない（画面で次の週を開くと「前の週から」で出て、保存すると入る）
 * - 月・木・金: 6時間（6時間が空の行は 5時間）
 * - 火: 5時間。水: 検証第二小学校は「短縮」、ほかは 5時間
 * - 土: 手で時刻 10:00
 */
export function buildDemoDayChoices(today) {
  const schools = buildDemoSchools();
  const weeks = buildDemoWeeks(today);
  const week = weeks[1];
  const out = [];
  for (const slot of week.slots) {
    const dow = slot.date.getDay() === 0 ? 7 : slot.date.getDay();
    if (dow === 7) continue;
    const rows = new Map();
    for (const e of slot.entries) {
      if (e.status === 'cancelled') continue;
      const n = Number(e.customerId.replace('dummy-c', ''));
      const { school, grade } = schoolOf(n);
      rows.set(`${school}|${grade}`, { school, grade });
    }
    for (const { school, grade } of rows.values()) {
      const s = schools.find((x) => x.data.name === school).data;
      const b = s.bands.slice(1).find((x) => x.grades.includes(grade)) ?? s.bands[0];
      const pick = (id) => ({ kind: 'type', typeId: id, typeName: s.types.find((t) => t.id === id).name, time: null });
      let choice;
      if (dow === 6) choice = { kind: 'time', typeId: null, typeName: null, time: '10:00' };
      else if (dow === 2) choice = pick('t5');
      else if (dow === 3) choice = pick(b.times.t7 ? 't7' : 't5');
      else choice = pick(b.times.t6 ? 't6' : 't5');
      out.push({
        id: `${ymd(slot.date)}_${rowKeyId(school, grade)}`,
        data: { date: ymd(slot.date), school, grade, ...choice },
      });
    }
  }
  return out;
}
