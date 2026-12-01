import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/customer_export_service.dart';
import 'package:linkday_app/services/customer_import_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/name_search.dart';

/// 取り込みの確かめ（2026-12-01。直していない。いまの動きを記録する）
///
/// 1. 利用曜日に日曜を含む児童
/// 2. 月間支給量が空のとき
/// 3. 姓と名の間に空白が無い名簿（例: 山田太郎）
void main() {
  final svc = CustomerImportService.instance;

  Uint8List csv(List<List<String>> rows) =>
      Uint8List.fromList(utf8.encode(rows.map((r) => r.join(',')).join('\n')));

  List<String> row(String name, String kana,
          {String monthly = '23', String days = '月水'}) =>
      [name, kana, '', '', '', '保護者', '090', '', '', '', monthly, days, '住所A', '', '', ''];

  ParsedCustomerRow parseOne(List<String> r) => svc
      .parse(
          fileName: 'f.csv',
          bytes: csv([kCustomerImportHeaders, r]),
          existingCustomers: const [])
      .rows
      .single;

  group('1. 日曜を含む利用曜日', () {
    test('取り込める（日 → 7）。警告は出ない', () {
      final r = parseOne(row('日曜 太郎', 'ニチヨウ タロウ', days: '月・日'));
      expect(r.isValid, isTrue);
      expect(r.customer!.regularDays, [1, 7]);
      expect(r.warnings.where((w) => w.contains('曜日')), isEmpty);
    });

    test('週間利用計画は日曜にも予定を作る', () {
      final c = parseOne(row('日曜 太郎', 'ニチヨウ タロウ', days: '日')).customer!;
      final w = WeeklyScheduleService.buildFromRegularDays(
          DateTime(2026, 11, 30), '2026-W49', [c]);
      expect(w.slotForDay(7)!.entries.map((e) => e.customerId), [c.id]);
    });

    test('表示の曜日（regularDayLabels）に「日」が出る（2026-12-01 に直した）', () {
      final c = parseOne(row('日曜 太郎', 'ニチヨウ タロウ', days: '月・日')).customer!;
      expect(c.regularDayLabels, ['月', '日']);
    });

    test('書き出しには「日」が出る', () {
      final c = parseOne(row('日曜 太郎', 'ニチヨウ タロウ', days: '月・日')).customer!;
      expect(CustomerExportService.customerToRow(c)[11], '月,日');
    });
  });

  group('2. 月間支給量が空', () {
    test('空なら 23 になる（警告は出ない）', () {
      final r = parseOne(row('空欄 花子', 'クウラン ハナコ', monthly: ''));
      expect(r.customer!.monthlyAvailableDays, 23);
      expect(r.warnings.where((w) => w.contains('支給量')), isEmpty);
    });

    test('解釈できない値も 23（こちらは警告が出る）', () {
      final r = parseOne(row('空欄 花子', 'クウラン ハナコ', monthly: '未定'));
      expect(r.customer!.monthlyAvailableDays, 23);
      expect(r.warnings.join(), contains('23 を使用'));
    });

    test('空のまま残す選び方は、いまは無い（項目が数の必須項目で、読むときも空は 23）', () {
      final back = Customer.fromFirestore('x', const {'name': 'x', 'nameKana': 'x'});
      expect(back.monthlyAvailableDays, 23);
    });
  });

  group('3. 姓と名の間に空白が無い名簿', () {
    test('取り込める。重複の判定は空白を無視する（「山田太郎」と「山田 太郎」は同じ人の候補）', () {
      final p = svc.parse(
        fileName: 'f.csv',
        bytes: csv([kCustomerImportHeaders, row('山田太郎', 'ヤマダタロウ')]),
        existingCustomers: [
          Customer(id: 'e1', name: '山田 太郎', nameKana: 'ヤマダ タロウ'),
        ],
      );
      expect(p.rows.single.isValid, isTrue);
      expect(p.rows.single.duplicate?.existing.id, 'e1');
    });

    test('検索: 姓・名・ふりがなの一部、空白の有無のどれでも見つかる', () {
      for (final q in ['山田', '太郎', '山田 太郎', 'やまだ', 'たろう', 'ヤマダ　タロウ']) {
        expect(NameSearch.matches(q, name: '山田太郎', kana: 'ヤマダタロウ'), isTrue,
            reason: q);
      }
    });

    test('並び: ふりがなの順。空白の有る人と無い人が混ざると、同じ姓では空白の有る人が先になる',
        () {
      final kana = ['ヤマダアキラ', 'ヤマダ ワタル', 'ヤマグチ ケン', 'ヤマダタロウ']
        ..sort((a, b) => a.compareTo(b));
      expect(kana, ['ヤマグチ ケン', 'ヤマダ ワタル', 'ヤマダアキラ', 'ヤマダタロウ'],
          reason: '「ヤマダ ワタル」が「ヤマダアキラ」より先（空白の文字が先に並ぶ）');
      // 名簿がすべて空白なし（またはすべて空白あり）なら、五十音の順で困らない
      final none = ['ヤマダワタル', 'ヤマダアキラ', 'ヤマグチケン']..sort();
      expect(none, ['ヤマグチケン', 'ヤマダアキラ', 'ヤマダワタル']);
    });

    test('ふりがなが空の名簿は氏名（漢字）で補うので、ふりがなの順にならない', () {
      final r = parseOne(row('山田太郎', ''));
      expect(r.customer!.nameKana, '山田太郎');
      expect(r.warnings.join(), contains('ふりがなが空'));
    });
  });

  group('4. ふだんのお迎え先の列（2026-12-01 の報告のため）', () {
    test('書ける値: 1〜3（全角も）・送迎場所1〜3・呼び名・お迎えなし／なし／無し／送迎なし', () {
      final labels = ['自宅', '五中', '母職場'];
      Object? p(String v) => CustomerImportService.parseUsualPickup(v, labels);
      expect([p('1'), p('２'), p('送迎場所3'), p('五中'), p(' 母職場 ')], [0, 1, 2, 1, 2]);
      for (final v in ['お迎えなし', 'なし', '無し', '送迎なし', 'お迎え なし']) {
        expect(p(v), UsualPickupParse.none, reason: v);
      }
      // 解釈できない（未設定にして注意を出す）
      for (final v in ['4', '0', 'お迎え無し', 'なしです', '公園']) {
        expect(p(v), isNull, reason: v);
      }
    });

    test('送迎場所が 1 つも無い児童を「お迎えなし」で取り込むと、お迎えのルートに入らない', () async {
      // 20 列（お迎え先の列あり）のファイル
      final r = svc
          .parse(
              fileName: 'f.csv',
              bytes: csv([
                kCustomerImportAllHeaders,
                [
        '自力 一郎', 'ジリキ', '', '', '', '保護者', '090', '', '', '', '23', '月',
        '', '', '', '', '', '', '', 'お迎えなし',
              ]
              ]),
              existingCustomers: const [])
          .rows
          .single;
      final c = r.customer!;
      expect(c.transportLocations, isEmpty);
      expect(c.usualPickup, const PickupChoice.none());
      expect(r.warnings.join(), contains('送迎場所1 が空です'), reason: '注意は今までどおり出る');
      final none = Customer(
          id: 'none', name: '自力 一郎', nameKana: 'ジリキ', usualNoPickup: true);
      final noSetting = Customer(id: 'blank', name: '未設定 次郎', nameKana: 'ミセッテイ');
      PickupChoice pick(Customer x) => WeeklyScheduleService.resolvePickup(x, null);
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-02',
        customers: [none, noSetting],
        type: TransportType.pickup,
        pickupChoices: {for (final x in [none, noSetting]) x.id: pick(x)},
      );
      final ids = {for (final rt in routes) ...rt.stops.map((s) => s.customerId)};
      expect(ids, {'blank'}, reason: 'お迎えなしは入らない。未設定は今までどおり入る（住所未登録）');
    });
  });
}
