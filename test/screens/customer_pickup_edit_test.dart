import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 顧客の編集画面: 送迎場所の呼び名と「ふだんのお迎え先」を入れて保存できる（2026-12-01）
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_pickup_edit_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Future<void> open(WidgetTester t, Customer c) async {
    await t.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(home: CustomerEditScreen(customer: c)));
    await t.pump(const Duration(milliseconds: 500));
  }

  // 利用状況の骨格は動き続けるので pumpAndSettle は使わない
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> scrollTo(WidgetTester t, Finder f) async {
    await t.scrollUntilVisible(f, 200, scrollable: find.byType(Scrollable).first);
    await settle(t);
  }

  Future<void> save(WidgetTester t) async {
    await t.tap(find.text('保存する'));
    await settle(t);
  }

  testWidgets('呼び名を入れ、ふだんのお迎え先を選んで保存する', (t) async {
    final c = Customer(
      id: 'c-pick',
      name: '呼名 太郎',
      nameKana: 'ヨビナ タロウ',
      transportLocations: ['住所A', '住所B', '住所C'],
    );
    // 保存先の用意は本物の時間で（テストの仮の時計では待ちが進まない）
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(c);
    });
    await open(t, c);

    for (final (i, label) in [(0, '自宅'), (1, '五中'), (2, '母職場')]) {
      final f = find.byKey(Key('customerLocLabel_$i'));
      await scrollTo(t, f);
      await t.enterText(f, label);
      await t.pump();
    }
    // 呼び名がそのまま選択肢に出る（押せる範囲 48）
    final pick = find.byKey(const Key('customerUsualPickup_1'));
    await scrollTo(t, pick);
    expect(find.descendant(of: pick, matching: find.text('五中')), findsOneWidget);
    expect(t.getSize(pick).height, greaterThanOrEqualTo(48));
    await t.tap(pick);
    await t.pump();
    await save(t);

    final after = CustomerService.instance.getCustomerById('c-pick')!;
    expect(after.transportLocationLabels, ['自宅', '五中', '母職場']);
    expect(after.usualPickup, const PickupChoice.location(1));
    final stored = (await t.runAsync(
        () => FakeBackend.current.storedCustomers()))!['c-pick']!;
    expect(stored['usualPickupIndex'], 1);
    expect((stored['transportLocations'] as List)[2]['label'], '母職場');
  });

  testWidgets('「お迎えなし」を選んで保存する。呼び名は空のままでよい', (t) async {
    final c = Customer(
      id: 'c-none',
      name: '自力 花子',
      nameKana: 'ジリキ ハナコ',
      transportLocations: ['住所A'],
    );
    // 保存先の用意は本物の時間で（テストの仮の時計では待ちが進まない）
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(c);
    });
    await open(t, c);
    final none = find.byKey(const Key('customerUsualPickup_-1'));
    await scrollTo(t, none);
    expect(find.descendant(of: none, matching: find.text(PickupChoice.noneLabel)),
        findsOneWidget);
    await t.tap(none);
    await t.pump();
    await save(t);
    final after = CustomerService.instance.getCustomerById('c-none')!;
    expect(after.usualPickup, const PickupChoice.none());
    expect(after.transportLabel(0), isNull);
  });

  testWidgets('送迎場所2を空にして3を選ぶと、詰めたあとの番号で残る', (t) async {
    final c = Customer(
      id: 'c-gap',
      name: '詰替 次郎',
      nameKana: 'ツメカエ',
      transportLocations: ['住所A', '住所B', '住所C'],
      transportLocationLabels: ['自宅', '学校', '母職場'],
    );
    // 保存先の用意は本物の時間で（テストの仮の時計では待ちが進まない）
    await t.runAsync(() async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(c);
    });
    await open(t, c);
    final pick = find.byKey(const Key('customerUsualPickup_2'));
    await scrollTo(t, pick);
    await t.tap(pick);
    await t.pump();
    final second = find.widgetWithText(TextFormField, '送迎場所2');
    await scrollTo(t, second);
    await t.enterText(second, '');
    await t.pump();
    await save(t);
    final after = CustomerService.instance.getCustomerById('c-gap')!;
    expect(after.transportLocations, ['住所A', '住所C']);
    expect(after.transportLocationLabels, ['自宅', '母職場']);
    expect(after.usualPickup, const PickupChoice.location(1));
  });
}
