@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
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

/// 送迎計画の画面から、時刻で便に分ける自動グループ分け（2026-12-02）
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

  for (final size in const [Size(390, 844), Size(1280, 900)]) {
    testWidgets('幅 ${size.width.toInt()}: 便に分けて保存し、乗れていない児童・時刻未設定を画面の上に出す',
        (t) async {
      final today = DateTime.now();
      final dk = keyOf(today);
      final cs = [for (final id in ['a', 'b', 'c', 'd', 'u']) child(id)];
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        // 車 1 台・定員 2・1 日 1 便: 4 人のうち 2 人は乗れない
        await SettingsService.instance.updateVehicles(1, ['車両A'], [2]);
        await SettingsService.instance.updatePickupTrips(maxTripsPerVehicle: 1);
        for (final c in cs) {
          await CustomerService.instance.addCustomer(c);
        }
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
        final w = WeeklyScheduleService.instance;
        await w.setPickupTime(today, 'a', '14:00');
        await w.setPickupTime(today, 'b', '14:05');
        await w.setPickupTime(today, 'c', '14:10');
        await w.setPickupTime(today, 'd', '14:15');
        // 前に作った 2 便のルート（今回の振り分けに無いので消える）
        await TransportPlanService.instance.saveRoute(TransportVehicleRoute(
            vehicleName: '車両A',
            vehicleIndex: 0,
            transportType: TransportType.pickup,
            dateKey: dk,
            trip: 2,
            stops: [TransportStop(customerId: 'd', customerName: '架空 d', address: 'd の家')]));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 900);
      expect(t.takeException(), isNull);
      expect(t.widget<Text>(find.byKey(const Key('transportUntimedCount'))).data,
          '時刻未設定 1 名（便の候補に入れず、空きのある便の車に入れます）');

      await t.tap(find.byKey(const Key('transportAutoGroup_pickup')));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await ms(t, 900);

      final routes = TransportPlanService.instance.getPickupRoutes(dk);
      expect([for (final r in routes) '${r.trip}便: ${r.stops.map((s) => s.customerId).join(',')}'],
          ['1便: a,b']);
      final docs = await t.runAsync(
          () async => (await FacilityContext.instance.col(FsPaths.transportRoutes).get()).docs);
      expect(docs!.map((d) => d.id), ['${dk}_pickup_0'], reason: '前の 2 便のルートは消した');
      // 乗れていない児童（定員を超えて詰め込まない）
      expect(t.widget<Text>(find.byKey(const Key('transportNotRidingText'))).data,
          startsWith('お迎え：乗れていない児童 3名（架空 c、架空 d、架空 u）'));
      expect(find.byKey(const Key('transportShortage')), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    });
  }

  testWidgets('時刻未設定の児童は空きのある車に入り、停留所に「時刻未設定」の印', (t) async {
    final today = DateTime.now();
    final dk = keyOf(today);
    final cs = [child('a'), child('u')];
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await SettingsService.instance.updateVehicles(1, ['車両A'], [4]);
      for (final c in cs) {
        await CustomerService.instance.addCustomer(c);
      }
      await WeeklyScheduleService.instance
          .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
      await WeeklyScheduleService.instance.setPickupTime(today, 'a', '14:00');
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await t.binding.setSurfaceSize(const Size(820, 1180));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await ms(t, 900);
    // ルートの無い日は大きいボタンから
    await t.tap(find.byKey(const Key('transportAutoGroup_pickup')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await ms(t, 900);
    final r = TransportPlanService.instance.getPickupRoutes(dk).single;
    expect([for (final s in r.stops) s.customerId], ['a', 'u']);
    expect(find.byKey(ValueKey('${r.id}_stop_1_untimed')), findsOneWidget);
    expect(find.byKey(ValueKey('${r.id}_stop_0_untimed')), findsNothing);
    expect(find.byKey(const Key('transportNotRiding')), findsNothing);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
  });
}
