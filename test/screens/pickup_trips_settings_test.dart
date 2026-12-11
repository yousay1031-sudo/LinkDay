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

/// お迎えの便の数字（2026-12-02。設定で調整できる）
///
/// 同じ便にまとめる時刻の幅（20 分）・着いてから待たせてよい時間（15 分）・
/// 車が戻ってから次に出られるまでの時間（40 分）・車 1 台あたりの便の上限（2 便）
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_trips_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  test('最初の値。項目の無い古い設定も最初の値。範囲の外は端に丸める。保存の形で往復する', () {
    final d = AppSettings();
    expect([d.tripWindowMinutes, d.maxWaitMinutes, d.vehicleTurnaroundMinutes, d.maxTripsPerVehicle],
        [20, 15, 40, 2]);
    final old = AppSettings.fromFirestore(const {'facilityName': 'x'});
    expect([old.tripWindowMinutes, old.maxWaitMinutes, old.vehicleTurnaroundMinutes, old.maxTripsPerVehicle],
        [20, 15, 40, 2]);
    final odd = AppSettings(
        tripWindowMinutes: 1, maxWaitMinutes: 999, vehicleTurnaroundMinutes: 0, maxTripsPerVehicle: 9);
    expect([odd.tripWindowMinutes, odd.maxWaitMinutes, odd.vehicleTurnaroundMinutes, odd.maxTripsPerVehicle],
        [5, 90, 10, 5]);
    final s = AppSettings(tripWindowMinutes: 30, maxTripsPerVehicle: 3);
    final back = AppSettings.fromFirestore(s.toFirestoreData());
    expect([back.tripWindowMinutes, back.maxTripsPerVehicle], [30, 3]);
    // 車の台数を変えても残る
    expect(s.adjustedForVehicleCount(3).tripWindowMinutes, 30);
  });

  testWidgets('設定画面: 4 つの数字に、何に効くかの 1 行。＋で保存（押せる範囲 48）', (t) async {
    await t.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      await FakeBackend.attachWithStaff();
    });
    await t.binding.setSurfaceSize(const Size(390, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await openAllFolds(t, 'settings');
    await t.pump(const Duration(milliseconds: 500));
    expect(t.takeException(), isNull);
    const values = {'tripWindow': '20 分', 'maxWait': '15 分', 'turnaround': '40 分', 'maxTrips': '2 便'};
    for (final MapEntry(key: id, value: v) in values.entries) {
      expect(t.widget<Text>(find.byKey(Key('settingsTripValue_$id'))).data, v);
      expect((t.widget<Text>(find.byKey(Key('settingsTripHelp_$id'))).data ?? '').isNotEmpty, isTrue);
      for (final k in ['settingsTripMinus_$id', 'settingsTripPlus_$id']) {
        expect(t.getSize(find.byKey(Key(k))).height, greaterThanOrEqualTo(48), reason: k);
        expect(t.getSize(find.byKey(Key(k))).width, greaterThanOrEqualTo(48), reason: k);
      }
    }
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('settingsTripPlus_tripWindow')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump(const Duration(milliseconds: 100));
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('settingsTripMinus_maxTrips')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump(const Duration(milliseconds: 100));
    expect(t.widget<Text>(find.byKey(const Key('settingsTripValue_tripWindow'))).data, '25 分');
    expect(t.widget<Text>(find.byKey(const Key('settingsTripValue_maxTrips'))).data, '1 便');
    // 1 便が下限なので、それ以上は減らせない
    expect(t.widget<IconButton>(find.byKey(const Key('settingsTripMinus_maxTrips'))).onPressed, isNull);
    final stored = await t.runAsync(() async => (await FacilityContext.instance
            .col(FsPaths.settings)
            .doc(FsPaths.settingsDocId)
            .get())
        .data());
    expect(stored!['tripWindowMinutes'], 25);
    expect(stored['maxTripsPerVehicle'], 1);
    expect(stored['vehicleTurnaroundMinutes'], 40);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await FakeBackend.detach();
    });
  });

  testWidgets('設定画面: 「待ち時間が長すぎる児童は乗せない」は最初は切。説明の 1 行。押して保存', (t) async {
    await t.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      await FakeBackend.attachWithStaff();
    });
    expect(AppSettings().dropLongWaitTrips, isFalse);
    expect(AppSettings.fromFirestore(const {'facilityName': 'x'}).dropLongWaitTrips, isFalse);
    await t.binding.setSurfaceSize(const Size(390, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await openAllFolds(t, 'settings');
    await t.pump(const Duration(milliseconds: 500));
    final sw = find.byKey(const Key('settingsTripDropLongWait'));
    expect(t.widget<SwitchListTile>(sw).value, isFalse);
    expect(t.getSize(sw).height, greaterThanOrEqualTo(48));
    expect((t.widget<Text>(find.byKey(const Key('settingsTripHelp_dropLongWait'))).data ?? '')
        .contains('乗れていない児童'), isTrue);
    await t.ensureVisible(sw);
    await t.runAsync(() async {
      await t.tap(sw);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump(const Duration(milliseconds: 100));
    expect(t.widget<SwitchListTile>(sw).value, isTrue);
    final stored = await t.runAsync(() async => (await FacilityContext.instance
            .col(FsPaths.settings)
            .doc(FsPaths.settingsDocId)
            .get())
        .data());
    expect(stored!['dropLongWaitTrips'], isTrue);
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await FakeBackend.detach();
    });
  });
}
