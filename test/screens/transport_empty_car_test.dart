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

/// だれも乗っていない車は、名前と「0名」だけの 1 行（2026-12-04）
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

  TransportVehicleRoute route(int v, int trip, List<String> ids, String dk) => TransportVehicleRoute(
      vehicleName: '車両${String.fromCharCode(65 + v)}',
      vehicleIndex: v,
      transportType: TransportType.pickup,
      dateKey: dk,
      trip: trip,
      capacity: 4,
      stops: [
        for (final id in ids) TransportStop(customerId: id, customerName: '架空 $id', address: '$id の家')
      ]);

  for (final size in const [Size(390, 844), Size(820, 1180), Size(1280, 900)]) {
    testWidgets('幅 ${size.width.toInt()}: 0 名の車は 1 行。停留所の枠と最適化などのボタンは出さず、移す先には選べる',
        (t) async {
      final today = DateTime.now();
      final dk = keyOf(today);
      final cs = [child('a'), child('b')];
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        await SettingsService.instance.updateVehicles(2, ['車両A', '車両B'], [4, 4]);
        for (final c in cs) {
          await CustomerService.instance.addCustomer(c);
        }
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
        await TransportPlanService.instance
            .saveRoutes([route(0, 1, ['a', 'b'], dk), route(1, 1, [], dk)]);
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 900);
      expect(t.takeException(), isNull);

      final routes = TransportPlanService.instance.getPickupRoutes(dk);
      final a = routes.firstWhere((r) => r.vehicleIndex == 0);
      final b = routes.firstWhere((r) => r.vehicleIndex == 1);
      final row = find.byKey(ValueKey('${b.id}_empty'));
      await t.scrollUntilVisible(row, 200, scrollable: find.byType(Scrollable).last);
      await ms(t, 200);
      expect(find.descendant(of: row, matching: find.text('車両B')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('0名')), findsOneWidget);
      expect(t.getSize(row).height, lessThanOrEqualTo(64), reason: '1 行');
      expect(t.getRect(row).right, lessThanOrEqualTo(size.width));
      // 停留所の枠（事業所の行）・最適化などのボタン・見出しの印は出さない
      for (final f in [
        find.text('事業所'),
        find.byKey(const Key('transportFooter_最適化')),
        find.byKey(const Key('transportFooter_地図')),
        find.byKey(ValueKey('${b.id}_count')),
      ]) {
        expect(find.descendant(of: row, matching: f), findsNothing);
      }
      expect(find.byKey(const Key('transportFooter_最適化')), findsOneWidget, reason: '車両A だけ');
      // メニュー（押せる範囲 48。行の右端）
      final menu = find.byKey(ValueKey('${b.id}_menu'));
      expect(t.getSize(menu).height, greaterThanOrEqualTo(48));
      expect(t.getRect(menu).right, greaterThan(t.getRect(row).right - 24), reason: '右端');

      // 車両A の b を、0 名の車両B へ移せる
      final move = find.byKey(ValueKey('${a.id}_stop_1_move'));
      await t.scrollUntilVisible(move, -200, scrollable: find.byType(Scrollable).last);
      await ms(t, 200);
      await t.tap(move);
      await ms(t, 400);
      await t.tap(find.byKey(const ValueKey('transportMoveTo_1_1')));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 600);
      final after = TransportPlanService.instance.getPickupRoutes(dk);
      expect([for (final r in after) [for (final s in r.stops) s.customerId]], [['a'], ['b']]);
      // 乗ったので、いつもの車の枠に戻る
      expect(find.byKey(ValueKey('${b.id}_empty')), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    });
  }
}
