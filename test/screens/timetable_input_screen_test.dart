@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/screens/timetable_input_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 時間割の入力の画面（段2 の 2）。3 つの幅で、はみ出し・重なりが無く、押せる範囲は 48 以上。
/// マスで型を選んで保存すると、お迎えの時刻が入り、手で入れた児童の人数が出る
final _mon = DateTime(2026, 12, 7);

Customer _kid(String id, String name, {String? school = '架空第一小学校', String? grade = '小3'}) => Customer(
      id: id,
      name: name,
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5],
      transportLocations: ['$id の家'],
      school: school,
      grade: grade,
    );

void main() {
  Future<void> setup(WidgetTester t) => t.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        await FakeBackend.attachWithStaff();
        for (final c in [
          _kid('a', '架空 一郎'),
          _kid('b', '架空 二郎'),
          _kid('c', '検証用のとても長い名前の架空の児童 三郎', school: '検証用のとても長い名前の架空の義務教育学校', grade: '中1'),
          _kid('n', '架空 未設定', school: null),
        ]) {
          await CustomerService.instance.addCustomer(c);
        }
        final s = await SchoolService.instance.ensure('架空第一小学校');
        await SchoolService.instance
            .save(s.copyWith(bands: [s.bands.first.withTime('t5', '14:25').withTime('t6', '15:20')]));
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(_mon, CustomerService.instance.getAllCustomers());
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await WeeklyScheduleService.instance.setPickupTime(_mon, 'b', '13:00');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

  Future<void> pumpLoaded(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 50));
      if (find.byKey(const ValueKey('ttRow_架空第一小学校_小3')).evaluate().isNotEmpty) break;
    }
  }

  for (final w in [390.0, 820.0, 1280.0]) {
    testWidgets('幅 $w: マスで型を選んで保存 → 時刻が入る。手で入れた児童は上書きしない', (t) async {
      await setup(t);
      addTearDown(() => t.runAsync(FakeBackend.detach));
      await t.binding.setSurfaceSize(Size(w, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(home: TimetableInputScreen(initialDate: _mon)));
      await pumpLoaded(t);
      expect(t.takeException(), isNull);
      expect(find.byKey(const ValueKey('ttRow_架空第一小学校_小3')), findsOneWidget);
      expect(find.text('12/7'), findsNothing);
      checkTapTargets(t, find.byType(TimetableInputScreen));
      checkNoOverlap(t, [
        find.byKey(const Key('timetablePrevWeek')),
        find.byKey(const Key('timetableWeekLabel')),
        find.byKey(const Key('timetableNextWeek')),
      ]);
      // 1 行の 6 つのマスが重ならない
      checkNoOverlap(t, [
        for (var wd = 1; wd <= 6; wd++) find.byKey(ValueKey('ttCell_架空第一小学校_小3_$wd')),
      ]);
      // マスの人数を押すと名前が見える
      await t.tap(find.byKey(const ValueKey('ttCount_架空第一小学校_小3_1')));
      await t.pumpAndSettle();
      expect(find.text('架空 一郎'), findsOneWidget);
      expect(find.text('架空 二郎'), findsOneWidget);
      await t.tap(find.byKey(const Key('ttNamesClose')));
      await t.pumpAndSettle();

      // 型を選ぶ（時刻の空の型は選べない）
      await t.tap(find.byKey(const ValueKey('ttChoice_架空第一小学校_小3_1')));
      await t.pumpAndSettle();
      expect(t.widget<ListTile>(find.byKey(const ValueKey('ttOpt_type_t4'))).enabled, isFalse);
      await t.tap(find.byKey(const ValueKey('ttOpt_type_t5')));
      await t.pumpAndSettle();
      expect(find.text('5時間 → 14:35'), findsOneWidget);
      expect(t.takeException(), isNull);

      // 学校・学年が未設定の児童は下に出る
      await t.scrollUntilVisible(find.byKey(const Key('timetableUnset')), 300,
          scrollable: find.byType(Scrollable).first);
      expect(find.textContaining('架空 未設定'), findsOneWidget);
      expect(find.byKey(const ValueKey('ttUnsetEdit_n')), findsOneWidget);
      checkTapTargets(t, find.byType(TimetableInputScreen));

      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('timetableSave')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await t.pumpAndSettle();
      expect(find.byKey(const Key('timetableSaved')), findsOneWidget);
      expect(t.widget<Text>(find.byKey(const Key('timetableSavedByHand'))).data, contains('1名'));
      final a = WeeklyScheduleService.instance
          .getAllEntriesForDate(_mon)
          .firstWhere((e) => e.customerId == 'a');
      expect(a.pickupTime, '14:35');
      expect(a.pickupTimeSource, PickupTimeSource.school);
      await t.tap(find.byKey(const Key('timetableSavedOk')));
      await pumpLoaded(t);
      expect(t.takeException(), isNull);
    });
  }
}
