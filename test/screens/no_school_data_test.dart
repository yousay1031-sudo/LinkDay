@Timeout(Duration(seconds: 150))
library;

import 'dart:math' as math;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/screens/grade_check_screen.dart';
import 'package:linkday_app/screens/next_day_booking_screen.dart';
import 'package:linkday_app/screens/school_times_screen.dart';
import 'package:linkday_app/screens/timetable_input_screen.dart';
import 'package:linkday_app/screens/transport_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/timetable_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/utils/school_year.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 段2 の 4: 月曜からの利用に向けた確かめ。
/// 学校・学年・時刻がどれも無い今のデータ（段2 より前の形の文書）で、どの画面も今までどおり動き、
/// 時刻が 1 人も無い日の自動グループ分けは 1 便で、場所だけで振り分ける
const _fLat = 42.92, _fLng = 143.19;
final _mon = DateTime(2026, 12, 7);

/// 段2 より前の形の顧客の文書（school・grade・gradeYear・2 つの選択が無い）
Map<String, dynamic> _oldDoc(Customer c) => Map.of(c.toFirestoreData())
  ..remove(Customer.fSchool)
  ..remove(Customer.fGrade)
  ..remove(Customer.fGradeYear)
  ..remove(Customer.fNoAutoAdvanceGrade)
  ..remove(Customer.fKeepSchoolOnAdvance);

Customer _kid(String id, double deg) {
  final r = deg * math.pi / 180;
  final c = Customer(
    id: id,
    name: '架空 $id',
    nameKana: 'カクウ $id',
    regularDays: const [1, 2, 3, 4, 5, 6],
    transportLocations: ['架空の住所 $id'],
  );
  c.setTransportCoord(0, _fLat + 3 / 111 * math.cos(r),
      _fLng + 3 / (111 * math.cos(_fLat * math.pi / 180)) * math.sin(r), Customer.locResolved);
  return c;
}

final _kids = [_kid('a', 10), _kid('b', 15), _kid('c', 200), _kid('d', 210)];

/// 段2 より前の形のデータを入れる（学校の表・時間割の入力・時刻はどれも無い）
Future<void> _oldData() async {
  SharedPreferences.setMockInitialValues({});
  final b = await FakeBackend.attachWithStaff();
  final col = b.db.collection(FsPaths.facilities).doc(b.facilityId).collection(FsPaths.customers);
  for (final c in _kids) {
    await col.doc(c.id).set(_oldDoc(c));
  }
  await SettingsService.instance.saveFacilityGeocode(_fLat, _fLng);
  await SettingsService.instance.updateVehicles(2, ['車両A', '車両B'], [4, 4]);
  await Future<void>.delayed(const Duration(milliseconds: 40));
  await WeeklyScheduleService.instance
      .getOrCreateSchedule(_mon, CustomerService.instance.getAllCustomers());
  await Future<void>.delayed(const Duration(milliseconds: 40));
}

void main() {
  tearDown(() => SchoolYear.now = DateTime.now);

  group('データ', () {
    setUp(_oldData);
    tearDown(FakeBackend.detach);

    test('学校・学年・年度の無い顧客は今までどおり読め、読んだだけでは書き換えない', () async {
      final cs = CustomerService.instance.getAllCustomers();
      expect(cs.length, 4);
      for (final c in cs) {
        expect([c.school, c.grade, c.gradeLabel, c.needsSchoolCheck, c.isGraduated],
            [null, null, null, false, false]);
        expect(c.toFirestoreData()[Customer.fGradeYear], isNull, reason: '学年が無ければ年度も書かない');
      }
      // 4 月をまたいでも、学年の無い児童は確かめる一覧に出ない
      SchoolYear.now = () => DateTime(2027, 4, 1);
      expect(GradeCheckScreen.schoolCheck(), isEmpty);
      expect(GradeCheckScreen.graduates(), isEmpty);
      // 設定: 迎えに行くまでの分は既定の 10 分。学校の表は空
      expect(SettingsService.instance.getSettings().pickupAfterDismissalMinutes, 10);
      expect(SchoolService.instance.schools, isEmpty);
      expect(SchoolService.instance.allSchoolNames(), isEmpty);
    });

    test('時間割の入力: 行は無く、全員が「学校・学年が未設定」。何も選ばず保存しても予定は変わらない', () async {
      final week = await TimetableService.instance.load(_mon);
      expect(week.rows, isEmpty);
      expect({for (final c in week.unsetChildren) c.id}, {'a', 'b', 'c', 'd'});
      final before = [
        for (final e in WeeklyScheduleService.instance.getAllEntriesForDate(_mon))
          (e.customerId, e.pickupTime, e.pickupTimeSource, e.noPickup)
      ];
      final r = await TimetableService.instance.save(week, const {});
      expect(r.applied, isEmpty);
      expect(r.byHand, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final after = [
        for (final e in WeeklyScheduleService.instance.getAllEntriesForDate(_mon))
          (e.customerId, e.pickupTime, e.pickupTimeSource, e.noPickup)
      ];
      expect(after, before);
      final choices = await FacilityContext.instance.col(FsPaths.schoolDayChoices).get();
      expect(choices.docs, isEmpty, reason: '何も書かない');
    });

    test('時刻が 1 人も無い日は、自動グループ分けが 1 便で、場所だけで振り分ける', () async {
      final cs = CustomerService.instance.getAllCustomers();
      // 送迎計画の画面と同じく、その日の予定（前の週を含む）から時刻を拾う → 全員 null
      final times = {
        for (final c in cs)
          c.id: WeeklyScheduleService.instance
              .pickupTimeFor(
                  c.id,
                  WeeklyScheduleService.instance
                      .getAllEntriesForDate(_mon)
                      .where((e) => e.customerId == c.id)
                      .firstOrNull,
                  _mon)
              .time,
      };
      expect(times.values.every((t) => t == null), isTrue);
      final rs = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-07',
        customers: cs,
        type: TransportType.pickup,
        pickupChoices: {for (final c in cs) c.id: PickupChoice.first},
        pickupTimes: times,
      );
      expect(rs.every((r) => r.trip == 1), isTrue, reason: '1 便だけ');
      expect(rs.every((r) => r.departureTime == null), isTrue);
      final carOf = {for (final r in rs) for (final s in r.stops) s.customerId: r.vehicleIndex};
      expect(carOf.keys.toSet(), {'a', 'b', 'c', 'd'}, reason: '全員乗る');
      // 場所で振り分ける: 近い a・b は同じ車、反対側の c・d は同じ車
      expect(carOf['a'], carOf['b']);
      expect(carOf['c'], carOf['d']);
      expect(carOf['a'], isNot(carOf['c']));
    });
  });

  group('画面', () {
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 6; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        for (var k = 0; k < 10; k++) {
          await t.pump(const Duration(milliseconds: 16));
        }
      }
    }

    final screens = <String, Widget Function()>{
      '翌日予約選択': () => NextDayBookingScreen(initialDate: _mon),
      '送迎計画': () => TransportScreen(
          scheduledCustomersLoader: (_) async => CustomerService.instance.getAllCustomers()),
      '時間割の入力': () => TimetableInputScreen(initialDate: _mon),
      '学校の下校時刻': () => const SchoolTimesScreen(),
      '進級の確認': () => const GradeCheckScreen(),
      '顧客の編集': () => CustomerEditScreen(customer: CustomerService.instance.getCustomerById('a')),
    };

    for (final size in const [Size(390, 844), Size(1280, 900)]) {
      for (final e in screens.entries) {
        testWidgets('幅 ${size.width.toInt()}: ${e.key} が学校・学年・時刻の無いデータで開ける', (t) async {
          await t.runAsync(_oldData);
          addTearDown(() => t.runAsync(FakeBackend.detach));
          await t.binding.setSurfaceSize(size);
          addTearDown(() => t.binding.setSurfaceSize(null));
          await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: e.value()));
          await settle(t);
          expect(t.takeException(), isNull);
          if (e.key == '時間割の入力') {
            expect(find.byKey(const Key('timetableUnset')), findsOneWidget);
          }
          if (e.key == '学校の下校時刻') {
            expect(find.byKey(const Key('schoolAdd')), findsOneWidget);
          }
          await t.pumpWidget(const SizedBox.shrink());
          await settle(t);
        });
      }
    }
  });
}
