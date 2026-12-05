import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/school_timetable.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/timetable_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 時間割の入力（段2 の 2。2026-12-05）
final _mon = DateTime(2026, 12, 7);
final _tue = DateTime(2026, 12, 8);
final _nextMon = DateTime(2026, 12, 14);

Customer _kid(String id, {String? school = '架空第一小学校', String? grade = '小3', bool none = false}) =>
    Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5],
      transportLocations: ['$id の家'],
      school: school,
      grade: grade,
      usualNoPickup: none,
    );

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 30));

WeeklyScheduleService get _w => WeeklyScheduleService.instance;
TimetableService get _t => TimetableService.instance;

ScheduleEntry _entry(DateTime d, String id) =>
    _w.getAllEntriesForDate(d).firstWhere((e) => e.customerId == id);

const _k3 = TimetableRowKey('架空第一小学校', '小3');

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
  });
  tearDown(FakeBackend.detach);

  Future<void> seed(List<Customer> kids, {String t5 = '14:25'}) async {
    for (final c in kids) {
      await CustomerService.instance.addCustomer(c);
    }
    final s = await SchoolService.instance.ensure('架空第一小学校');
    await SchoolService.instance.save(s.copyWith(bands: [
      s.bands.first.withTime('t5', t5).withTime('t6', '15:20'),
      const GradeBand(id: 'b2', name: '低学年', grades: ['小1', '小2'], times: {'t5': '14:00'}),
    ]));
    await _settle();
  }

  test('型を選んで保存すると、その学校・学年の全員にお迎えの時刻（下校 + 10 分）が入る', () async {
    await seed([_kid('a'), _kid('b'), _kid('c', grade: '小1'), _kid('d', school: '架空中学校', grade: '中1')]);
    final week = await _t.load(_mon);
    expect([for (final r in week.rows) '${r.key.school} ${r.key.grade}'],
        ['架空中学校 中1', '架空第一小学校 小1', '架空第一小学校 小3']);
    final row = week.rows.firstWhere((r) => r.key == _k3);
    expect([for (final c in row.kids[1]!) c.id], ['a', 'b']);
    final r = await _t.save(week, {
      (_k3, 1): const DayChoice.type('t5', '5時間'),
      (_k3, 2): const DayChoice.type('t6', '6時間'),
      (const TimetableRowKey('架空第一小学校', '小1'), 1): const DayChoice.type('t5', '5時間'),
    });
    await _settle();
    expect(r.applied, {'a', 'b', 'c'});
    expect(r.byHand, isEmpty);
    for (final id in ['a', 'b']) {
      expect(_entry(_mon, id).pickupTime, '14:35');
      expect(_entry(_mon, id).pickupTimeSource, PickupTimeSource.school);
      expect(_entry(_tue, id).pickupTime, '15:30');
    }
    expect(_entry(_mon, 'c').pickupTime, '14:10', reason: '小1 は低学年のまとまり');
    expect(_entry(_mon, 'd').pickupTime, isNull, reason: 'ほかの学校は変えない');
    // 学校ごとの「迎えに行くまで」と、全体の設定
    await SettingsService.instance.updatePickupAfterDismissal(15);
    final s = SchoolService.instance.byName('架空第一小学校')!;
    expect(s.pickupTimeOf('小3', 't5', SchoolService.instance.globalOffset), '14:40');
    // 選んだものは 1 マス 1 文書
    final d = (await FacilityContext.instance
            .col(FsPaths.schoolDayChoices)
            .doc(TimetableService.docId(_mon, _k3))
            .get())
        .data()!;
    expect(d['kind'], 'type');
    expect(d['typeId'], 't5');
    expect(d['school'], '架空第一小学校');
    expect(d['grade'], '小3');
    expect(d['updatedByStaffName'], FakeBackend.staffA.name);
  });

  test('手で入れた時刻（消したものも）は上書きしない。その人数を返す。まとめて入れた時刻は入れ直す', () async {
    await seed([_kid('a'), _kid('b'), _kid('c'), _kid('e')]);
    var week = await _t.load(_mon);
    await _w.setPickupTime(_mon, 'a', '13:00');
    await _w.setPickupTime(_mon, 'b', null);
    await _w.setPickupTimes(_mon, {'c': '16:00'}, source: PickupTimeSource.group);
    await _settle();
    week = await _t.load(_mon);
    final r = await _t.save(week, {(_k3, 1): const DayChoice.type('t5', '5時間')});
    await _settle();
    expect(r.byHand, {'a', 'b'});
    expect(r.applied, {'c', 'e'});
    expect(_entry(_mon, 'a').pickupTime, '13:00');
    expect(_entry(_mon, 'b').pickupTime, isNull);
    expect(_entry(_mon, 'b').pickupTimeSource, PickupTimeSource.cleared);
    expect(_entry(_mon, 'c').pickupTime, '14:35');
  });

  test('お迎えなし → 型に戻すと、お迎えなしも戻る。次の日のお迎え先には引き継がない', () async {
    await seed([_kid('a'), _kid('z', none: true)]);
    var week = await _t.load(_mon);
    await _t.save(week, {(_k3, 1): const DayChoice.none()});
    await _settle();
    expect(_entry(_mon, 'a').noPickup, isTrue);
    expect(_entry(_mon, 'a').pickupTimeSource, PickupTimeSource.schoolNone);
    final a = CustomerService.instance.getCustomerById('a')!;
    expect(_w.pickupFor(a, _entry(_tue, 'a'), _tue), PickupChoice.first);
    week = await _t.load(_mon);
    await _t.save(week, {(_k3, 1): const DayChoice.time('15:05')});
    await _settle();
    expect(_entry(_mon, 'a').noPickup, isFalse);
    expect(_entry(_mon, 'a').pickupTime, '15:05');
    // ふだんから「お迎えなし」の児童には時刻を入れない
    expect(_entry(_mon, 'z').pickupTime, isNull);
  });

  test('前の週の同じ曜日に選んだ型が、次の週の最初の値になる（保存はまだしない）', () async {
    await seed([_kid('a')]);
    final w1 = await _t.load(_mon);
    await _t.save(w1, {
      (_k3, 1): const DayChoice.type('t5', '5時間'),
      (_k3, 3): const DayChoice.none(),
    });
    final w2 = await _t.load(_nextMon);
    expect(w2.initialOf(_k3, 1), (const DayChoice.type('t5', '5時間'), true));
    expect(w2.initialOf(_k3, 3), (const DayChoice.none(), true));
    expect(w2.initialOf(_k3, 2), (const DayChoice.unset(), false));
    expect(_entry(_nextMon, 'a').pickupTimeSource, isNull, reason: '保存するまで予定は変えない');
    // この週に保存すると、この週の値が勝つ
    await _t.save(w2, {(_k3, 1): const DayChoice.type('t6', '6時間')});
    final again = await _t.load(_nextMon);
    expect(again.initialOf(_k3, 1), (const DayChoice.type('t6', '6時間'), false));
  });

  test('表の時刻を直すと、今日より先の、時間割の入力で入れた予定だけが直る（手で入れた時刻と今日は直さない）',
      () async {
    await seed([_kid('a'), _kid('b')]);
    final w1 = await _t.load(_mon);
    await _t.save(w1, {
      (_k3, 1): const DayChoice.type('t5', '5時間'),
      (_k3, 2): const DayChoice.type('t5', '5時間'),
      (_k3, 3): const DayChoice.type('t6', '6時間'),
    });
    await _settle();
    await _w.setPickupTime(_tue, 'b', '13:00');
    await _settle();
    final s = SchoolService.instance.byName('架空第一小学校')!;
    await SchoolService.instance.save(s.copyWith(bands: [
      s.bands.first.withTime('t5', '14:50'),
      s.bands[1],
    ]));
    // 今日 = 月曜（月曜は直さない。火・水が先の日）
    final list = await _t.futureTypeChoices(today: _mon, schoolName: '架空第一小学校');
    expect({for (final (d, _, _) in list) d}, {_tue, DateTime(2026, 12, 9)});
    final r = await _t.reapplyFuture(today: _mon, schoolName: '架空第一小学校');
    await _settle();
    expect(_entry(_mon, 'a').pickupTime, '14:35', reason: '今日は直さない');
    expect(_entry(_tue, 'a').pickupTime, '15:00');
    expect(_entry(_tue, 'b').pickupTime, '13:00', reason: '手で入れた時刻は直さない');
    expect(r.byHand, {'b'});
    expect(_entry(DateTime(2026, 12, 9), 'a').pickupTime, '15:30', reason: '6時間は変えていない');
  });

  test('学校か学年が入っていない児童は、行に入れず「未設定の児童」に出る。お休みは数えない', () async {
    await seed([_kid('a'), _kid('n1', school: null), _kid('n2', grade: null), _kid('n3', school: '  ')]);
    await _w.getOrCreateSchedule(_mon, CustomerService.instance.getAllCustomers());
    await _w.setUse(_mon, CustomerService.instance.getCustomerById('a')!, use: false);
    final week = await _t.load(_mon);
    expect([for (final c in week.unsetChildren) c.id], ['n1', 'n2', 'n3']);
    final row = week.rows.single;
    expect(row.kids[1], isNull, reason: '月曜はお休み');
    expect([for (final c in row.kids[2]!) c.id], ['a']);
  });

  test('下校時刻が空の型・未登録の学校は、時刻を入れずに知らせる', () async {
    await seed([_kid('a'), _kid('m', school: '未登録の架空小学校')]);
    final week = await _t.load(_mon);
    final r = await _t.save(week, {
      (_k3, 1): const DayChoice.type('t4', '4時間'),
      (const TimetableRowKey('未登録の架空小学校', '小3'), 1): const DayChoice.type('t5', '5時間'),
    });
    expect(r.noTime.length, 2);
    expect(r.applied, isEmpty);
    expect(_entry(_mon, 'a').pickupTime, isNull);
    expect(SchoolTimetable.normalizeName('未登録の架空小学校'), isNotEmpty);
  });

  test('行の印は FNV-1a 32 ビット（ブラウザでも同じ値。ダミーデータの作成と同じ）', () {
    expect(const TimetableRowKey('a', 'b').id, '294c7dd6');
    expect(const TimetableRowKey('検証第一小学校', '小3').id, '4c8e1313');
  });
}
