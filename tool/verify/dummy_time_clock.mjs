// 検証用の出勤簿（2026-12-14 段A1・A2）。架空の職員（seed.mjs の dummy-s001〜003）の記録。
//
// facilities/{f}/timePunches・timePunchEdits・staffPresence に置く。
// 項目は lib/models/time_punch.dart の toFirestoreData と同じ形。
// 見られるもの:
// - 今日: 職員 夏男は出勤中（個人のスマホで押した）、職員 秋子は退勤済み（共用の端末）、職員 春子は未出勤
// - 今月の前の日（日曜を除いて 8 日まで）:
//   - 職員 春子: 1 日に 2 回出勤した日・直した行（本人が退勤を足した＋管理者が休憩を直した）・有休・休み
//   - 職員 夏男: 退勤なしの日・時計がずれている行・あとで送った行
//   - 職員 秋子: ふつうの日
import { ymd } from './dummy_schedule.mjs';

const HARU = { id: 'dummy-s001', name: '職員 春子' };
const NATSU = { id: 'dummy-s002', name: '職員 夏男' };
const AKI = { id: 'dummy-s003', name: '職員 秋子' };

const at = (d, h, m) => new Date(d.getFullYear(), d.getMonth(), d.getDate(), h, m);
const addMin = (t, m) => new Date(t.getTime() + m * 60000);

export function buildDemoTimeClock(today) {
  const punches = [];
  const edits = [];
  const presence = [];
  let n = 0;

  /** 押した記録。[lag] は受け取りまでの分（マイナスは端末の時計が進んでいる） */
  const punch = (s, day, kind, h, m, { br = null, source = 'shared', lag = 0, workDate = null } = {}) => {
    const deviceAt = at(day, h, m);
    const id = `dummy-punch-${ymd(day)}-${s.id.slice(-3)}-${++n}`;
    punches.push({
      id,
      data: {
        staffId: s.id,
        staffName: s.name,
        workDate: workDate ?? ymd(day),
        kind,
        deviceAt,
        serverAt: addMin(deviceAt, lag),
        source,
        breakMinutes: br,
        voidsPunchId: null,
        createdAt: addMin(deviceAt, lag),
        updatedAt: addMin(deviceAt, lag),
        updatedByStaffId: s.id,
        updatedByStaffName: s.name,
      },
    });
    return id;
  };
  const edit = (s, day, action, fields, { by = HARU, role = 'admin', reason, when }) => {
    const id = `dummy-edit-${ymd(day)}-${s.id.slice(-3)}-${++n}`;
    edits.push({
      id,
      data: {
        staffId: s.id,
        staffName: s.name,
        workDate: ymd(day),
        action,
        punchKind: null,
        at: null,
        targetId: null,
        targetKind: null,
        breakMinutes: null,
        leaveKind: null,
        before: '',
        after: '',
        ...fields,
        reason,
        byRole: role,
        createdAt: when,
        updatedAt: when,
        updatedByStaffId: by.id,
        updatedByStaffName: by.name,
      },
    });
    return id;
  };

  // 今月の前の日（日曜を除く。新しい順に 8 日まで）
  const days = [];
  for (let d = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
    d.getMonth() === today.getMonth() && days.length < 8;
    d = new Date(d.getFullYear(), d.getMonth(), d.getDate() - 1)) {
    if (d.getDay() !== 0) days.push(d);
  }
  days.reverse();

  days.forEach((d, i) => {
    // 職員 春子
    if (i === 1) {
      // 1 日に 2 回出勤
      punch(HARU, d, 'in', 8, 0);
      punch(HARU, d, 'out', 11, 0, { br: 0 });
      punch(HARU, d, 'in', 14, 0, { source: 'personal' });
      punch(HARU, d, 'out', 18, 30, { br: 15, source: 'personal' });
    } else if (i === 2) {
      // 退勤を押し忘れ → 本人が足した。休憩は管理者が直した
      const inId = punch(HARU, d, 'in', 8, 50);
      edit(HARU, d, 'addPunch', { punchKind: 'out', at: at(d, 17, 40), after: '退勤 17:40 を足す' },
        { role: 'self', reason: '退勤を押し忘れた', when: at(d, 21, 5) });
      edit(HARU, d, 'setBreak', { targetId: inId, targetKind: 'punch', breakMinutes: 45,
        before: '休憩 0分', after: '休憩 45分' },
      { role: 'admin', reason: '休憩は 45 分だった', when: addMin(at(d, 21, 5), 60 * 24) });
    } else if (i === 3) {
      edit(HARU, d, 'setLeave', { leaveKind: 'paid', before: 'なし', after: '有休' },
        { role: 'admin', reason: '有休の申し出', when: at(d, 9, 30) });
    } else if (i === 5) {
      edit(HARU, d, 'setLeave', { leaveKind: 'off', before: 'なし', after: '休み' },
        { role: 'self', reason: '休みの日', when: at(d, 10, 0) });
    } else {
      punch(HARU, d, 'in', 8, 55);
      punch(HARU, d, 'out', 17, 35, { br: 60 });
    }
    // 職員 夏男
    if (i === 0) {
      // 退勤なし
      punch(NATSU, d, 'in', 9, 10, { source: 'personal' });
    } else if (i === 4) {
      // 端末の時計が 15 分進んでいる
      punch(NATSU, d, 'in', 9, 15, { source: 'personal', lag: -15 });
      punch(NATSU, d, 'out', 18, 15, { br: 60, source: 'personal', lag: -15 });
    } else if (i === 6) {
      // 電波が無くて 50 分あとに届いた
      punch(NATSU, d, 'in', 9, 0, { source: 'personal', lag: 50 });
      punch(NATSU, d, 'out', 17, 0, { br: 60, source: 'personal' });
    } else {
      punch(NATSU, d, 'in', 9, 0);
      punch(NATSU, d, 'out', 17, 30, { br: 60 });
    }
    // 職員 秋子（火・木だけ）
    if (d.getDay() === 2 || d.getDay() === 4) {
      punch(AKI, d, 'in', 9, 30);
      punch(AKI, d, 'out', 13, 30, { br: 0 });
    }
  });

  // 今日（時刻は固定。朝早くに立ち上げると、まだ来ていない時刻の記録になる）
  const natsuIn = punch(NATSU, today, 'in', 8, 55, { source: 'personal' });
  presence.push({
    id: NATSU.id,
    data: {
      staffId: NATSU.id, staffName: NATSU.name, state: 'working', workDate: ymd(today),
      inAt: at(today, 8, 55), breakStartAt: null, outAt: null, sessionKey: natsuIn,
      lastRefKind: 'punch', lastRefId: natsuIn,
      updatedAt: at(today, 8, 55), updatedByStaffId: NATSU.id, updatedByStaffName: NATSU.name,
    },
  });
  const akiIn = punch(AKI, today, 'in', 8, 30);
  const akiOut = punch(AKI, today, 'out', 12, 0, { br: 0 });
  presence.push({
    id: AKI.id,
    data: {
      staffId: AKI.id, staffName: AKI.name, state: 'done', workDate: ymd(today),
      inAt: at(today, 8, 30), breakStartAt: null, outAt: at(today, 12, 0), sessionKey: akiIn,
      lastRefKind: 'punch', lastRefId: akiOut,
      updatedAt: at(today, 12, 0), updatedByStaffId: AKI.id, updatedByStaffName: AKI.name,
    },
  });
  return { punches, edits, presence };
}
