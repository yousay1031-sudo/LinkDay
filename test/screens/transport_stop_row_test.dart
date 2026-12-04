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

/// 停留所の行を低くする（2026-12-04）: 名前・お迎え先・時刻を 1〜2 行に。押せる範囲 48 は守る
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

  const longName = '検証用ダミーの非常に長い氏名 一郎ジョセフ';
  const longPlace = '帯広市西19条南4丁目（検証用・とても長い住所の例）60番地 架空ハイツ 101号室';

  Customer child(String id, {String? name, String? place}) => Customer(
      id: id,
      name: name ?? '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5, 6, 7],
      transportLocations: [place ?? '$id の家']);

  for (final size in const [Size(390, 844), Size(820, 1180), Size(1280, 900)]) {
    testWidgets('幅 ${size.width.toInt()}: 行の高さ 56 以下。ボタンは 48 以上で重ならず、はみ出さない',
        (t) async {
      final today = DateTime.now();
      final dk = keyOf(today);
      final cs = [
        child('a', name: longName, place: longPlace),
        child('b'),
        child('c'),
      ];
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        await SettingsService.instance.updateVehicles(1, ['車両A'], [6]);
        for (final c in cs) {
          await CustomerService.instance.addCustomer(c);
        }
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
        await WeeklyScheduleService.instance.setPickupTime(today, 'a', '14:40');
        await WeeklyScheduleService.instance.setPickupTime(today, 'b', '14:45');
        // c は時刻未設定（印が付く）
        await TransportPlanService.instance.saveRoute(TransportVehicleRoute(
            vehicleName: '車両A',
            vehicleIndex: 0,
            transportType: TransportType.pickup,
            dateKey: dk,
            capacity: 6,
            stops: [
              for (final c in cs)
                TransportStop(
                    customerId: c.id,
                    customerName: c.name,
                    address: c.transportLocations.first,
                    locationIndex: 0,
                    locationLabel: '自宅',
                    durationFromPrevSeconds: 600,
                    distanceFromPrevMeters: 2300),
            ]));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 900);
      expect(t.takeException(), isNull, reason: 'はみ出し（RenderFlex overflow）が無い');
      final r = TransportPlanService.instance.getPickupRoutes(dk).single;
      for (var i = 0; i < 3; i++) {
        final row = find.byKey(ValueKey('${r.id}_stop_$i'));
        await t.scrollUntilVisible(row, 100, scrollable: find.byType(Scrollable).last);
        await ms(t, 100);
        expect(t.getSize(row).height, lessThanOrEqualTo(56), reason: '行 $i');
        final rects = [
          for (final k in ['pickup', 'time', 'move', 'remove'])
            t.getRect(find.byKey(ValueKey('${r.id}_stop_${i}_$k'))),
        ];
        for (final x in rects) {
          expect(x.height, greaterThanOrEqualTo(48), reason: '行 $i');
          expect(x.left, greaterThanOrEqualTo(0));
          expect(x.right, lessThanOrEqualTo(size.width));
        }
        for (var p = 0; p < rects.length; p++) {
          for (var q = p + 1; q < rects.length; q++) {
            expect(rects[p].intersect(rects[q]).width <= 0.5 || rects[p].intersect(rects[q]).height <= 0.5,
                isTrue,
                reason: '行 $i: ${['お迎え先', '時刻', '移す', '除外'][p]} と ${['お迎え先', '時刻', '移す', '除外'][q]} が重なる');
          }
        }
      }
      // 名前・お迎え先・時刻・印が出ている
      expect(find.text(longName), findsOneWidget);
      expect(find.byKey(ValueKey('${r.id}_stop_2_untimed')), findsOneWidget);
      expect(t.widget<Text>(find.byKey(ValueKey('${r.id}_stop_0_timeText'))).data, '14:40');
      expect(t.widget<Text>(find.byKey(ValueKey('${r.id}_stop_0_place'))).data, contains('帯広市西19条'));
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    });
  }
}
