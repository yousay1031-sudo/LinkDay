import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/shift.dart';

/// 事業所の暦とシフトの表の組み立て（2026-12-14 段B0・B1）
void main() {
  final kinds = AppSettings(shiftKinds: const [
    ShiftKind(code: 'c1', label: '研修', key: 'T', countsAsWork: true),
  ]).shiftKindMap;

  List<CalendarDay> jan({
    List<int> open = AppSettings.defaultOpenWeekdays,
    bool holidayClosed = false,
    Map<int, CalendarOverride> o = const {},
  }) =>
      buildCalendar(
        year: 2027,
        month: 1,
        openWeekdays: open,
        holidayClosed: holidayClosed,
        holidays: const {'2027-01-01': '元日', '2027-01-11': '成人の日'},
        overrides: o,
      );

  group('暦', () {
    test('ふだんの開所の曜日から下書き。祝日は名前を持つ（曜日のとおりに開所）', () {
      final c = jan();
      expect(c.length, 31);
      // 2027-01-01 は金曜・元日
      expect(c[0].date.weekday, DateTime.friday);
      expect(c[0].holidayName, '元日');
      expect(c[0].open, isTrue);
      // 1/3 は日曜（休業）、1/2 は土曜（開所）
      expect(c[2].open, isFalse);
      expect(c[1].open, isTrue);
      expect(c.where((d) => d.open).length, 31 - 5); // 日曜が 5 回
    });

    test('祝日は休業日にする設定: 祝日は休業。日ごとに開所に戻せる', () {
      final c = jan(holidayClosed: true);
      expect(c[0].open, isFalse);
      expect(c[10].open, isFalse); // 1/11 成人の日（月）
      final o = jan(holidayClosed: true, o: {11: const CalendarOverride(open: true)});
      expect(o[10].open, isTrue);
      expect(o[10].switched, isTrue);
    });

    test('日ごとの切り替え: 日曜に行事で開所・土曜を休業。行事の名前', () {
      final c = jan(o: {
        3: const CalendarOverride(open: true, event: '架空の新年会'),
        9: const CalendarOverride(open: false),
        20: const CalendarOverride(event: '架空の避難訓練'),
      });
      expect(c[2].open, isTrue);
      expect(c[2].event, '架空の新年会');
      expect(c[8].open, isFalse); // 1/9 土曜
      expect(c[19].open, isTrue);
      expect(c[19].event, '架空の避難訓練');
      expect(c[19].switched, isFalse);
    });

    test('ふだんの開所の曜日が無い日はどの曜日でも休業', () {
      expect(jan(open: const []).where((d) => d.open), isEmpty);
    });
  });

  group('マスと人数', () {
    final cal = jan();
    const m = ShiftMonth(year: 2027, month: 1, cells: {
      'a': {
        2: ShiftCell(kind: ShiftKind.off),
        4: ShiftCell(kind: 'c1'),
        5: ShiftCell(to: '15:00'),
      },
      'b': {
        2: ShiftCell(kind: ShiftKind.paid),
        3: ShiftCell(kind: ShiftKind.work, from: '9:00'),
        6: ShiftCell(kind: ShiftKind.wish),
      },
    });

    test('開所日の空のマスは出勤。休・有休・希望休は出勤しない。足した種類は設定のとおり。時刻だけは出勤', () {
      final n = workCounts(m, const ['a', 'b'], cal, kinds);
      expect(n[1], 2); // 空・空
      expect(n[2], 0); // 休・有休
      expect(n[3], 1); // 日曜（休業）に「出勤」の人だけ
      expect(n[4], 2); // 研修（数える）・空
      expect(n[5], 2); // 時刻だけ・空
      expect(n[6], 1); // 空・希望休
      expect(n[10], 0); // 日曜の空のマス
    });

    test('マスの表示と、出勤簿に並べる予定', () {
      expect(cellLabel(m.cell('a', 2), kinds), '休');
      expect(cellLabel(m.cell('a', 5), kinds), '〜15:00');
      expect(cellLabel(m.cell('b', 3), kinds), '出勤 9:00〜');
      expect(cellLabel(const ShiftCell(kind: 'gone'), kinds), '？');
      expect(planLabel(null, open: true, kinds: kinds), '出勤');
      expect(planLabel(null, open: false, kinds: kinds), '休業日');
      expect(planLabel(m.cell('a', 5), open: true, kinds: kinds), '出勤 〜15:00');
      expect(planLabel(m.cell('b', 2), open: true, kinds: kinds), '有休');
    });

    test('保存の形から読む（形の違うマス・日は捨てる）', () {
      final r = ShiftMonth.fromFirestore(2027, 1, {
        'cells': {
          'a': {
            '02': {'k': 'off'},
            '05': {'to': '15:00'},
            '07': {'from': 'x'},
            '40': {'k': 'off'},
            'zz': {'k': 'off'},
          },
          'b': 'x',
        },
      });
      expect(r.cells.keys, ['a']);
      expect(r.cells['a']!.keys.toList()..sort(), [2, 5]);
      expect(r.cell('a', 5), const ShiftCell(to: '15:00'));
    });

    test('時刻の形を整える', () {
      expect(normalizeHm('9:30'), '9:30');
      expect(normalizeHm(' 09：05 '), '9:05');
      expect(normalizeHm('9時'), isNull);
      expect(normalizeHm('25:61'), isNull);
    });
  });

  group('月をまたいだ写しと下書き', () {
    test('前の月の同じ曜日の並びから写す（5 回目が無ければ 4 回目）。休業日・入っているマスには写さない', () {
      // 前の月 2026-12: 12/3 は 1 回目の木曜、12/31 は 5 回目の木曜
      const prev = ShiftMonth(year: 2026, month: 12, cells: {
        'a': {
          3: ShiftCell(kind: ShiftKind.off), // 1 回目の木曜
          24: ShiftCell(kind: ShiftKind.paid), // 4 回目の木曜
          6: ShiftCell(kind: ShiftKind.wish), // 1 回目の日曜
          5: ShiftCell(kind: ShiftKind.off, to: '15:00'), // 1 回目の土曜
        },
      });
      const target = ShiftMonth(year: 2027, month: 1, cells: {
        'a': {2: ShiftCell(kind: 'c1')}, // 1/2 は入っている
      });
      final out = copyFromPrevious(
          previous: prev, target: target, targetCalendar: jan(), staffIds: const ['a', 'b']);
      // 2027-01-07 は 1 回目の木曜 → 12/3
      expect(out['a']![7], const ShiftCell(kind: ShiftKind.off));
      // 2027-01-28 は 4 回目の木曜 → 12/24
      expect(out['a']![28], const ShiftCell(kind: ShiftKind.paid));
      // 1/3（1 回目の日曜）は休業日なので写さない
      expect(out['a']!.containsKey(3), isFalse);
      // 1/2（1 回目の土曜）はもう入っている
      expect(out['a']!.containsKey(2), isFalse);
      expect(out.containsKey('b'), isFalse);
    });

    test('5 回目の曜日が前の月に無いときは 4 回目から', () {
      // 2027-01-29 は 5 回目の金曜。2026-12 の金曜は 4 回（4・11・18・25）
      const prev = ShiftMonth(year: 2026, month: 12, cells: {
        'a': {25: ShiftCell(kind: ShiftKind.off)},
      });
      final out = copyFromPrevious(
          previous: prev,
          target: const ShiftMonth(year: 2027, month: 1),
          targetCalendar: jan(),
          staffIds: const ['a']);
      expect(out['a']![29], const ShiftCell(kind: ShiftKind.off));
      expect(out['a']![22], const ShiftCell(kind: ShiftKind.off));
    });

    test('勤務日から下書き: 開所日で勤務日でない曜日に「休」。勤務日の登録が無い職員・入っているマスはそのまま', () {
      final out = draftFromWorkDays(
        target: const ShiftMonth(year: 2027, month: 1, cells: {
          'a': {1: ShiftCell(kind: ShiftKind.paid)},
        }),
        targetCalendar: jan(),
        workDays: const {'a': [1, 2, 3, 4], 'b': []},
      );
      // 金・土が休み（日曜は休業日）。1/1 は入っている
      expect(out['a']!.keys.toList()..sort(), [2, 8, 9, 15, 16, 22, 23, 29, 30]);
      expect(out['a']!.values.toSet(), {const ShiftCell(kind: ShiftKind.off)});
      expect(out.containsKey('b'), isFalse);
    });
  });

  group('設定', () {
    test('既定は使わない・月〜土・祝日は曜日のとおり・足した種類なし', () {
      final s = AppSettings.fromFirestore(const {});
      expect(s.shiftEnabled, isFalse);
      expect(s.openWeekdays, [1, 2, 3, 4, 5, 6]);
      expect(s.holidayClosed, isFalse);
      expect(s.shiftKinds, isEmpty);
      expect(s.shiftStaffOrder, isEmpty);
      expect(s.shiftKindMap.keys, ['off', 'paid', 'wish', 'work']);
    });

    test('保存と読み込みで同じ。最初からある種類の code は足した種類として読まない。曜日は 1〜7 だけ', () {
      final s = AppSettings(
        shiftEnabled: true,
        openWeekdays: const [7, 1, 1, 9],
        holidayClosed: true,
        shiftKinds: const [ShiftKind(code: 'c1', label: '研修', key: 't', countsAsWork: true)],
        shiftStaffOrder: const ['b', 'a'],
      );
      expect(s.openWeekdays, [1, 7]);
      final data = s.toFirestoreData();
      final r = AppSettings.fromFirestore({
        ...data,
        'shiftKinds': [
          ...data['shiftKinds'] as List,
          {'code': 'off', 'label': '偽物', 'key': 'Z', 'counts': true},
          {'code': 'c2', 'label': ' ', 'key': 'Q'},
        ],
      });
      expect(r.shiftEnabled, isTrue);
      expect(r.openWeekdays, [1, 7]);
      expect(r.holidayClosed, isTrue);
      expect(r.shiftKinds.single.label, '研修');
      expect(r.shiftKinds.single.key, 'T');
      expect(r.shiftKinds.single.countsAsWork, isTrue);
      expect(r.shiftKindMap['off']!.label, '休');
      expect(r.shiftStaffOrder, ['b', 'a']);
    });
  });
}
