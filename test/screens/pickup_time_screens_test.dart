@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/audit.dart';
import 'package:linkday_app/data/day_ticker.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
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

/// お迎えの時刻を、翌日予約選択のカードと送迎計画の停留所の行で見て直す（2026-12-02）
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

  Customer child(String id, {bool none = false, String? school = '第五中学校', String? grade = '中2'}) =>
      Customer(
        id: id,
        name: '架空 $id',
        nameKana: 'カクウ $id',
        regularDays: const [1, 2, 3, 4, 5, 6, 7],
        transportLocations: ['$id の家'],
        usualNoPickup: none,
        school: school,
        grade: grade,
      );

  ScheduleEntry entryOf(DateTime d, String cid) => WeeklyScheduleService.instance
      .getAllEntriesForDate(d)
      .firstWhere((e) => e.customerId == cid);

  Future<void> pickTime(WidgetTester t, String hour, String minute) async {
    await t.tap(find.byKey(const Key('pickupTimeHour')));
    await t.pumpAndSettle();
    await t.tap(find.text(hour).last);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('pickupTimeMinute')));
    await t.pumpAndSettle();
    await t.tap(find.text(minute).last);
    await t.pumpAndSettle();
  }

  group('翌日予約選択', () {
    final today = DateTime(2026, 12, 1);
    final wed = DateTime(2026, 12, 2);

    Future<void> setUpData(WidgetTester t) => io(t, () async {
          DayTicker.instance.now = () => today.add(const Duration(hours: 16));
          await FakeBackend.attach(
              staff: const [FakeBackend.staffA], currentStaffId: 's-a');
          for (final c in [
            child('c1'),
            child('c2'),
            child('c3'),
            child('c4', none: true),
            child('c5', school: null, grade: null),
          ]) {
            await CustomerService.instance.addCustomer(c, stamp: stamp);
          }
          final s = SettingsService.instance.getSettings();
          SettingsService.instance.debugSetSettings(AppSettings(
              facilityName: s.facilityName, maxStudentsPerDay: 10));
        });

    Future<void> open(WidgetTester t, DateTime d,
        {Size size = const Size(1280, 900)}) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: NextDayBookingScreen(initialDate: d)));
      await io(t, () async {});
      await t.pumpAndSettle();
    }

    testWidgets('カードで時刻を入れ、同じ学校・学年の児童にも入れる（手で入れた児童は変えない）', (t) async {
      await setUpData(t);
      await open(t, wed);
      // c2 は手で入れてある
      await io(t, () => WeeklyScheduleService.instance.setPickupTime(wed, 'c2', '16:00'));
      await t.pumpAndSettle();

      expect(find.byKey(const Key('nextDayPickupTime_c4')), findsNothing,
          reason: 'お迎えなしの児童には時刻を出さない');
      final btn = find.byKey(const Key('nextDayPickupTime_c1'));
      expect(t.getSize(btn).height, greaterThanOrEqualTo(48));
      expect(find.descendant(of: btn, matching: find.text('お迎え時刻 未設定')), findsOneWidget,
          reason: '未設定');
      await t.tap(btn);
      await t.pumpAndSettle();
      expect(find.text('いまは 未設定'), findsOneWidget);
      await pickTime(t, '15', '10');
      // 対象の児童の名前を見せてから入れる
      expect(find.text('入れる児童（1名）: 架空 c3'), findsOneWidget);
      expect(find.text('手で入れてあるので変えない児童（1名）: 架空 c2'), findsOneWidget);
      for (final k in ['pickupTimeHour', 'pickupTimeMinute', 'pickupTimeToGroup', 'pickupTimeSave', 'pickupTimeCancel']) {
        expect(t.getSize(find.byKey(Key(k))).height, greaterThanOrEqualTo(48), reason: k);
      }
      await t.tap(find.byKey(const Key('pickupTimeToGroup')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('pickupTimeSave')));
      await io(t, () async {});
      await t.pumpAndSettle();

      expect(entryOf(wed, 'c1').pickupTime, '15:10');
      expect(entryOf(wed, 'c1').pickupTimeSource, PickupTimeSource.manual);
      expect(entryOf(wed, 'c3').pickupTime, '15:10');
      expect(entryOf(wed, 'c3').pickupTimeSource, PickupTimeSource.group);
      expect(entryOf(wed, 'c2').pickupTime, '16:00', reason: '上書きしない');
      expect(entryOf(wed, 'c4').pickupTime, isNull);
      expect(find.descendant(of: btn, matching: find.text('お迎え 15:10')), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('学校・学年の無い児童には「同じ学校・学年」の選択を出さない。やめると変えない', (t) async {
      await setUpData(t);
      await open(t, wed);
      await t.tap(find.byKey(const Key('nextDayPickupTime_c5')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('pickupTimeToGroup')), findsNothing);
      await t.tap(find.byKey(const Key('pickupTimeCancel')));
      await t.pumpAndSettle();
      expect(entryOf(wed, 'c5').pickupTime, isNull);
    });

    for (final size in const [Size(390, 844), Size(820, 1180), Size(1280, 900)]) {
      testWidgets('幅 ${size.width.toInt()}: 時刻のボタンがほかのボタン・文字と重ならず、カードからはみ出さない',
          (t) async {
        await setUpData(t);
        await io(t, () async {
          await WeeklyScheduleService.instance.ensureRange(wed, wed);
        });
        await open(t, wed, size: size);
        await io(t, () => WeeklyScheduleService.instance.setPickupTime(wed, 'c1', '14:40'));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        final card = t.getRect(find.byKey(const Key('nextDayCard_c1')));
        final keys = ['nextDayPickupTime_c1', 'nextDayPickup_c1', 'nextDayTimeBtn_c1', 'nextDayUse_c1', 'nextDayAbsent_c1'];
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
        // 2026-12-04: 何の時刻か分かる文字。入りきらないときも 0.8 倍より小さくしない
        for (final (key, label) in const [
          ('nextDayPickupTime_c1', 'お迎え 14:40'),
          ('nextDayPickupTime_c2', 'お迎え時刻 未設定'),
          ('nextDayTimeBtn_c1', '利用時間'),
          ('nextDayPickup_c1', 'お迎え先'),
          ('nextDayUse_c1', '利用する'),
          ('nextDayAbsent_c1', 'お休み'),
        ]) {
          final text = find.descendant(of: find.byKey(Key(key)), matching: find.text(label));
          expect(text, findsOneWidget, reason: '$key: $label');
          final box = find.ancestor(of: text, matching: find.byType(FittedBox)).first;
          expect(t.getSize(box).width / t.getSize(text).width, greaterThanOrEqualTo(0.8),
              reason: '$key: $label の文字の大きさ');
        }
      });
    }
  });

  group('送迎計画の停留所の行', () {
    String keyOf(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

    Future<void> ms(WidgetTester t, int n) async {
      for (var left = n; left > 0; left -= 16) {
        await t.pump(const Duration(milliseconds: 16));
      }
    }

    for (final size in const [Size(390, 844), Size(820, 1180), Size(1280, 900)]) {
      testWidgets('幅 ${size.width.toInt()}: 時刻を見て直せる（押せる範囲 48・重ならない）', (t) async {
        final today = DateTime.now();
        final cs = [child('p1'), child('p2')];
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
              for (final c in cs)
                TransportStop(
                    customerId: c.id,
                    customerName: c.name,
                    address: c.transportLocations[0],
                    locationIndex: 0),
            ],
          ));
          await Future<void>.delayed(const Duration(milliseconds: 40));
        });
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(MaterialApp(
            home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await ms(t, 900);
        expect(t.takeException(), isNull, reason: '開いたとき');
        final route = TransportPlanService.instance.getPickupRoutes(keyOf(today)).single;
        final time = find.byKey(ValueKey('${route.id}_stop_0_time'));
        final place = find.byKey(ValueKey('${route.id}_stop_0_pickup'));
        final remove = find.byKey(ValueKey('${route.id}_stop_0_remove'));
        expect(t.getSize(time).height, greaterThanOrEqualTo(48));
        expect(t.getSize(time).width, greaterThanOrEqualTo(48));
        expect(t.getRect(time).overlaps(t.getRect(place)), isFalse);
        expect(t.getRect(time).overlaps(t.getRect(remove)), isFalse);
        expect(t.getRect(time).right, lessThanOrEqualTo(size.width));
        expect(t.widget<Text>(find.byKey(ValueKey('${route.id}_stop_0_timeText'))).data, '時刻');

        await t.tap(time);
        await ms(t, 400);
        expect(t.takeException(), isNull, reason: '時刻のダイアログ');
        await pickTime(t, '14', '45');
        await t.tap(find.byKey(const Key('pickupTimeToGroup')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('pickupTimeSave')));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await ms(t, 600);
        expect(t.widget<Text>(find.byKey(ValueKey('${route.id}_stop_0_timeText'))).data, '14:45');
        expect(t.widget<Text>(find.byKey(ValueKey('${route.id}_stop_1_timeText'))).data, '14:45',
            reason: '同じ学校・学年の p2 にも入る');
        expect(entryOf(today, 'p1').pickupTimeSource, PickupTimeSource.manual);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      });
    }
  });
}
