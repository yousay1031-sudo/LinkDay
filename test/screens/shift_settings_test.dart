@Timeout(Duration(seconds: 150))
library;

import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/screens/settings_screen.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/fold_helpers.dart';

/// 設定「シフトと事業所の暦」（2026-12-14 段B0・B1）
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_shift_settings_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
    await FakeBackend.attachWithStaff();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  Future<void> tapAndWait(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.runAsync(() async {
      await t.tap(f);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump(const Duration(milliseconds: 300));
  }

  Future<Map<String, dynamic>> stored(WidgetTester t) async => (await t.runAsync(() async =>
      (await FacilityContext.instance.col(FsPaths.settings).doc(FsPaths.settingsDocId).get())
          .data()))!;

  testWidgets('シフトを使う・開所の曜日・祝日・種類を足す（保存は設定の 1 か所）', (t) async {
    SettingsService.instance.debugSetSettings(AppSettings());
    await t.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await openAllFolds(t, 'settings');
    await t.pump(const Duration(milliseconds: 500));

    final sw = find.byKey(const Key('settingsShiftEnabled'));
    expect(t.widget<SwitchListTile>(sw).value, isFalse);
    await tapAndWait(t, sw);
    expect(SettingsService.instance.getSettings().shiftEnabled, isTrue);

    // 土曜を外し、日曜を足す
    await tapAndWait(t, find.byKey(const Key('settingsOpenWeekday_6')));
    await tapAndWait(t, find.byKey(const Key('settingsOpenWeekday_7')));
    expect(SettingsService.instance.getSettings().openWeekdays, [1, 2, 3, 4, 5, 7]);

    await tapAndWait(t, find.byKey(const Key('settingsHolidayClosed')));
    expect(SettingsService.instance.getSettings().holidayClosed, isTrue);

    // 種類を足す → キーと「出勤として数える」
    await tapAndWait(t, find.byKey(const Key('settingsShiftKindAdd')));
    await t.enterText(find.byKey(const Key('settingsShiftKindLabel')), '研修');
    await tapAndWait(t, find.byKey(const Key('settingsShiftKindAddSave')));
    final k = SettingsService.instance.getSettings().shiftKinds.single;
    expect(k.label, '研修');
    expect(k.countsAsWork, isFalse);
    await tapAndWait(t, find.byKey(Key('settingsShiftKindCounts_${k.code}')));
    // 最初からある種類のキー（Y＝休）は使えない
    final keyField = find.byKey(Key('settingsShiftKindKey_${k.code}'));
    await t.enterText(keyField, 'y');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(find.text('ほかの種類で使っています'), findsOneWidget);
    await t.enterText(keyField, 't');
    await t.runAsync(() async {
      await t.testTextInput.receiveAction(TextInputAction.done);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump(const Duration(milliseconds: 300));
    final k2 = SettingsService.instance.getSettings().shiftKinds.single;
    expect(k2.key, 'T');
    expect(k2.countsAsWork, isTrue);

    final data = await stored(t);
    expect(data['shiftEnabled'], true);
    expect(data['openWeekdays'], [1, 2, 3, 4, 5, 7]);
    expect(data['holidayClosed'], true);
    expect(data['shiftKinds'], [
      {'code': k.code, 'label': '研修', 'key': 'T', 'counts': true}
    ]);

    await tapAndWait(t, find.byKey(Key('settingsShiftKindDelete_${k.code}')));
    expect(SettingsService.instance.getSettings().shiftKinds, isEmpty);
    expect(t.takeException(), isNull);
  });
}
