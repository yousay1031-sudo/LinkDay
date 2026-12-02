import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/clock_time.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// その日のお迎えの時刻（2026-12-02）
///
/// - 予定 1 件ごとに時刻（空でもよい）
/// - 最初の値: この予定で入れた値 → 前の週の同じ曜日の値（5 週まで）→ 未設定
/// - 同じ学校・同じ学年の児童にまとめて入れる。手で入れてある児童は上書きしない
final _wed = DateTime(2026, 12, 2); // 水曜

DateTime _weeksBefore(int k) => DateTime(2026, 12, 2 - 7 * k);
DateTime _mondayOf(DateTime d) => DateTime(d.year, d.month, d.day - (d.weekday - 1));

Customer _child(String id, {String? school, String? grade, bool none = false}) => Customer(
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

ScheduleEntry _entry(DateTime d, String cid) =>
    _w.getAllEntriesForDate(d).firstWhere((e) => e.customerId == cid);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
  });
  tearDown(FakeBackend.detach);

  Future<List<Customer>> seed(List<Customer> cs, {int weeks = 0}) async {
    for (final c in cs) {
      await CustomerService.instance.addCustomer(c);
    }
    for (var k = weeks; k >= 0; k--) {
      await _w.getOrCreateSchedule(_mondayOf(_weeksBefore(k)), cs);
    }
    await _settle();
    return cs;
  }

  PickupTimeInfo timeOf(String cid, DateTime d) => _w.pickupTimeFor(cid, _entry(d, cid), d);

  test('時刻の形: "9:05" も読む。範囲の表示', () {
    expect(ClockTime.toMinutes('9:05'), 545);
    expect(ClockTime.normalize('9:05'), '09:05');
    expect(ClockTime.toMinutes('25:00'), isNull);
    expect(ClockTime.range([880, 900, 885]), '14:40〜15:00');
    expect(ClockTime.range([880]), '14:40');
  });

  test('入れた時刻は予定に残る（保存の形: pickupTime と入れ方）。項目の無い古い予定は未設定', () async {
    await seed([_child('c1')]);
    expect(timeOf('c1', _wed), PickupTimeInfo.unset);
    await _w.setPickupTime(_wed, 'c1', '14:40');
    await _settle();
    expect(timeOf('c1', _wed).time, '14:40');
    expect(timeOf('c1', _wed).origin, PickupTimeOrigin.entry);
    final d = (await FacilityContext.instance
            .col(FsPaths.scheduleEntries)
            .doc(WeeklyScheduleService.entryDocId(_wed, 'c1'))
            .get())
        .data()!;
    expect(d['pickupTime'], '14:40');
    expect(d['pickupTimeSource'], PickupTimeSource.manual);
    expect(d['updatedByStaffName'], isNotNull);
  });

  test('前の週の同じ曜日の時刻が最初から入る（5 週までさかのぼる。6 週前は使わない）', () async {
    await seed([_child('c1'), _child('c2'), _child('c3')], weeks: 6);
    // c1: 1 週前の水曜 15:10、2 週前の水曜 14:00（近いほう）
    await _w.setPickupTime(_weeksBefore(1), 'c1', '15:10');
    await _w.setPickupTime(_weeksBefore(2), 'c1', '14:00');
    // c2: 5 週前の水曜だけ
    await _w.setPickupTime(_weeksBefore(5), 'c2', '13:30');
    // c3: 6 週前の水曜だけ（さかのぼる範囲の外）と、前の週の木曜（曜日が違う）
    await _w.setPickupTime(_weeksBefore(6), 'c3', '13:00');
    await _w.setPickupTime(DateTime(2026, 11, 26), 'c3', '16:00');
    await _settle();
    expect(timeOf('c1', _wed).label, '15:10（前の週から）');
    expect(timeOf('c2', _wed).time, '13:30');
    expect(timeOf('c2', _wed).weeksBack, 5);
    expect(timeOf('c3', _wed), PickupTimeInfo.unset);
    // この予定で入れた値が先
    await _w.setPickupTime(_wed, 'c1', '14:20');
    await _settle();
    expect(timeOf('c1', _wed).origin, PickupTimeOrigin.entry);
    expect(timeOf('c1', _wed).time, '14:20');
  });

  test('「時刻を消す」と、前の週の値も引き継がず未設定になる', () async {
    await seed([_child('c1')], weeks: 1);
    await _w.setPickupTime(_weeksBefore(1), 'c1', '15:10');
    await _settle();
    expect(timeOf('c1', _wed).time, '15:10');
    await _w.setPickupTime(_wed, 'c1', null);
    await _settle();
    expect(timeOf('c1', _wed), PickupTimeInfo.unset);
    expect(_entry(_wed, 'c1').pickupTimeSource, PickupTimeSource.cleared);
  });

  test('同じ学校・学年への一括入力は、手で入れた児童を上書きしない', () async {
    final cs = await seed([
      _child('a1', school: '第五中学校', grade: '中2'),
      _child('a2', school: '第五中学校', grade: '中2'),
      _child('a3', school: '第五中学校 ', grade: '中2'), // 前後の空白は同じ学校
      _child('a4', school: '第五中学校', grade: '中2'), // 手で入れてある
      _child('a5', school: '第五中学校', grade: '中2', none: true), // お迎えなし
      _child('b1', school: '第五中学校', grade: '中3'), // 学年が違う
      _child('b2', school: '第一小学校', grade: '中2'), // 学校が違う
      _child('a6', school: '第五中学校', grade: '中2'), // お休み
    ], weeks: 1);
    await _w.setPickupTime(_wed, 'a4', '15:00');
    await _w.setUse(_wed, cs.last, use: false);
    // a2 は前の週の値を引き継いでいる（手では入れていない）→ 上書きしてよい
    await _w.setPickupTime(_weeksBefore(1), 'a2', '13:00');
    await _settle();
    final g = _w.groupTimeTargets(_wed, cs[0],
        customerOf: CustomerService.instance.getCustomerById);
    expect(g.targets.map((c) => c.id), ['a2', 'a3']);
    expect(g.byHand.map((c) => c.id), ['a4']);

    await _w.setPickupTime(_wed, 'a1', '14:40');
    await _w.setPickupTimes(_wed, {for (final c in g.targets) c.id: '14:40'},
        source: PickupTimeSource.group);
    await _settle();
    expect([for (final id in ['a1', 'a2', 'a3', 'a4']) timeOf(id, _wed).time],
        ['14:40', '14:40', '14:40', '15:00']);
    expect(_entry(_wed, 'a2').pickupTimeSource, PickupTimeSource.group);
    expect(timeOf('b1', _wed), PickupTimeInfo.unset);

    // まとめて入れた値は、次のまとめての入力で変えてよい（手で入れた値ではない）
    final g2 = _w.groupTimeTargets(_wed, cs[1],
        customerOf: CustomerService.instance.getCustomerById);
    expect(g2.byHand.map((c) => c.id), ['a1', 'a4'], reason: 'a1 は手で入れた');
    expect(g2.targets.map((c) => c.id), ['a3']);
  });

  test('学校か学年が無い児童は、まとめて入れる対象を作らない', () async {
    final cs = await seed([_child('x1', school: '第五中学校'), _child('x2', school: '第五中学校')]);
    expect(_w.groupTimeTargets(_wed, cs[0],
            customerOf: CustomerService.instance.getCustomerById).isEmpty,
        isTrue);
  });

  test('「お迎えなし」かどうかは時刻の値を変えない（画面で出さないだけ）', () async {
    await seed([_child('c1')]);
    await _w.setPickupTime(_wed, 'c1', '14:40');
    await _w.setPickup(_wed, 'c1', const PickupChoice.none());
    await _settle();
    expect(_entry(_wed, 'c1').noPickup, isTrue);
    expect(timeOf('c1', _wed).time, '14:40');
  });
}
