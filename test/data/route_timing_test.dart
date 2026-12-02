@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/screens/transport_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/pickup_plan.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 時刻と停留所の順番の食い違いを知らせる（2026-12-02。自動では並べ替えない）
void main() {
  TransportStop stop(String id, String? time, {int? durSec}) => TransportStop(
      customerId: id,
      customerName: '架空 $id',
      address: '$id の家',
      pickupTime: time,
      durationFromPrevSeconds: durSec);

  TransportVehicleRoute route(List<TransportStop> stops,
          {TransportType type = TransportType.pickup}) =>
      TransportVehicleRoute(
          vehicleName: '車両A',
          vehicleIndex: 0,
          transportType: type,
          dateKey: '2026-12-02',
          stops: stops);

  RouteTiming? timing(TransportVehicleRoute r, {bool travel = false}) =>
      PickupPlan.timing(r, timeOf: (s) => s.pickupTime, maxWaitMinutes: 15, useTravel: travel);

  group('地図のキーが無い端末（時刻の差だけ）', () {
    test('時刻の順で、幅が 15 分以内なら印なし。時刻の無い停留所は数えない', () {
      expect(timing(route([stop('a', '14:00'), stop('b', '14:10'), stop('u', null), stop('c', '14:15')])),
          isNull);
    });

    test('順番があとの児童の時刻が、15 分を超えて早い → 順番の食い違い', () {
      final r = timing(route([stop('a', '14:30'), stop('b', '14:10')]))!;
      expect(r.orderMismatch, isTrue);
      expect(r.badge, '時刻と順番が違う');
      // 少しの前後（15 分以内）は食い違いにしない
      expect(timing(route([stop('a', '14:10'), stop('b', '14:00')])), isNull);
    });

    test('最初の児童の時刻から最後の児童の時刻までが 15 分を超える → 待ち時間の超過', () {
      final r = timing(route([stop('a', '14:00'), stop('b', '14:20')]))!;
      expect(r.orderMismatch, isFalse);
      expect(r.waitTooLong, isTrue);
      expect(r.spanMinutes, 20);
      expect(r.badge, '待ち時間 20分');
      expect(r.note(15), contains('待たせてよい時間（15分）を超えます'));
    });

    test('お送りのルートは見ない', () {
      expect(timing(route([stop('a', '14:00'), stop('b', '16:00')], type: TransportType.dropoff)),
          isNull);
    });
  });

  group('地図のキーがある端末（道のりの所要時間を使う）', () {
    test('時刻の差は小さくても、道のりで着くのが 15 分を超えて遅れる → 順番の食い違い', () {
      final r = route([
        stop('a', '14:00'),
        stop('b', '14:05', durSec: 25 * 60), // 14:25 に着く（20 分の遅れ）
      ]);
      expect(timing(r), isNull, reason: '時刻の差だけなら 5 分');
      final t = timing(r, travel: true)!;
      expect(t.orderMismatch, isTrue);
      expect(t.travel, isTrue);
      expect(t.waitTooLong, isTrue, reason: '最初の児童から 25 分');
    });

    test('児童の時刻より前には迎えない（早く着いたら待つ）', () {
      final r = route([
        stop('a', '14:00'),
        stop('b', '14:10', durSec: 5 * 60), // 14:05 に着くが 14:10 まで待つ
      ]);
      expect(timing(r, travel: true), isNull);
    });

    test('所要時間がそろっていない（最適化していない）ときは、時刻の差だけで見る', () {
      final r = route([stop('a', '14:00'), stop('b', '14:05', durSec: 30 * 60), stop('c', '14:10')]);
      final t = timing(r, travel: true);
      expect(t, isNull);
    });
  });

  testWidgets('画面: 車の見出しに印と説明。並べ替えはしない', (t) async {
    SharedPreferences.setMockInitialValues({});
    final today = DateTime.now();
    final dk =
        '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
    final cs = [
      for (final id in ['a', 'b'])
        Customer(
            id: id,
            name: '架空 $id',
            nameKana: 'カクウ $id',
            regularDays: const [1, 2, 3, 4, 5, 6, 7],
            transportLocations: ['$id の家']),
    ];
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      for (final c in cs) {
        await CustomerService.instance.addCustomer(c);
      }
      await WeeklyScheduleService.instance
          .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
      await WeeklyScheduleService.instance.setPickupTime(today, 'a', '15:00');
      await WeeklyScheduleService.instance.setPickupTime(today, 'b', '14:00');
      await TransportPlanService.instance.saveRoute(TransportVehicleRoute(
          vehicleName: '車両A',
          vehicleIndex: 0,
          transportType: TransportType.pickup,
          dateKey: dk,
          stops: [stop('a', null), stop('b', null)]));
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    for (var i = 0; i < 60; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
    final r = TransportPlanService.instance.getPickupRoutes(dk).single;
    expect(find.byKey(ValueKey('${r.id}_timing')), findsOneWidget);
    expect(find.byKey(ValueKey('${r.id}_timingNote')), findsOneWidget);
    expect([for (final s in r.stops) s.customerId], ['a', 'b'], reason: '自動では並べ替えない');
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await FakeBackend.detach();
    });
  });
}
