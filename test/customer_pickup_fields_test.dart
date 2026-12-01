import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/services/customer_export_service.dart';
import 'package:linkday_app/services/customer_import_service.dart';
import 'package:linkday_app/services/customer_service.dart';

import 'support/fake_backend.dart';

/// お迎え先の呼び名と「ふだんのお迎え先」（2026-12-01）
///
/// - 顧客の保存（Firestore の形）で呼び名・ふだんのお迎え先が残る
/// - 取り込み: 16 列の後ろの 4 列（呼び名 1〜3・ふだんのお迎え先）を読む。無いファイルも取り込める
/// - 書き出し: 20 列。書き出したファイルを取り込み直すと同じになる
void main() {
  late Directory tmp;
  final svc = CustomerImportService.instance;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = await Directory.systemTemp.createTemp('linkday_pickup_');
    Hive.init(tmp.path);
    await FakeBackend.attachWithStaff();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Uint8List csv(List<List<String>> rows) =>
      Uint8List.fromList(utf8.encode(rows.map((r) => r.join(',')).join('\n')));

  List<String> row16(String name, List<String> locs) => [
        name, '', '', '', '', '保護者', '090', '', '', '', '23', '月水',
        locs.isNotEmpty ? locs[0] : '',
        locs.length > 1 ? locs[1] : '',
        locs.length > 2 ? locs[2] : '',
        '',
      ];

  group('Customer の保存の形', () {
    test('呼び名・ふだんのお迎え先は Firestore の形で往復する（既存の項目は変えない）', () {
      final c = Customer(
        id: 'p1',
        name: '呼び名 太郎',
        nameKana: 'ヨビナ タロウ',
        transportLocations: ['住所A', '住所B', '住所C'],
        transportLocationLabels: ['自宅', null, '母職場'],
        usualPickupIndex: 2,
      );
      final d = c.toFirestoreData();
      // 送迎場所の配列の中に label を足しただけ（address などはそのまま）
      final locs = d['transportLocations'] as List;
      expect(locs[0]['address'], '住所A');
      expect(locs[0]['label'], '自宅');
      expect(locs[1]['label'], isNull);
      expect(d['usualPickupIndex'], 2);
      expect(d['usualNoPickup'], false);

      final back = Customer.fromFirestore('p1', d);
      expect(back.transportLabel(0), '自宅');
      expect(back.transportLabel(1), isNull);
      expect(back.transportPlaceName(1), '送迎場所2');
      expect(back.transportPlaceName(2), '母職場');
      expect(back.usualPickup, const PickupChoice.location(2));
    });

    test('項目の無い古い顧客は「未設定」（呼び名なし・ふだんのお迎え先なし）', () {
      final back = Customer.fromFirestore('old', {
        'name': '古い 顧客',
        'nameKana': 'フルイ',
        'transportLocations': [
          {'address': '住所A', 'status': 'unresolved'},
        ],
      });
      expect(back.transportLabel(0), isNull);
      expect(back.usualPickup, isNull);
      expect(back.usualNoPickup, isFalse);
    });

    test('お迎えなし・登録の無い番号', () {
      final none = Customer(
          name: 'a', nameKana: 'a', transportLocations: ['x'], usualNoPickup: true);
      expect(none.usualPickup, const PickupChoice.none());
      final gone = Customer(
          name: 'b', nameKana: 'b', transportLocations: ['x'], usualPickupIndex: 2);
      expect(gone.usualPickup, isNull, reason: '住所の無い番号は未設定として扱う');
    });

    test('空欄を詰めたあとの番号（送迎場所2が空で3を選んだ → 2番目）', () {
      expect(Customer.compactedIndex(['A', '', 'C'], 2), 1);
      expect(Customer.compactedIndex(['A', '', 'C'], 1), isNull);
      expect(Customer.compactedIndex(['A', 'B', 'C'], 0), 0);
      expect(Customer.compactedIndex(['A', 'B', 'C'], null), isNull);
    });
  });

  group('取り込み', () {
    setUp(FakeBackend.resetCustomers);

    test('20 列: 呼び名とふだんのお迎え先（番号・呼び名・お迎えなし）を読む', () {
      final p = svc.parse(
        fileName: 'p.csv',
        bytes: csv([
          kCustomerImportAllHeaders,
          [...row16('番号 一郎', ['住所A', '住所B', '住所C']), '自宅', '五中', '母職場', '2'],
          [...row16('呼び名 二郎', ['住所A', '住所B']), '自宅', '学校', '', '学校'],
          [...row16('なし 三郎', ['住所A']), '自宅', '', '', 'お迎えなし'],
          [...row16('空 四郎', ['住所A']), '', '', '', ''],
        ]),
        existingCustomers: const [],
      );
      expect(p.headerWarnings, isEmpty);
      final c = [for (final r in p.rows) r.customer!];
      expect(c[0].transportLocationLabels, ['自宅', '五中', '母職場']);
      expect(c[0].usualPickup, const PickupChoice.location(1));
      expect(c[1].usualPickup, const PickupChoice.location(1));
      expect(c[2].usualPickup, const PickupChoice.none());
      expect(c[3].usualPickup, isNull);
      expect(c[3].transportLocationLabels, [null]);
      expect(p.rows.every((r) => r.hasPickupColumns), isTrue);
    });

    test('送迎場所2が空のとき、呼び名と番号は詰めた位置に合わせる', () {
      final p = svc.parse(
        fileName: 'p.csv',
        bytes: csv([
          kCustomerImportAllHeaders,
          [...row16('詰め 花子', ['住所A', '', '住所C']), '自宅', '', '母職場', '3'],
          [...row16('空欄 選択', ['住所A', '', '住所C']), '自宅', '学校', '', '2'],
        ]),
        existingCustomers: const [],
      );
      final a = p.rows[0].customer!;
      expect(a.transportLocations, ['住所A', '住所C']);
      expect(a.transportLocationLabels, ['自宅', '母職場']);
      expect(a.usualPickup, const PickupChoice.location(1));
      final b = p.rows[1].customer!;
      expect(b.usualPickup, isNull, reason: '住所の無い送迎場所2を選んでいる');
      expect(p.rows[1].warnings.join(), contains('ふだんのお迎え先「2」'));
      expect(p.rows[1].warnings.join(), contains('呼び名「学校」は使いません'));
    });

    test('解釈できない値は未設定にして知らせる', () {
      final p = svc.parse(
        fileName: 'p.csv',
        bytes: csv([
          kCustomerImportAllHeaders,
          [...row16('不明 太郎', ['住所A']), '自宅', '', '', '公園'],
        ]),
        existingCustomers: const [],
      );
      expect(p.rows.single.isValid, isTrue);
      expect(p.rows.single.customer!.usualPickup, isNull);
      expect(p.rows.single.warnings.join(), contains('解釈できない'));
    });

    test('足した列が無い 16 列のファイルも今までどおり取り込める（列の注意も出さない）', () {
      final bytes =
          File('test/fixtures/linkday_customer_sample.xlsx').readAsBytesSync();
      final p = svc.parse(
          fileName: 's.xlsx', bytes: bytes, existingCustomers: const []);
      expect(p.headers, kCustomerImportHeaders);
      expect(p.headerWarnings, isEmpty);
      expect(p.validRows, 10);
      expect(p.rows.any((r) => r.hasPickupColumns), isFalse);
      expect(p.rows.first.customer!.usualPickup, isNull);
    });

    test('16 列のファイルで上書きしても、登録済みの呼び名とふだんのお迎え先は残る', () async {
      await CustomerService.instance.addCustomer(Customer(
        id: 'keep-pickup',
        name: '山田 太郎',
        nameKana: 'ヤマダ タロウ',
        recipientCertNumber: '1234567890',
        // 正本の山田は ['北海道帯広市東1条南3丁目', '帯広駅前']（並びを入れ替えて登録）
        transportLocations: ['帯広駅前', '北海道帯広市東1条南3丁目'],
        transportLocationLabels: ['駅', '自宅'],
        usualPickupIndex: 1,
      ));
      final bytes =
          File('test/fixtures/linkday_customer_sample.xlsx').readAsBytesSync();
      final p = svc.parse(fileName: 's.xlsx', bytes: bytes);
      await svc.execute(p,
          resolveDuplicate: (row) async => row.customer!.name == '山田 太郎'
              ? DuplicateAction.overwrite
              : DuplicateAction.skip);
      final after = CustomerService.instance.getCustomerById('keep-pickup')!;
      expect(after.transportLocations, ['北海道帯広市東1条南3丁目', '帯広駅前']);
      // 住所の一致で付け替える（呼び名と、ふだんのお迎え先＝自宅）
      expect(after.transportLocationLabels, ['自宅', '駅']);
      expect(after.usualPickup, const PickupChoice.location(0));
    });

    test('20 列のファイルで上書きすると、ファイルの内容になる', () async {
      await CustomerService.instance.addCustomer(Customer(
        id: 'replace-pickup',
        name: '上書 太郎',
        nameKana: 'ウワガキ',
        transportLocations: ['住所A'],
        transportLocationLabels: ['古い呼び名'],
        usualPickupIndex: 0,
      ));
      final p = svc.parse(
          fileName: 'p.csv',
          bytes: csv([
            kCustomerImportAllHeaders,
            [...row16('上書 太郎', ['住所A']), '', '', '', 'お迎えなし'],
          ]));
      await svc.execute(p, resolveDuplicate: (_) async => DuplicateAction.overwrite);
      final after = CustomerService.instance.getCustomerById('replace-pickup')!;
      expect(after.transportLabel(0), isNull);
      expect(after.usualPickup, const PickupChoice.none());
    });
  });

  group('書き出し', () {
    test('20 列で書き出し、取り込み直すと同じ', () {
      final src = [
        Customer(
          name: '往復 一郎',
          nameKana: 'オウフク',
          transportLocations: ['住所A', '住所B', '住所C'],
          transportLocationLabels: ['自宅', '五中', null],
          usualPickupIndex: 1,
        ),
        Customer(
          name: '往復 二郎',
          nameKana: 'オウフク',
          transportLocations: ['住所A'],
          usualNoPickup: true,
        ),
        Customer(name: '往復 三郎', nameKana: 'オウフク', transportLocations: ['住所A']),
      ];
      for (final bytes in [
        CustomerExportService.instance.exportCustomersXlsx(src),
        CustomerExportService.instance.exportCustomersCsv(src),
      ]) {
        final p = svc.parse(
            fileName: bytes[0] == 0xEF ? 'e.csv' : 'e.xlsx',
            bytes: bytes,
            existingCustomers: const []);
        expect(p.headers, kCustomerImportAllHeaders);
        final c = [for (final r in p.rows) r.customer!];
        expect(c[0].transportLocationLabels, ['自宅', '五中', null]);
        expect(c[0].usualPickup, const PickupChoice.location(1));
        expect(c[1].usualPickup, const PickupChoice.none());
        expect(c[2].usualPickup, isNull);
      }
    });
  });
}
