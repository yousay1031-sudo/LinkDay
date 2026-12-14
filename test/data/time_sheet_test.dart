import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/jp_holidays.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/time_punch.dart';
import 'package:linkday_app/services/time_sheet_pdf_service.dart';

/// 出勤簿（2026-12-14 段A1・A2）: 月の出勤簿の組み立て・今日の状態・祝日（保存先を使わない）
void main() {
  const me = 's-a';
  DateTime t(int d, int h, int m) => DateTime(2026, 12, d, h, m);
  var n = 0;
  TimePunch p(int d, PunchKind k, int h, int m,
          {int? br, String? id, String? voids, int lagMin = 0, bool pending = false,
          String staff = me, String? workDate}) =>
      TimePunch(
        id: id ?? 'p${n++}',
        staffId: staff,
        staffName: '職員 冬子',
        workDate: workDate ?? '2026-12-${d.toString().padLeft(2, '0')}',
        kind: k,
        deviceAt: t(d, h, m),
        serverAt: pending ? null : t(d, h, m).add(Duration(minutes: lagMin)),
        breakMinutes: br,
        voidsPunchId: voids,
      );
  TimePunchEdit e(String id, int d, EditAction a,
          {PunchKind? kind, DateTime? at, String? target, String? targetKind, int? br,
          LeaveKind? leave, String role = TimePunchEdit.roleSelf, DateTime? created}) =>
      TimePunchEdit(
        id: id,
        staffId: me,
        staffName: '職員 冬子',
        workDate: '2026-12-${d.toString().padLeft(2, '0')}',
        action: a,
        punchKind: kind,
        at: at,
        targetId: target,
        targetKind: targetKind,
        breakMinutes: br,
        leaveKind: leave,
        after: leave?.label ?? '',
        reason: '架空の理由',
        byRole: role,
        byStaffName: '職員 冬子',
        createdAt: created ?? t(20, 9, 0),
      );

  TimeSheetMonth build(List<TimePunch> ps, {List<TimePunchEdit> es = const [], DateTime? now}) =>
      TimeSheetMonth.build(
        staffId: me,
        staffName: '職員 冬子',
        year: 2026,
        month: 12,
        punches: ps,
        edits: es,
        holidays: jpHolidays,
        now: now ?? t(20, 12, 0),
        noOutHours: 16,
        skewMinutes: 10,
      );
  TimeSheetDay day(TimeSheetMonth m, int d) => m.days[d - 1];

  test('分で入れる形: 出勤 → 退勤（休憩の分つき）。働いた時間 = 退勤 − 出勤 − 休憩', () {
    final m = build([p(1, PunchKind.clockIn, 8, 58), p(1, PunchKind.clockOut, 17, 30, br: 60)]);
    final s = day(m, 1).sessions.single;
    expect(s.breakMinutes, 60);
    expect(s.workedMinutes, 8 * 60 + 32 - 60);
    expect(m.days.length, 31);
    expect(m.totals.workDays, 1);
    expect(minutesLabel(m.totals.workedMinutes), '7:32');
    expect(minutesLabel(m.totals.breakMinutes), '1:00');
  });

  test('押して記録する形: 休憩を何回でも。退勤のときに休憩中なら、そこで休憩を終える', () {
    final m = build([
      p(2, PunchKind.clockIn, 9, 0),
      p(2, PunchKind.breakStart, 12, 0),
      p(2, PunchKind.breakEnd, 12, 45),
      p(2, PunchKind.breakStart, 15, 0),
      p(2, PunchKind.clockOut, 15, 10),
    ]);
    final s = day(m, 2).sessions.single;
    expect(s.breakMinutes, 45 + 10);
    expect(s.workedMinutes, 6 * 60 + 10 - 55);
  });

  test('1 日に 2 回出勤: 勤務が 2 つ。印刷ではその日の下に行を足す', () {
    final m = build([
      p(3, PunchKind.clockIn, 8, 0),
      p(3, PunchKind.clockOut, 11, 0, br: 0),
      p(3, PunchKind.clockIn, 14, 0),
      p(3, PunchKind.clockOut, 18, 0, br: 0),
    ]);
    expect(day(m, 3).sessions.length, 2);
    expect(m.totals.workDays, 1);
    expect(m.totals.workedMinutes, 7 * 60);
    final rows = TimeSheetPrintData.rowsOf(m).where((r) => r.dayKey == '2026-12-03').toList();
    expect([for (final r in rows) r.cells.take(7).toList()], [
      ['12/3', '木', '', '8:00', '11:00', '0:00', '3:00'],
      ['', '', '', '14:00', '18:00', '0:00', '4:00'],
    ]);
    expect(rows[1].extra, isTrue);
  });

  test('日をまたぐ勤務: 退勤は出勤の日に入り、印刷は「翌」を付ける', () {
    final m = build([
      p(4, PunchKind.clockIn, 20, 0),
      TimePunch(id: 'o', staffId: me, staffName: '', workDate: '2026-12-04',
          kind: PunchKind.clockOut, deviceAt: t(5, 2, 0), serverAt: t(5, 2, 0), breakMinutes: 30),
    ]);
    final s = day(m, 4).sessions.single;
    expect(s.workedMinutes, 6 * 60 - 30);
    expect(TimeSheetPrintData.outLabel(s), '翌 2:00');
    expect(day(m, 5).sessions, isEmpty);
  });

  test('退勤なし: 決めた時間がたつと「退勤なし」。たつ前は勤務中', () {
    final ps = [p(10, PunchKind.clockIn, 9, 0)];
    final later = build(ps, now: t(11, 1, 0));
    expect(day(later, 10).sessions.single.noOut, isTrue);
    expect(later.totals.noOutCount, 1);
    expect(TimeSheetPrintData.outLabel(day(later, 10).sessions.single), '（退勤なし）');
    final soon = build(ps, now: t(10, 20, 0));
    expect(day(soon, 10).sessions.single.ongoing, isTrue);
    expect(day(soon, 10).sessions.single.noOut, isFalse);
    expect(TimeSheetPrintData.outLabel(day(soon, 10).sessions.single), '（勤務中）');
  });

  test('押した直後の取り消し・直しで無効にした記録は数えない', () {
    final m = build([
      p(7, PunchKind.clockIn, 9, 0, id: 'wrong'),
      p(7, PunchKind.cancel, 9, 0, voids: 'wrong'),
      p(7, PunchKind.clockIn, 9, 5, id: 'in'),
      p(7, PunchKind.clockOut, 9, 30, id: 'oops', br: 0),
      p(7, PunchKind.clockOut, 17, 0, br: 60),
    ], es: [
      e('v1', 7, EditAction.voidPunch, target: 'oops', targetKind: 'punch'),
    ]);
    final d = day(m, 7);
    expect(d.sessions.length, 1);
    expect(d.sessions.single.inAt, t(7, 9, 5));
    expect(d.sessions.single.outAt, t(7, 17, 0));
    expect(d.events.map((x) => x.id), isNot(contains('wrong')));
    expect(d.events.map((x) => x.id), isNot(contains('oops')));
    expect(d.editCount, 1);
  });

  test('直し: 押し忘れを足す・休憩の分を直す・休み（最後のものが有効）。本人が直した印', () {
    final m = build([
      p(8, PunchKind.clockIn, 9, 0, id: 'in8'),
    ], es: [
      e('a1', 8, EditAction.addPunch, kind: PunchKind.clockOut, at: t(8, 18, 0)),
      e('b1', 8, EditAction.setBreak, target: 'in8', targetKind: 'punch', br: 30, created: t(20, 9, 1)),
      e('b2', 8, EditAction.setBreak, target: 'in8', targetKind: 'punch', br: 45, created: t(20, 9, 2),
          role: TimePunchEdit.roleAdmin),
      e('l1', 9, EditAction.setLeave, leave: LeaveKind.off, created: t(20, 9, 3)),
      e('l2', 9, EditAction.setLeave, leave: LeaveKind.paid, created: t(20, 9, 4)),
      e('l3', 11, EditAction.setLeave, leave: LeaveKind.off, created: t(20, 9, 5)),
      e('l4', 11, EditAction.setLeave, leave: LeaveKind.none, created: t(20, 9, 6),
          role: TimePunchEdit.roleAdmin),
    ]);
    final s = day(m, 8).sessions.single;
    expect(s.outAt, t(8, 18, 0));
    expect(s.hasAdded, isTrue);
    expect(s.breakMinutes, 45);
    expect(s.breakEdited, isTrue);
    expect(s.workedMinutes, 9 * 60 - 45);
    expect(day(m, 8).selfEdited, isTrue);
    expect(day(m, 9).leave, LeaveKind.paid);
    expect(day(m, 11).leave, isNull);
    expect(m.totals.paidDays, 1);
    expect(m.totals.offDays, 0);
    expect(m.totals.editCount, 7);
    expect(m.totals.selfEditCount, 5);
    // 直しで足した記録も、直しで無効にできる
    final m2 = build([p(8, PunchKind.clockIn, 9, 0)], es: [
      e('a1', 8, EditAction.addPunch, kind: PunchKind.clockOut, at: t(8, 18, 0)),
      e('v', 8, EditAction.voidPunch, target: 'a1', targetKind: 'edit'),
    ], now: t(20, 0, 0));
    expect(day(m2, 8).sessions.single.outAt, isNull);
    expect(day(m2, 8).sessions.single.noOut, isTrue);
  });

  test('出勤の押し忘れ（退勤だけ）: 出勤なしの勤務として出す', () {
    final m = build([p(14, PunchKind.clockOut, 17, 0, br: 60)]);
    final s = day(m, 14).sessions.single;
    expect(s.inAt, isNull);
    expect(s.workedMinutes, isNull);
    final row = TimeSheetPrintData.rowsOf(m).firstWhere((r) => r.dayKey == '2026-12-14');
    expect(row.cells[7], contains('出勤なし'));
  });

  test('時刻のずれ: 受け取りが目安以上あと → あとで送った。押した時刻が先 → 時計がずれている。未送信', () {
    final m = build([
      p(15, PunchKind.clockIn, 9, 0, lagMin: 45),
      p(15, PunchKind.clockOut, 17, 0, br: 60, lagMin: 1),
      p(16, PunchKind.clockIn, 9, 0, lagMin: -12),
      p(16, PunchKind.clockOut, 17, 0, br: 60),
      p(17, PunchKind.clockIn, 9, 0, pending: true),
    ], now: t(17, 12, 0));
    expect(day(m, 15).sessions.single.lateSent, isTrue);
    expect(day(m, 15).sessions.single.clockSkew, isFalse);
    expect(day(m, 16).sessions.single.clockSkew, isTrue);
    expect(day(m, 16).sessions.single.lateSent, isFalse);
    expect(day(m, 17).sessions.single.pending, isTrue);
    final rows = TimeSheetPrintData.rowsOf(m);
    String marks(String k) => rows.firstWhere((r) => r.dayKey == k).cells[7];
    expect(marks('2026-12-15'), 'あとで送った');
    expect(marks('2026-12-16'), '時計がずれている');
    expect(marks('2026-12-17'), '未送信');
  });

  test('ほかの職員・ほかの月の記録は入れない', () {
    final m = build([
      p(1, PunchKind.clockIn, 9, 0, staff: 's-b'),
      p(1, PunchKind.clockIn, 9, 0, workDate: '2026-11-30'),
    ]);
    expect(m.days.every((d) => d.sessions.isEmpty), isTrue);
  });

  test('祝日: 曜日の欄に「祝」。印刷の並び・合計・直しの記録の一覧', () {
    final m = build([
      p(1, PunchKind.clockIn, 9, 0),
      p(1, PunchKind.clockOut, 18, 0, br: 60),
    ], es: [
      e('l1', 2, EditAction.setLeave, leave: LeaveKind.off),
    ]);
    final noHoliday = TimeSheetMonth.build(
        staffId: me, staffName: '職員 冬子', year: 2026, month: 11, punches: const [],
        edits: const [], holidays: jpHolidays, now: t(20, 0, 0), noOutHours: 16, skewMinutes: 10);
    final d23 = noHoliday.days[22];
    expect(d23.holidayName, '勤労感謝の日');
    final row = TimeSheetPrintData.rowsOf(noHoliday)[22];
    expect(row.cells[1], '月・祝');
    expect(row.holiday, isTrue);
    final pd = TimeSheetPrintData.from(m, facilityName: ' 架空の事業所 ');
    expect(TimeSheetPrintData.headers, ['日付', '曜日', '休み', '出勤', '退勤', '休憩', '働いた時間', '印']);
    expect(pd.title, '出勤簿　2026年12月');
    expect(pd.rows.first.cells, ['12/1', '火', '', '9:00', '18:00', '1:00', '8:00', '']);
    expect(pd.rows[1].cells, ['12/2', '水', '休み', '', '', '', '', '直した1回・本人が直した']);
    expect(pd.totals, ['出勤日数　1日', '働いた時間　8:00', '休憩　1:00', '休み　1日', '有休　0日']);
    expect(pd.editRows.single, [
      '12/2',
      '休み・有休：休み',
      '架空の理由',
      '職員 冬子（本人）',
      '12/20 9:00',
    ]);
    expect(pd.lines, containsAllInOrder(['出勤簿　2026年12月', '氏名　職員 冬子', '事業所名　架空の事業所', '月の合計', '直しの記録']));
    // 本人の画面では「本人が直した」を出さない
    expect(TimeSheetPrintData.rowsOf(m, forAdmin: false)[1].cells[7], '直した1回');
  });

  group('今日の状態', () {
    const off = StaffPresence(staffId: me, staffName: '職員 冬子', state: PresenceState.off);
    test('押せる内容: 未出勤 → 出勤だけ。出勤中 → 退勤（押す形なら休憩も）。休憩中 → 戻るだけ', () {
      final now = t(14, 9, 0);
      expect(off.actions(now, noOutHours: 16, pressBreaks: true), [PunchKind.clockIn]);
      final w = off.after(PunchKind.clockIn, now, 'p1', '2026-12-14');
      expect(w.state, PresenceState.working);
      expect(w.sessionKey, 'p1');
      expect(w.actions(now, noOutHours: 16, pressBreaks: false), [PunchKind.clockOut]);
      expect(w.actions(now, noOutHours: 16, pressBreaks: true),
          [PunchKind.clockOut, PunchKind.breakStart]);
      final b = w.after(PunchKind.breakStart, t(14, 12, 0), 'p2', '2026-12-14');
      expect(b.actions(now, noOutHours: 16, pressBreaks: true), [PunchKind.breakEnd]);
      final back = b.after(PunchKind.breakEnd, t(14, 12, 45), 'p3', '2026-12-14');
      expect(back.state, PresenceState.working);
      expect(back.breakStartAt, isNull);
      final done = back.after(PunchKind.clockOut, t(14, 17, 0), 'p4', '2026-12-14');
      expect(done.state, PresenceState.done);
      expect(done.inAt, now);
      // 退勤のあとはもう一度出勤できる
      expect(done.actions(t(14, 18, 0), noOutHours: 16, pressBreaks: false), [PunchKind.clockIn]);
    });

    test('前の日に退勤した人は未出勤。出勤から決めた時間がたっても退勤が無い人も未出勤（前回は退勤なし）', () {
      final done = off
          .after(PunchKind.clockIn, t(13, 9, 0), 'p1', '2026-12-13')
          .after(PunchKind.clockOut, t(13, 17, 0), 'p2', '2026-12-13');
      expect(done.effectiveState(t(13, 20, 0), noOutHours: 16), PresenceState.done);
      expect(done.effectiveState(t(14, 8, 0), noOutHours: 16), PresenceState.off);
      final w = off.after(PunchKind.clockIn, t(13, 20, 0), 'p1', '2026-12-13');
      // 夜の勤務: 次の日の朝はまだ出勤中
      expect(w.effectiveState(t(14, 6, 0), noOutHours: 16), PresenceState.working);
      expect(w.isStale(t(14, 12, 0), noOutHours: 16), isTrue);
      expect(w.effectiveState(t(14, 12, 0), noOutHours: 16), PresenceState.off);
    });
  });

  group('祝日', () {
    test('2026 年・2027 年の一覧（内閣府の発表と同じ日付・数）', () {
      expect(jpHolidays.keys.where((k) => k.startsWith('2026-')).length, 18);
      expect(jpHolidays.keys.where((k) => k.startsWith('2027-')).length, 17);
      expect(jpHolidays['2026-09-22'], '休日');
      expect(jpHolidays['2027-03-21'], '春分の日');
      expect(jpHolidays['2027-03-22'], '休日');
      expect(jpHolidays['2027-09-23'], '秋分の日');
      for (final k in jpHolidays.keys) {
        expect(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(k), isTrue, reason: k);
        expect(DateTime.tryParse(k), isNotNull, reason: k);
      }
    });

    test('事業所の足し外し（設定に残る）', () {
      final s = AppSettings.fromFirestore({
        'holidaysAdded': [
          {'date': '2026-12-29', 'name': '年末の休み'}
        ],
        'holidaysRemoved': ['2026-11-23'],
      });
      expect(s.holidays['2026-12-29'], '年末の休み');
      expect(s.holidays.containsKey('2026-11-23'), isFalse);
      expect(s.holidays['2026-11-03'], '文化の日');
      final back = AppSettings.fromFirestore(s.toFirestoreData());
      expect(back.holidaysAdded, {'2026-12-29': '年末の休み'});
      expect(back.holidaysRemoved, ['2026-11-23']);
    });

    test('出勤簿の設定の既定値と範囲（項目の無い設定は使わない・60 分・分で入れる・10 分・16 時間）', () {
      final s = AppSettings.fromFirestore(const {});
      expect(s.timeClockEnabled, isFalse);
      expect(s.defaultBreakMinutes, 60);
      expect(s.pressBreaks, isFalse);
      expect(s.clockSkewMinutes, 10);
      expect(s.noOutHours, 16);
      final c = AppSettings.fromFirestore(const {
        'defaultBreakMinutes': 999, 'breakInputMode': 'press', 'clockSkewMinutes': 0, 'noOutHours': 99,
      });
      expect(c.defaultBreakMinutes, 180);
      expect(c.pressBreaks, isTrue);
      expect(c.clockSkewMinutes, 1);
      expect(c.noOutHours, 24);
    });
  });
}
