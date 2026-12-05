@Timeout(Duration(seconds: 150))
library;

import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/screens/grade_check_screen.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/utils/school_year.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 4 月の進級の画面（段2 の 3）: ホームの「学校の確認が必要 N名」「卒業の学年 N名」（0 名は出さない）、
/// 確かめる一覧、顧客の編集
Future<void> _ms(WidgetTester t, int ms) async {
  var left = ms;
  while (left > 0) {
    final step = left > 16 ? 16 : left;
    await t.pump(Duration(milliseconds: step));
    left -= step;
  }
}

Customer _kid(String id, String grade, {String school = '架空第一小学校'}) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      school: school,
      grade: grade,
      gradeYear: 2026,
      transportLocations: ['$id の家'],
    );

void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_grade_');
    Hive.init(tmp.path);
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.init();
    SlotService.instance.remoteEnabled = false;
    AppMotion.debugDisableLooping = true;
    for (final c in [_kid('p6', '小6'), _kid('h3', '高3', school: '架空高校'), _kid('p2', '小2')]) {
      await CustomerService.instance.addCustomer(c);
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  tearDownAll(() async {
    SchoolYear.now = DateTime.now;
    AppMotion.debugDisableLooping = false;
    await Future.any<Object?>([Hive.close(), Future<Object?>.delayed(const Duration(seconds: 3))]);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> pumpHome(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: const HomeScreen()));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await _ms(t, 1500);
  }

  Future<void> leave(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await _ms(t, 3000);
  }

  testWidgets('3 月のうちは、ホームに進級の印は出ない（0 名は出さない）', (t) async {
    SchoolYear.now = () => DateTime(2027, 3, 31);
    await t.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await pumpHome(t);
    expect(find.byKey(const Key('homeSchoolCheck')), findsNothing);
    expect(find.byKey(const Key('homeGraduates')), findsNothing);
    await leave(t);
  });

  for (final w in [390.0, 820.0, 1280.0]) {
    testWidgets('幅 $w: 4 月 1 日からは「学校の確認が必要 1名」「卒業の学年 1名」→ 一覧', (t) async {
      SchoolYear.now = () => DateTime(2027, 4, 1, 9);
      await t.binding.setSurfaceSize(Size(w, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await pumpHome(t);
      expect(t.takeException(), isNull);
      expect(find.text('学校の確認が必要 1名'), findsOneWidget);
      expect(find.text('卒業の学年 1名'), findsOneWidget);
      checkTapTargets(t, find.byKey(const Key('homeSchoolCheck')));
      checkTapTargets(t, find.byKey(const Key('homeGraduates')));
      checkNoOverlap(t, [
        find.byKey(const Key('homeSchoolCheck')),
        find.byKey(const Key('homeGraduates')),
      ]);
      await t.tap(find.byKey(const Key('homeSchoolCheck')));
      await _ms(t, 800);
      expect(find.byType(GradeCheckScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('gradeCheckSchool_p6')), findsOneWidget);
      expect(find.textContaining('中1 に進学・前の学校: 架空第一小学校'), findsOneWidget);
      expect(find.byKey(const ValueKey('gradeCheckGrad_h3')), findsOneWidget);
      expect(find.byKey(const ValueKey('gradeCheckSchool_p2')), findsNothing);
      expect(t.takeException(), isNull);
      checkTapTargets(t, find.byType(GradeCheckScreen));
      await leave(t);
    });
  }

  testWidgets('顧客の編集: 学校の確認の知らせが出る。学校・学年を直さずに保存しても印は消えない。学校を入れると消える',
      (t) async {
    SchoolYear.now = () => DateTime(2027, 4, 1, 9);
    await t.binding.setSurfaceSize(const Size(820, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    // 保存すると編集の画面は閉じるので、元の画面から開く
    Future<void> openEdit() async {
      final c = CustomerService.instance.getCustomerById('p6')!;
      await t.pumpWidget(MaterialApp(
        key: UniqueKey(),
        theme: AppTheme.lightTheme,
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              key: const Key('openEdit'),
              onPressed: () => Navigator.of(ctx)
                  .push(MaterialPageRoute<void>(builder: (_) => CustomerEditScreen(customer: c))),
              child: const Text('開く'),
            ),
          ),
        ),
      ));
      await t.tap(find.byKey(const Key('openEdit')));
      await _ms(t, 800);
    }

    await openEdit();
    expect(find.byKey(const Key('customerSchoolCheckNote')), findsOneWidget);
    expect(find.byKey(const ValueKey('customerGrade_中1')), findsOneWidget);
    Future<void> save() async {
      final b = find.text('保存する');
      await t.ensureVisible(b.last);
      await t.runAsync(() async {
        await t.tap(b.last);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await _ms(t, 800);
    }

    await save();
    var now = CustomerService.instance.getCustomerById('p6')!;
    expect(now.needsSchoolCheck, isTrue);
    expect(now.storedSchool, '架空第一小学校');
    expect(now.gradeYear, 2026);

    await openEdit();
    expect(find.byKey(const Key('customerSchoolCheckNote')), findsOneWidget);
    await t.enterText(find.byKey(const Key('customerSchoolField')), '架空中学校');
    await save();
    now = CustomerService.instance.getCustomerById('p6')!;
    expect([now.school, now.grade, now.gradeYear, now.needsSchoolCheck], ['架空中学校', '中1', 2027, false]);
    await leave(t);
  });
}
