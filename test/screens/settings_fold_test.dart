import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/screens/settings_screen.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 設定: 欄ごとに折りたためる（2026-12-11）。
/// はじめはすべて閉じる・閉じていても今の値が分かる・開いた欄は端末に覚える・
/// 閉じても入力途中の値は消えず「保存していない変更あり」と出る。
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_settings_fold_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
    await FakeBackend.attachWithStaff();
  });

  setUp(() {
    // 開閉の覚えはテストごとに空から
    SharedPreferences.setMockInitialValues({});
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Future<void> open(WidgetTester t, Size size) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: const SettingsScreen()));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump(const Duration(milliseconds: 500));
  }

  String summary(WidgetTester t, String id) =>
      t.widget<Text>(find.byKey(ValueKey('foldSummary_$id'))).data!;

  Future<void> tapHead(WidgetTester t, String id) async {
    final f = find.byKey(ValueKey('fold_$id'));
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await t.pump(const Duration(milliseconds: 100));
  }

  final maxField = find.widgetWithText(TextFormField, '1日の最大利用者数');

  for (final w in [390.0, 820.0, 1280.0]) {
    testWidgets('幅 $w: はじめはすべて閉じ、見出しに今の値が短く出る（はみ出し・押せる範囲）', (t) async {
      await open(t, Size(w, 2400));
      expect(t.takeException(), isNull);
      expect(find.byKey(const Key('settingsOpenAll')), findsOneWidget);
      expect(find.byKey(const Key('settingsCloseAll')), findsOneWidget);
      // 中身は見えない（閉じている）
      expect(maxField, findsNothing);
      expect(find.byKey(const Key('settingsDropoffEnabled')), findsNothing);
      final s = SettingsService.instance.getSettings();
      expect(summary(t, 'hours'), contains('1日の最大利用者数 ${s.maxStudentsPerDay}名'));
      expect(summary(t, 'dropoff'), startsWith('帰りのお送り：'));
      expect(summary(t, 'slotTtl'), contains('時間で締め切り'));
      expect(summary(t, 'lineAuto'), startsWith('自動送信：'));
      expect(summary(t, 'appInfo'), contains('データストレージ'));
      // 運転日誌の欄（2026-12-13）で 13
      expect(summary(t, 'drivingLog'), startsWith('運転日誌：'));
      // シフトと事業所の暦の欄（2026-12-14）で 15
      expect(summary(t, 'shift'), startsWith('シフト：'));
      expect(find.byType(Card), findsNWidgets(15));
      checkTapTargets(t, find.byType(SettingsScreen));
      // 見出しの高さは 48 以上
      expect(t.getSize(find.byKey(const ValueKey('fold_hours'))).height,
          greaterThanOrEqualTo(48));
      // すべて開く → すべて閉じる
      await t.tap(find.byKey(const Key('settingsOpenAll')));
      await t.pump();
      expect(maxField, findsOneWidget);
      expect(find.byKey(const ValueKey('foldSummary_hours')), findsNothing,
          reason: '開いていれば見出しの下の値は出さない');
      expect(t.takeException(), isNull);
      await t.tap(find.byKey(const Key('settingsCloseAll')));
      await t.pump();
      expect(maxField, findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('開いた欄はこの端末に覚え、次に開いたときも同じ', (t) async {
    await open(t, const Size(820, 2400));
    await tapHead(t, 'dropoff');
    expect(find.byKey(const Key('settingsDropoffEnabled')), findsOneWidget);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    final prefs = await t.runAsync(SharedPreferences.getInstance);
    expect(prefs!.getStringList('ui.settings.openSections'), ['dropoff']);
    await t.pumpWidget(const SizedBox.shrink());

    await open(t, const Size(820, 2400));
    expect(find.byKey(const Key('settingsDropoffEnabled')), findsOneWidget, reason: '覚えた欄は開く');
    expect(maxField, findsNothing, reason: 'ほかの欄は閉じたまま');
    // 事業所の設定（保存先）には開閉を書かない
    expect(SettingsService.instance.getSettings().toFirestoreData().keys,
        isNot(contains('openSections')));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('保存していない入力は、欄を閉じても消えず「保存していない変更あり」と出る', (t) async {
    await open(t, const Size(390, 2400));
    final saved = SettingsService.instance.getSettings().maxStudentsPerDay;
    final typed = '${saved + 3}';
    expect(find.byKey(const ValueKey('foldDirty_hours')), findsNothing);
    await tapHead(t, 'hours');
    await t.tap(maxField);
    await t.enterText(maxField, typed);
    await t.pump();
    expect(find.byKey(const ValueKey('foldDirty_hours')), findsOneWidget,
        reason: '開いているときも出る');
    await tapHead(t, 'hours');
    // ブラウザ（読み上げ有効）で入力の接続が開いたままなら、空の内容が送り返される
    if (t.testTextInput.hasAnyClients) {
      t.testTextInput.updateEditingValue(TextEditingValue.empty);
      await t.pump();
    }
    expect(maxField, findsNothing);
    expect(find.byKey(const ValueKey('foldDirty_hours')), findsOneWidget);
    expect(summary(t, 'hours'), contains('1日の最大利用者数 $typed名'),
        reason: '閉じていても入力中の値が分かる');
    expect(SettingsService.instance.getSettings().maxStudentsPerDay, saved, reason: 'まだ保存しない');
    await tapHead(t, 'hours');
    final ctrl = t
        .widget<EditableText>(
            find.descendant(of: maxField, matching: find.byType(EditableText)))
        .controller;
    expect(ctrl.text, typed, reason: '開き直しても入力が残る');
    // ほかの欄には印が出ない
    expect(find.byKey(const ValueKey('foldDirty_facility')), findsNothing);
    expect(find.byKey(const ValueKey('foldDirty_vehicles')), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('管理者の LINE 通知: 閉じた見出しに userId そのものは出さない', (t) async {
    await open(t, const Size(820, 2400));
    expect(summary(t, 'adminLine'), startsWith('通知先：'));
    await tapHead(t, 'adminLine');
    final id = 'U${'0' * 32}';
    await t.enterText(find.byKey(const Key('adminLineUserIdField')), id);
    await t.pump();
    await tapHead(t, 'adminLine');
    expect(summary(t, 'adminLine'), '通知先：設定済み');
    expect(find.byKey(const ValueKey('foldDirty_adminLine')), findsOneWidget);
    expect(find.textContaining('U000'), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
