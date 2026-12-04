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
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 次の便に回した児童: 車が出られる時刻と待ち時間を出す（2026-12-04）
///
/// 車 1 台（定員 2）・戻るまで 40 分・待たせてよい時間 15 分。14:00・14:05・14:10 の 3 人のうち、
/// 14:10 の児童は 2 便。車は 1 便で 14:00 に出るので、2 便に出られるのは 14:40（30 分待ち）
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(FakeBackend.detach);

  String keyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> ms(WidgetTester t, int n) async {
    for (var left = n; left > 0; left -= 16) {
      await t.pump(const Duration(milliseconds: 16));
    }
  }

  Customer child(String id) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5, 6, 7],
      transportLocations: ['$id の家']);

  Future<String> start(WidgetTester t, Size size, {bool drop = false}) async {
    final today = DateTime.now();
    final cs = [for (final id in ['a', 'b', 'c']) child(id)];
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await SettingsService.instance.updateVehicles(1, ['車両A'], [2]);
      await SettingsService.instance.updatePickupTrips(
          maxTripsPerVehicle: 2,
          vehicleTurnaroundMinutes: 40,
          maxWaitMinutes: 15,
          dropLongWaitTrips: drop);
      for (final c in cs) {
        await CustomerService.instance.addCustomer(c);
      }
      await WeeklyScheduleService.instance
          .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
      final w = WeeklyScheduleService.instance;
      await w.setPickupTime(today, 'a', '14:00');
      await w.setPickupTime(today, 'b', '14:05');
      await w.setPickupTime(today, 'c', '14:10');
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await ms(t, 900);
    await t.tap(find.byKey(const Key('transportAutoGroup_pickup')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await ms(t, 900);
    return keyOf(today);
  }

  String textOf(WidgetTester t, Finder f) => t
      .widgetList<Text>(find.descendant(of: f, matching: find.byType(Text)))
      .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
      .join(' ');

  for (final size in const [Size(390, 844), Size(1280, 900)]) {
    testWidgets('幅 ${size.width.toInt()}: 便と車の見出しに「出られるのは14:40ごろ」、児童と画面の上に待ち時間',
        (t) async {
      final dk = await start(t, size);
      final routes = TransportPlanService.instance.getPickupRoutes(dk);
      expect([for (final r in routes) '${r.trip}便 ${r.departureTime}: ${r.stops.map((s) => s.customerId).join(',')}'],
          ['1便 14:00: a,b', '2便 14:40: c']);
      final r2 = routes.last;
      // 1 便の車は遅れないので、出られる時刻を出さない
      expect(find.byKey(ValueKey('${routes.first.id}_departure')), findsNothing);
      expect(textOf(t, find.byKey(ValueKey('${r2.id}_departure'))), '出られるのは14:40ごろ');
      expect(textOf(t, find.byKey(ValueKey('${r2.id}_longWait'))), contains('待たせる 1名（最大30分）'));
      expect(t.widget<Text>(find.byKey(const ValueKey('transportTripDeparture_2'))).data,
          '出られるのは14:40ごろ');
      expect(find.byKey(const ValueKey('transportTripDeparture_1')), findsNothing);
      expect(textOf(t, find.byKey(ValueKey('${r2.id}_stop_0_wait'))), '30分待ち');
      expect(t.widget<Text>(find.byKey(const Key('transportLongWaitText'))).data,
          startsWith('お迎え：待たせる児童 1名（最大30分）'));
      expect(find.byKey(const Key('transportNotRiding')), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    });
  }

  testWidgets('設定で「待ち時間が長すぎる児童は乗せない」を選ぶと、乗れていない児童に出る', (t) async {
    final dk = await start(t, const Size(820, 1180), drop: true);
    final routes = TransportPlanService.instance.getPickupRoutes(dk);
    expect([for (final r in routes) '${r.trip}便: ${r.stops.map((s) => s.customerId).join(',')}'],
        ['1便: a,b']);
    expect(t.widget<Text>(find.byKey(const Key('transportNotRidingText'))).data,
        startsWith('お迎え：乗れていない児童 1名（架空 c）'));
    expect(find.byKey(const Key('transportLongWait')), findsNothing);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
  });

  test('出られる時刻は保存の形で往復する。項目の無い今までのルートは null', () {
    final r = TransportVehicleRoute(
        vehicleName: '車両A',
        vehicleIndex: 0,
        transportType: TransportType.pickup,
        dateKey: '2026-12-04',
        trip: 2,
        departureTime: '16:50');
    expect(TransportVehicleRoute.fromFirestore(r.toFirestoreData()).departureTime, '16:50');
    final old = {...r.toFirestoreData()}..remove('departureTime');
    expect(TransportVehicleRoute.fromFirestore(old).departureTime, isNull);
  });
}
