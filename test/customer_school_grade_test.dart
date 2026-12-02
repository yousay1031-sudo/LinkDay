import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/services/customer_export_service.dart';
import 'package:linkday_app/services/customer_import_service.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_backend.dart';

/// 学校と学年（2026-12-02）
///
/// - 顧客に「学校」（文字）と「学年」（小1〜小6・中1〜中3・高1〜高3・その他）を足した
/// - 取り込み・書き出しは 20 列の後ろに「学校」「学年」。無いファイルも今までどおり
/// - 編集画面で入れられる。学校は登録済みの学校名から選ぶか、新しく打つ
void main() {
  late Directory tmp;
  final svc = CustomerImportService.instance;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_school_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Uint8List csv(List<List<String>> rows) =>
      Uint8List.fromList(utf8.encode(rows.map((r) => r.join(',')).join('\n')));

  List<String> row20(String name) => [
        name, 'カナ', '', '', '', '保護者', '090', '', '', '', '23', '月水',
        '住所A', '', '', '', '', '', '', '',
      ];

  group('学年の書き方', () {
    test('小1〜高3・その他。「小学1年」「中学校３年」「高校2年生」も読む', () {
      expect(Customer.kGrades.length, 13);
      final cases = {
        '小1': '小1', '中３': '中3', '小学1年': '小1', '中学校３年': '中3',
        '高校2年生': '高2', ' 高 1 ': '高1', 'その他': 'その他',
      };
      cases.forEach((raw, want) => expect(Customer.normalizeGrade(raw), want, reason: raw));
      for (final bad in ['中4', '高6', '7年', '大学1年', '']) {
        expect(Customer.normalizeGrade(bad), isNull, reason: bad);
      }
    });

    test('保存の形で往復する。無い顧客は未設定（null）。備考は変えない', () {
      final c = Customer(
          id: 's1', name: 'x', nameKana: 'x', school: '第五中学校', grade: '中2', notes: '備考');
      final d = c.toFirestoreData();
      expect(d['school'], '第五中学校');
      expect(d['grade'], '中2');
      final back = Customer.fromFirestore('s1', d);
      expect(back.school, '第五中学校');
      expect(back.grade, '中2');
      expect(back.notes, '備考');
      final old = Customer.fromFirestore('s2', const {'name': 'x', 'nameKana': 'x'});
      expect(old.school, isNull);
      expect(old.grade, isNull);
    });
  });

  group('取り込み・書き出し', () {
    test('22 列: 学校と学年を読む。読めない学年は未設定にして注意を出す', () {
      final p = svc.parse(
          fileName: 'f.csv',
          bytes: csv([
            kCustomerImportAllHeaders,
            [...row20('学校 一郎'), '第五中学校', '中学2年'],
            [...row20('学校 二郎'), '', '大学1年'],
          ]),
          existingCustomers: const []);
      final a = p.rows[0], b = p.rows[1];
      expect(a.hasSchoolColumns, isTrue);
      expect(a.customer!.school, '第五中学校');
      expect(a.customer!.grade, '中2');
      expect(b.customer!.school, isNull);
      expect(b.customer!.grade, isNull);
      expect(b.warnings.join(), contains('学年「大学1年」を解釈できない'));
    });

    test('20 列・16 列のファイルも今までどおり取り込める（学校・学年は未設定）', () {
      for (final header in [
        kCustomerImportAllHeaders.take(20).toList(),
        kCustomerImportHeaders,
      ]) {
        final p = svc.parse(
            fileName: 'f.csv',
            bytes: csv([header, row20('列なし 太郎').take(header.length).toList()]),
            existingCustomers: const []);
        expect(p.rows.single.isValid, isTrue);
        expect(p.rows.single.hasSchoolColumns, isFalse);
        expect(p.rows.single.customer!.school, isNull);
      }
    });

    test('書き出しは 22 列。取り込み直すと同じ', () {
      final src = [
        Customer(name: '往復 一郎', nameKana: 'オウフク', transportLocations: ['住所A'],
            school: '第一小学校', grade: '小3'),
        Customer(name: '往復 二郎', nameKana: 'オウフク', transportLocations: ['住所A']),
      ];
      expect(CustomerExportService.customerToRow(src[0]).length, 22);
      expect(CustomerExportService.customerToRow(src[0]).sublist(20), ['第一小学校', '小3']);
      for (final bytes in [
        CustomerExportService.instance.exportCustomersXlsx(src),
        CustomerExportService.instance.exportCustomersCsv(src),
      ]) {
        final p = svc.parse(
            fileName: bytes[0] == 0xEF ? 'e.csv' : 'e.xlsx',
            bytes: bytes,
            existingCustomers: const []);
        expect(p.headers, kCustomerImportAllHeaders);
        expect([for (final r in p.rows) r.customer!.school], ['第一小学校', null]);
        expect([for (final r in p.rows) r.customer!.grade], ['小3', null]);
      }
    });

    test('学校・学年の列が無いファイルで上書きしても、登録済みの学校・学年は残る', () async {
      await FakeBackend.attachWithStaff();
      await CustomerService.instance.addCustomer(Customer(
          id: 'keep-school', name: '残す 太郎', nameKana: 'ノコス',
          transportLocations: ['住所A'], school: '第五中学校', grade: '中1'));
      await CustomerService.instance.addCustomer(Customer(
          id: 'replace-school', name: '替える 太郎', nameKana: 'カエル',
          transportLocations: ['住所A'], school: '古い学校', grade: '小6'));
      final p20 = svc.parse(
          fileName: 'p.csv',
          bytes: csv([kCustomerImportAllHeaders.take(20).toList(), row20('残す 太郎')]));
      await svc.execute(p20, resolveDuplicate: (_) async => DuplicateAction.overwrite);
      final p22 = svc.parse(
          fileName: 'p.csv',
          bytes: csv([kCustomerImportAllHeaders, [...row20('替える 太郎'), '第五中学校', '中1']]));
      await svc.execute(p22, resolveDuplicate: (_) async => DuplicateAction.overwrite);
      final kept = CustomerService.instance.getCustomerById('keep-school')!;
      expect((kept.school, kept.grade), ('第五中学校', '中1'));
      final replaced = CustomerService.instance.getCustomerById('replace-school')!;
      expect((replaced.school, replaced.grade), ('第五中学校', '中1'));
    });
  });

  group('編集画面', () {
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('登録済みの学校から選び、学年を選んで保存できる（押せる範囲 48）', (t) async {
      final c = Customer(id: 'e1', name: '編集 太郎', nameKana: 'ヘンシュウ', regularDays: [1]);
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        await CustomerService.instance.addCustomer(c);
        await CustomerService.instance.addCustomer(Customer(
            id: 'e2', name: '同級 花子', nameKana: 'ドウキュウ', school: '第五中学校', grade: '中2'));
      });
      await t.binding.setSurfaceSize(const Size(390, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(home: CustomerEditScreen(customer: c)));
      await settle(t);

      final pick = find.byKey(const Key('customerSchoolPick'));
      await t.scrollUntilVisible(pick, 200, scrollable: find.byType(Scrollable).first);
      await settle(t);
      expect(t.getSize(pick).height, greaterThanOrEqualTo(48));
      await t.tap(pick);
      await settle(t);
      final opt = find.byKey(const ValueKey('schoolOption_第五中学校'));
      expect(t.getSize(opt).height, greaterThanOrEqualTo(48));
      await t.tap(opt);
      await settle(t);
      final g = find.byKey(const ValueKey('customerGrade_中2'));
      await t.scrollUntilVisible(g, 100, scrollable: find.byType(Scrollable).first);
      await settle(t);
      expect(t.getSize(g).height, greaterThanOrEqualTo(48));
      await t.tap(g);
      await t.pump();
      await t.tap(find.text('保存する'));
      await settle(t);
      final after = CustomerService.instance.getCustomerById('e1')!;
      expect((after.school, after.grade), ('第五中学校', '中2'));
    });

    testWidgets('新しい学校名を打って保存できる。学年を外すと未設定', (t) async {
      final c = Customer(id: 'e3', name: '新規 次郎', nameKana: 'シンキ', grade: '小4');
      await t.runAsync(() async {
        await FakeBackend.attachWithStaff();
        await CustomerService.instance.addCustomer(c);
      });
      await t.binding.setSurfaceSize(const Size(800, 1000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(home: CustomerEditScreen(customer: c)));
      await settle(t);
      final field = find.byKey(const Key('customerSchoolField'));
      await t.scrollUntilVisible(field, 200, scrollable: find.byType(Scrollable).first);
      await t.enterText(field, ' 架空の高校 ');
      final g = find.byKey(const ValueKey('customerGrade_小4'));
      await t.scrollUntilVisible(g, 100, scrollable: find.byType(Scrollable).first);
      await settle(t);
      await t.tap(g);
      await t.pump();
      await t.tap(find.text('保存する'));
      await settle(t);
      final after = CustomerService.instance.getCustomerById('e3')!;
      expect((after.school, after.grade), ('架空の高校', null));
    });
  });
}
