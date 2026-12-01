import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/screens/customer_management_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/widgets/select_chip.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 利用曜日に日曜がある児童（2026-12-01）
///
/// 顧客の編集画面の曜日の選択と、一覧の曜日の表示に「日」を足した。
/// 日曜を含む児童を編集して保存しても、日曜が残る（画面に出て、選び直せる）。
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_sunday_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder chip(String label) => find.byWidgetPredicate(
      (w) => w is SelectChip && w.label == label);

  test('表示の曜日に「日」が出る（月〜日の順）', () {
    final c = Customer(name: 'x', nameKana: 'x', regularDays: [1, 6, 7]);
    expect(c.regularDayLabels, ['月', '土', '日']);
  });

  testWidgets('日曜を含む児童を編集して保存しても、日曜が残る（「日」が選ばれて見える）', (t) async {
    final c = Customer(
      id: 'c-sun',
      name: '日曜 太郎',
      nameKana: 'ニチヨウ タロウ',
      regularDays: [1, 7],
    );
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(c);
    });
    await t.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(home: CustomerEditScreen(customer: c)));
    await settle(t);

    final sun = chip('日');
    await t.scrollUntilVisible(sun, 200, scrollable: find.byType(Scrollable).first);
    await settle(t);
    expect(t.widget<SelectChip>(sun).selected, isTrue, reason: '日曜が選ばれて見える');
    expect(t.getSize(sun).height, greaterThanOrEqualTo(48));

    // 月曜を外して保存する（ほかの曜日を直しても日曜は残る）
    await t.tap(chip('月'));
    await t.pump();
    await t.tap(find.text('保存する'));
    await settle(t);
    expect(CustomerService.instance.getCustomerById('c-sun')!.regularDays, [7]);
    final stored = (await t.runAsync(
        () => FakeBackend.current.storedCustomers()))!['c-sun']!;
    expect(stored['regularDays'], [7]);
  });

  testWidgets('編集画面で「日」を選んで保存できる', (t) async {
    final c = Customer(id: 'c-add', name: '追加 花子', nameKana: 'ツイカ', regularDays: [2]);
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(c);
    });
    await t.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(home: CustomerEditScreen(customer: c)));
    await settle(t);
    final sun = chip('日');
    await t.scrollUntilVisible(sun, 200, scrollable: find.byType(Scrollable).first);
    await settle(t);
    await t.tap(sun);
    await t.pump();
    await t.tap(find.text('保存する'));
    await settle(t);
    expect(CustomerService.instance.getCustomerById('c-add')!.regularDays, [2, 7]);
  });

  testWidgets('一覧の曜日に「日」が出る', (t) async {
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(Customer(
          id: 'c-list', name: '日曜 次郎', nameKana: 'ニチヨウ ジロウ', regularDays: [3, 7]));
    });
    await t.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(home: CustomerManagementScreen()));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await settle(t);
    expect(find.text('日曜 次郎'), findsOneWidget);
    expect(find.text('日'), findsWidgets, reason: '曜日の印に「日」');
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  });
}
