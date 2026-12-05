@Timeout(Duration(seconds: 150))
library;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/screens/school_times_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 学校の下校時刻の画面（段2 の 1）。3 つの幅で、はみ出し・重なりが無く、押せる範囲は 48 以上
void main() {
  Future<void> setup(WidgetTester t) => t.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        await FakeBackend.attachWithStaff();
        await CustomerService.instance.addCustomer(Customer(
            id: 'c1', name: '架空 一', nameKana: 'カクウ イチ', school: '架空第一小学校', grade: '小2'));
        await CustomerService.instance.addCustomer(Customer(
            id: 'c2',
            name: '架空 二',
            nameKana: 'カクウ ニ',
            school: '検証用のとても長い名前の架空の義務教育学校（前期課程・後期課程）',
            grade: '中1'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

  for (final w in [390.0, 820.0, 1280.0]) {
    testWidgets('幅 $w: 学校の一覧 → 表を開いて時刻を入れて保存', (t) async {
      await setup(t);
      addTearDown(() => t.runAsync(FakeBackend.detach));
      await t.binding.setSurfaceSize(Size(w, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(const MaterialApp(home: SchoolTimesScreen()));
      await t.pump(const Duration(milliseconds: 300));
      expect(t.takeException(), isNull);
      // 児童に入っている学校は、登録していなくても出る
      expect(find.byKey(const ValueKey('schoolRow_架空第一小学校')), findsOneWidget);
      expect(find.textContaining('未登録'), findsNWidgets(2));
      checkTapTargets(t, find.byType(SchoolTimesScreen));
      checkNoOverlap(t, [
        find.byKey(const Key('schoolGlobalOffsetMinus')),
        find.byKey(const Key('schoolGlobalOffsetValue')),
        find.byKey(const Key('schoolGlobalOffsetPlus')),
      ]);

      await t.runAsync(() async {
        await t.tap(find.byKey(const ValueKey('schoolRow_架空第一小学校')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await t.pumpAndSettle();
      expect(find.byType(SchoolEditScreen), findsOneWidget);
      expect(t.takeException(), isNull);
      checkTapTargets(t, find.byType(SchoolEditScreen));

      // 型を足す
      await t.tap(find.byKey(const Key('schoolTypeAdd')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('askTextField')), '短縮');
      await t.tap(find.byKey(const Key('askTextOk')));
      await t.pumpAndSettle();
      expect(find.text('短縮'), findsWidgets);

      // 5時間の下校時刻を入れる
      final btn = find.byKey(const ValueKey('schoolTime_all_t5'));
      await t.ensureVisible(btn);
      await t.tap(btn);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('clockPickOk')));
      await t.pumpAndSettle();
      expect(find.text('下校 14:30'), findsOneWidget);

      // 学年のまとまりを足す（2 つ目は対象の学年を選ぶ）
      await t.ensureVisible(find.byKey(const Key('schoolBandAdd')));
      await t.tap(find.byKey(const Key('schoolBandAdd')));
      await t.pumpAndSettle();
      final g1 = find.byKey(const ValueKey('schoolBandGrade_b2_小1'));
      await t.ensureVisible(g1);
      await t.tap(g1);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      checkTapTargets(t, find.byType(SchoolEditScreen));

      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('schoolSave')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await t.pumpAndSettle();
      final s = SchoolService.instance.byName('架空第一小学校')!;
      expect(s.dismissalOf('小2', 't5'), '14:30');
      expect(s.dismissalOf('小1', 't5'), isNull, reason: '小1 は 2 つ目のまとまり（時刻はまだ空）');
      expect([for (final x in s.types) x.name], ['4時間', '5時間', '6時間', '短縮']);
      expect(t.takeException(), isNull);
    });
  }
}
