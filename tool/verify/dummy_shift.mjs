// 検証用の事業所の暦とシフト（2026-12-14 段B0・B1）。架空の職員（seed.mjs の dummy-s001〜003）。
//
// facilities/{f}/calendarMonths/{YYYY-MM}: days.{DD} = { open?, event? }（ふだんの曜日と違う日・行事だけ）
// facilities/{f}/shiftMonths/{YYYY-MM}:   cells.{staffId}.{DD} = { k?, from?, to? }
// 形は lib/models/shift.dart と同じ。
//
// 見られるもの（今月と次の月）:
// - 3 回目の土曜は休業日、その次の日曜は行事で開所（架空の季節の会）
// - 3 回目の水曜に行事（架空の避難訓練）
// - 1 月なら 1/1〜1/3 は休業日（祝日は設定の祝日の一覧から「祝」と出る）
// - 職員 春子: 毎週水曜に「休」・2 回目の金曜に「有休」
// - 職員 夏男: 開所の土曜に「休」・3 回目の月曜に「希望休」
// - 職員 秋子: 毎週火曜は 15:00 まで・4 回目の木曜は「研修」（設定で足した種類）

const pad = (n) => String(n).padStart(2, '0');
const monthKey = (y, m) => `${y}-${pad(m)}`;

/** その月の [weekday]（1=月〜7=日）の [nth] 回目の日 */
function nthWeekday(y, m, weekday, nth) {
  const first = new Date(y, m - 1, 1);
  const w = ((first.getDay() + 6) % 7) + 1;
  const day = 1 + ((weekday - w + 7) % 7) + (nth - 1) * 7;
  return day <= new Date(y, m, 0).getDate() ? day : null;
}

function buildMonth(y, m) {
  const last = new Date(y, m, 0).getDate();
  const wd = (d) => ((new Date(y, m - 1, d).getDay() + 6) % 7) + 1;

  const days = {};
  const sat3 = nthWeekday(y, m, 6, 3);
  if (sat3) {
    days[pad(sat3)] = { open: false };
    if (sat3 + 1 <= last) days[pad(sat3 + 1)] = { open: true, event: '架空の季節の会' };
  }
  const wed3 = nthWeekday(y, m, 3, 3);
  if (wed3) days[pad(wed3)] = { event: '架空の避難訓練' };
  if (m === 1) for (const d of [1, 2, 3]) days[pad(d)] = { ...(days[pad(d)] ?? {}), open: false };
  const closed = (d) => {
    const o = days[pad(d)]?.open;
    if (o !== undefined) return !o;
    return wd(d) === 7; // ふだんは月〜土が開所
  };

  const haru = {}, natsu = {}, aki = {};
  for (let d = 1; d <= last; d++) {
    if (closed(d)) continue;
    if (wd(d) === 3) haru[pad(d)] = { k: 'off' };
    if (wd(d) === 6) natsu[pad(d)] = { k: 'off' };
    if (wd(d) === 2) aki[pad(d)] = { to: '15:00' };
  }
  const fri2 = nthWeekday(y, m, 5, 2);
  if (fri2 && !closed(fri2)) haru[pad(fri2)] = { k: 'paid' };
  const mon3 = nthWeekday(y, m, 1, 3);
  if (mon3 && !closed(mon3)) natsu[pad(mon3)] = { k: 'wish' };
  const thu4 = nthWeekday(y, m, 4, 4);
  if (thu4 && !closed(thu4)) aki[pad(thu4)] = { k: 'c-training' };

  return {
    id: monthKey(y, m),
    calendar: { days },
    shift: { cells: { 'dummy-s001': haru, 'dummy-s002': natsu, 'dummy-s003': aki } },
  };
}

/** 今月と次の月の暦とシフト */
export function buildDemoShift(today) {
  const y = today.getFullYear(), m = today.getMonth() + 1;
  const next = new Date(y, m, 1);
  return [buildMonth(y, m), buildMonth(next.getFullYear(), next.getMonth() + 1)];
}

/** 設定で足した種類（dummy_settings.mjs から使う） */
export const DEMO_SHIFT_KINDS = [
  { code: 'c-training', label: '研修', key: 'T', counts: true },
];
