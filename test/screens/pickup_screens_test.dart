@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/audit.dart';
import 'package:linkday_app/data/day_ticker.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/screens/next_day_booking_screen.dart';
import 'package:linkday_app/screens/transport_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// その日のお迎え先を、翌日予約選択のカードと送迎計画の停留所の行で選び直す（2026-12-01）
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    DayTicker.instance.debugReset();
    await FakeBackend.detach();
  });

  const stamp = AuditStamp(staffId: 's-a', staffName: '職員 冬子');

  Future<T> io<T>(WidgetTester t, Future<T> Function() f) async =>
      (await t.runAsync(() async {
        final v = await f();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return v;
      })) as T;

  Customer child(String id, {int? usual, bool none = false, List<int>? days}) =>
      Customer(
        id: id,
        name: '架空 $id',
        nameKana: 'カクウ $id',
        regularDays: days ?? const [1, 2, 3, 4, 5, 6, 7],
        transportLocations: ['$id の家', '$id の学校', '$id の母職場'],
        transportLocationLabels: const ['自宅', '五中', '母職場'],
        usualPickupIndex: usual,
        usualNoPickup: none,
      );

  String text(WidgetTester t, String key) =>
      t.widget<Text>(find.byKey(Key(key))).data ?? '';

  Future<Map<String, dynamic>?> stored(WidgetTester t, DateTime d, String cid) =>
      io(
          t,
          () async => (await FacilityContext.instance
                  .col(FsPaths.scheduleEntries)
                  .doc(WeeklyScheduleService.entryDocId(d, cid))
                  .get())
              .data());

  group('翌日予約選択', () {
    // 今日は 2026-12-01（火）。明日 12-02（水）、あさって 12-03（木）
    final today = DateTime(2026, 12, 1);
    final wed = DateTime(2026, 12, 2);
    final thu = DateTime(2026, 12, 3);

    Future<void> setUpData(WidgetTester t) => io(t, () async {
          DayTicker.instance.now = () => today.add(const Duration(hours: 16));
          await FakeBackend.attach(
              staff: const [FakeBackend.staffA], currentStaffId: 's-a');
          await CustomerService.instance.addCustomer(child('c1', usual: 1),
              stamp: stamp);
          await CustomerService.instance.addCustomer(child('c2', none: true),
              stamp: stamp);
          final s = SettingsService.instance.getSettings();
          SettingsService.instance.debugSetSettings(AppSettings(
              facilityName: s.facilityName, maxStudentsPerDay: 10));
        });

    Future<void> open(WidgetTester t, DateTime d,
        {Size size = const Size(1280, 900)}) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      // 開き直す（前の画面の状態を使い回さない）
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: NextDayBookingScreen(initialDate: d)));
      await io(t, () async {});
      await t.pumpAndSettle();
    }

    Future<void> choose(WidgetTester t, String cid, String option) async {
      final btn = find.byKey(Key('nextDayPickup_$cid'));
      await t.ensureVisible(btn);
      await t.pumpAndSettle();
      expect(t.getSize(btn).height, greaterThanOrEqualTo(48));
      await t.tap(btn);
      await t.pumpAndSettle();
      expect(find.byKey(const Key('pickupChoiceDialog')), findsOneWidget);
      // 候補は呼び名と住所。行の高さは 48 以上
      for (final k in ['pickupOption_0', 'pickupOption_1', 'pickupOption_2', 'pickupOption_none']) {
        expect(t.getSize(find.byKey(Key(k))).height, greaterThanOrEqualTo(48), reason: k);
      }
      expect(find.text('c1 の学校').evaluate().isNotEmpty || cid != 'c1', isTrue);
      await t.tap(find.byKey(Key(option)));
      await io(t, () async {});
      await t.pumpAndSettle();
    }

    testWidgets('ふだんのお迎え先が最初から選ばれ、変えると予定に残り、次の日にも引き継がれる', (t) async {
      await setUpData(t);
      await open(t, wed);
      // 前回が無い: ふだんのお迎え先（c1 は五中、c2 はお迎えなし）
      expect(text(t, 'nextDayTransport_c1'), 'お迎え：五中　c1 の学校');
      expect(text(t, 'nextDayTransport_c2'), 'お迎えなし');

      await choose(t, 'c1', 'pickupOption_2');
      expect(text(t, 'nextDayTransport_c1'), 'お迎え：母職場　c1 の母職場');
      final s = (await stored(t, wed, 'c1'))!;
      expect(s['transportLocationIndex'], 2);
      expect(s['updatedByStaffName'], '職員 冬子');

      // あさって: 選んでいないので、前回（水曜）の母職場が最初から選ばれている
      await open(t, thu);
      expect(text(t, 'nextDayTransport_c1'), 'お迎え：母職場　c1 の母職場');
      // 「お迎えなし」にする
      await choose(t, 'c1', 'pickupOption_none');
      expect(text(t, 'nextDayTransport_c1'), 'お迎えなし');
      expect(await stored(t, thu, 'c1'), containsPair('noPickup', true));
      // 利用する人数は変わらない（お迎えなしでも利用はする）
      expect(text(t, 'nextDayUsing'), '2人');
      expect(t.takeException(), isNull);
    });

    testWidgets('お休みの児童・過ぎた日は選べない', (t) async {
      await setUpData(t);
      await io(t, () async {
        await WeeklyScheduleService.instance.getOrCreateSchedule(
            WeekUtil.weekStartFromDate(today),
            CustomerService.instance.getAllCustomers());
        // 明日の c2 はお休み
        await WeeklyScheduleService.instance.setUse(
            wed, CustomerService.instance.getCustomerById('c2')!,
            use: false);
      });
      await open(t, wed);
      expect(
          t.widget<ButtonStyleButton>(find.byKey(const Key('nextDayPickup_c2')))
              .onPressed,
          isNull,
          reason: 'お休みの児童');
      expect(
          t.widget<ButtonStyleButton>(find.byKey(const Key('nextDayPickup_c1')))
              .onPressed,
          isNotNull);
      await open(t, today);
      final btn = find.byKey(const Key('nextDayPickup_c1'));
      expect(btn, findsOneWidget);
      expect(
          t.widget<ButtonStyleButton>(btn).onPressed, isNull,
          reason: '今日は出席管理で扱う（表示だけ）');
    });

    for (final size in const [Size(390, 844), Size(600, 900), Size(820, 1180), Size(1280, 900)]) {
      testWidgets('幅 ${size.width.toInt()}: お迎えのボタンが他のボタン・文字と重ならない', (t) async {
        await setUpData(t);
        await open(t, wed, size: size);
        expect(t.takeException(), isNull);
        final card = t.getRect(find.byKey(const Key('nextDayCard_c1')));
        final keys = ['nextDayPickup_c1', 'nextDayTimeBtn_c1', 'nextDayUse_c1', 'nextDayAbsent_c1'];
        final rects = [for (final k in keys) t.getRect(find.byKey(Key(k)))];
        for (var i = 0; i < rects.length; i++) {
          expect(card.contains(rects[i].topLeft) &&
              card.contains(rects[i].bottomRight - const Offset(1, 1)), isTrue,
              reason: '${keys[i]} がカードからはみ出していない');
          expect(rects[i].height, greaterThanOrEqualTo(48), reason: keys[i]);
          for (var j = i + 1; j < rects.length; j++) {
            expect(rects[i].overlaps(rects[j]), isFalse, reason: '${keys[i]} / ${keys[j]}');
          }
        }
        final place = t.getRect(find.byKey(const Key('nextDayTransport_c1')));
        for (final r in rects) {
          expect(place.overlaps(r), isFalse, reason: 'お迎え先の文字とボタン');
        }
      });
    }
  });

  group('送迎計画', () {
    String keyOf(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

    Future<void> ms(WidgetTester t, int n) async {
      for (var left = n; left > 0; left -= 16) {
        await t.pump(const Duration(milliseconds: 16));
      }
    }

    testWidgets('停留所の行でお迎え先を選び直すと、その車のルートが古いと分かる。お迎えなしは人数に入れない',
        (t) async {
      final today = DateTime.now();
      final cs = [child('p1'), child('p2'), child('p3', none: true)];
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        for (final c in cs) {
          await CustomerService.instance.addCustomer(c);
        }
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
        await TransportPlanService.instance.saveRoute(TransportVehicleRoute(
          vehicleName: '車両A',
          vehicleIndex: 0,
          transportType: TransportType.pickup,
          dateKey: keyOf(today),
          capacity: 5,
          stops: [
            for (final c in cs.take(2))
              TransportStop(
                  customerId: c.id,
                  customerName: c.name,
                  address: c.transportLocations[0],
                  locationIndex: 0,
                  locationLabel: '自宅'),
          ],
        ));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await t.binding.setSurfaceSize(const Size(820, 1180));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          home: TransportScreen(
              scheduledCustomersLoader: (_) async => cs)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 900);

      // お迎えなし（p3）は数に入れない
      expect(text(t, 'transportCount_pickup'), 'お迎え 2 名');
      expect(text(t, 'transportNoPickupCount_pickup'), 'お迎えなし 1 名（利用はするが、送迎の車には乗せない）');
      final route = TransportPlanService.instance.getPickupRoutes(keyOf(today)).single;
      expect(text(t, '${route.id}_stop_0_place'), '自宅　p1 の家');
      expect(find.byKey(ValueKey('${route.id}_stale')), findsNothing);

      // p1 のお迎え先を五中に変える（停留所の行のボタン。押せる範囲 48）
      final btn = find.byKey(ValueKey('${route.id}_stop_0_pickup'));
      expect(t.getSize(btn).height, greaterThanOrEqualTo(48));
      expect(t.getSize(btn).width, greaterThanOrEqualTo(48));
      await t.tap(btn);
      await ms(t, 400);
      expect(find.text('五中'), findsOneWidget);
      expect(find.text('p1 の学校'), findsOneWidget);
      await t.tap(find.byKey(const Key('pickupOption_1')));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 600);

      // ルートは組み直さない（停留所は元の住所のまま）。古いことが分かる印が出る
      expect(text(t, '${route.id}_stop_0_place'), '自宅　p1 の家');
      expect(find.byKey(ValueKey('${route.id}_stale')), findsOneWidget);
      expect(find.byKey(ValueKey('${route.id}_staleNote')), findsOneWidget);
      expect(find.byKey(ValueKey('${route.id}_stop_0_pickupChanged')), findsOneWidget);
      expect(find.byKey(ValueKey('${route.id}_stop_1_pickupChanged')), findsNothing);

      // p2 を「お迎えなし」にする: 乗る人数から外れ、印が付く
      await t.tap(find.byKey(ValueKey('${route.id}_stop_1_pickup')));
      await ms(t, 400);
      await t.tap(find.byKey(const Key('pickupOption_none')));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 600);
      expect(find.text('1/5名'), findsOneWidget);
      expect(find.byKey(ValueKey('${route.id}_noPickup')), findsOneWidget);
      expect(text(t, 'transportCount_pickup'), 'お迎え 1 名');
      expect(text(t, 'transportNoPickupCount_pickup'), 'お迎えなし 2 名（利用はするが、送迎の車には乗せない）');
      expect(t.takeException(), isNull);
      // 選んだ値は予定に残る
      final p1 = WeeklyScheduleService.instance
          .getAllEntriesForDate(today)
          .firstWhere((e) => e.customerId == 'p1');
      expect(p1.explicitPickup, const PickupChoice.location(1));
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    });
  });
}
