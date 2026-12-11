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
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/line_automation_settings.dart';
import 'package:linkday_app/models/notification_log.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/line_automation_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/line_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';
import '../support/fold_helpers.dart';

/// 段3-0（2026-12-09）: 保護者向け LINE の土台（アプリ側）
///  - 自動送信の設定（丸め・保存。ほかの設定の項目と互いに上書きしない）
///  - 連携の状態（保護者ごと・ブロック・古い形）と、空き枠のお知らせで LINE の ID を渡さないこと
///  - 顧客の編集の LINE の欄・自動送信の設定の画面・ホームの通数の知らせ（3 つの幅）
/// LINE の ID・連絡先の印は形式だけの架空の値
const _c1 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _c2 = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Future<void> _ms(WidgetTester t, int ms) async {
  var left = ms;
  while (left > 0) {
    final step = left > 16 ? 16 : left;
    await t.pump(Duration(milliseconds: step));
    left -= step;
  }
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 40));

/// Functions が書く文書を置く（テストの保存先はルールを見ない）
Future<void> _status(String customerId, List<(String, bool)> contacts) async {
  await FacilityContext.instance.col(LineService.colLinkStatus).doc(customerId).set({
    'customerId': customerId,
    'linked': contacts.any((c) => !c.$2),
    'contactCount': contacts.length,
    'contacts': [
      for (final c in contacts)
        {'contactId': c.$1, 'linkedAt': DateTime(2026, 12, 9, 10), 'blocked': c.$2},
    ],
  });
}

Customer _kid(String id, {String? lineUserId}) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5],
      lineUserId: lineUserId,
      transportLocations: ['$id の家'],
    );

void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_line_base_');
    Hive.init(tmp.path);
    if (!Hive.isAdapterRegistered(11)) Hive.registerAdapter(NotificationLogAdapter());
    if (!Hive.isAdapterRegistered(12)) Hive.registerAdapter(NotificationStatusAdapter());
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.init();
    await VacancyNotificationService.instance.init(remoteEnabled: false);
    SlotService.instance.remoteEnabled = false;
    AppMotion.debugDisableLooping = true;
    for (final c in [
      _kid('k-two'),
      _kid('k-one'),
      _kid('k-blocked'),
      _kid('k-legacy', lineUserId: 'U${'4' * 32}'),
      _kid('k-none'),
    ]) {
      await CustomerService.instance.addCustomer(c);
    }
    await _status('k-two', [(_c1, false), (_c2, false)]);
    await _status('k-one', [(_c1, false)]);
    await _status('k-blocked', [(_c2, true)]);
    await _settle();
  });

  tearDownAll(() async {
    LineService.now = DateTime.now;
    AppMotion.debugDisableLooping = false;
    await Future.any<Object?>([Hive.close(), Future<Object?>.delayed(const Duration(seconds: 3))]);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('自動送信の設定', () {
    test('無い・おかしい値は既定値、範囲の外は丸める（Functions と同じ決まり）', () {
      expect(LineAutomationSettings.read(null), const LineAutomationSettings());
      final raw = <String, Object?>{
        'enabled': 'yes',
        'weeklyRequest': {'weekday': 9, 'time': '25:00'},
        'weeklyReminders': [
          {'weekday': 6, 'time': '9:5'},
          {'weekday': 7, 'time': '7:05'},
          {},
          {},
        ],
        'dayConfirmTime': '11:3',
        'dayConfirmResendIntervalMinutes': 3,
        'dayConfirmResendCount': 99,
        'dayConfirmChangeCutoffMinutes': 62,
        'templates': {'dayConfirm': '  ', 'policy': 'x' * 2000},
        'monthlyLimit': -5,
      };
      final s = LineAutomationSettings.read(raw);
      expect(s.enabled, isFalse);
      expect(s.weeklyRequest, const WeeklyTime(6, '19:00'));
      expect(s.weeklyReminders, hasLength(3));
      expect(s.weeklyReminders[0].time, '21:00');
      expect(s.weeklyReminders[1], const WeeklyTime(7, '07:05'));
      expect(s.dayConfirmTime, '11:00');
      expect(s.dayConfirmResendIntervalMinutes, 15);
      expect(s.dayConfirmResendCount, 3);
      expect(s.dayConfirmChangeCutoffMinutes, 60);
      expect(s.templates.dayConfirm, LineTemplates.defaults.dayConfirm);
      expect(s.templates.policy, hasLength(1000));
      expect(s.monthlyLimit, 0);
      // 保存の形を読み直すと同じ
      expect(LineAutomationSettings.read(s.toMap()), s);
    });

    test('自動送信の設定は lineAutomation の項目だけを書き、ほかの設定の保存と互いに上書きしない', () async {
      final doc = FacilityContext.instance.col(FsPaths.settings).doc(FsPaths.settingsDocId);
      await SettingsService.instance.updateSlotTtlHours(5);
      await _settle();
      const next = LineAutomationSettings(
        enabled: true,
        dayConfirmTime: '11:30',
        monthlyLimit: 4000,
        weeklyReminders: [WeeklyTime(7, '12:00')],
      );
      await LineService.instance.saveAutomation(next);
      await _settle();
      var d = (await doc.get()).data()!;
      expect(LineAutomationSettings.read(d[LineService.fieldAutomation]), next);
      expect(d['slotTtlHours'], 5);
      expect(d['updatedByStaffName'], isNotEmpty, reason: '担当者の記録を付ける');
      // ほかの設定を保存しても、自動送信の設定は消えない
      await SettingsService.instance.updateSlotTtlHours(6);
      await _settle();
      d = (await doc.get()).data()!;
      expect(d['slotTtlHours'], 6);
      expect(LineAutomationSettings.read(d[LineService.fieldAutomation]), next);
      expect(LineService.instance.automation, next);
      await LineService.instance.saveAutomation(const LineAutomationSettings());
      await _settle();
    });
  });

  group('連携の状態と空き枠のお知らせ', () {
    test('保護者ごとのつながり・ブロック・古い形・未連携を見分ける', () {
      final ls = LineService.instance;
      Customer c(String id) => CustomerService.instance.getCustomerById(id)!;
      expect(ls.stateOf(c('k-two')), LineLinkState.linked);
      expect(ls.labelOf(c('k-two')), 'LINE 連携済み（保護者 2人）');
      expect(ls.labelOf(c('k-one')), 'LINE 連携済み');
      expect(ls.stateOf(c('k-blocked')), LineLinkState.blocked);
      expect(ls.canNotify(c('k-blocked')), isFalse);
      expect(ls.stateOf(c('k-legacy')), LineLinkState.legacy);
      expect(ls.canNotify(c('k-legacy')), isTrue);
      expect(ls.stateOf(c('k-none')), LineLinkState.none);
      expect(ls.labelOf(c('k-none')), 'LINE 未連携');
    });

    test('候補は保護者ごとのつながりでも「連携済み」。送るときに LINE の ID を渡さない', () async {
      final r = await VacancyNotificationService.instance.findCandidates(
        date: DateTime(2026, 12, 10),
        absentCustomerIds: const ['k-none'],
        today: DateTime(2026, 12, 9),
      );
      final linked = {for (final c in r.linked) c.customerId: c};
      expect(linked.keys.toSet(), {'k-two', 'k-one', 'k-legacy'});
      expect(linked['k-two']!.linkLabel, 'LINE 連携済み（保護者 2人）');
      expect(linked['k-two']!.lineUserId, isNull, reason: 'アプリは生の LINE の ID を持たない');
      expect({for (final c in r.unlinked) c.customerId}, {'k-blocked'});
      final p = VacancyNotificationService.buildCallablePayload(
        dateKey: '2026-12-10',
        message: 'm',
        sourceAbsentCustomerId: 'k-none',
        settings: AppSettings(),
        targets: r.linked,
      );
      for (final x in p['recipients'] as List) {
        expect((x as Map).containsKey('lineUserId'), isFalse);
      }
    });
  });

  group('画面', () {
    Future<void> open(WidgetTester t, Widget w, Size size) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: w));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await _ms(t, 800);
    }

    Future<void> leave(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      await _ms(t, 2000);
    }

    for (final w in [390.0, 820.0, 1280.0]) {
      testWidgets('幅 $w: 顧客の編集の LINE の欄は保護者ごとに出る（LINE の ID の入力欄は無い）', (t) async {
        await open(t, CustomerEditScreen(customer: CustomerService.instance.getCustomerById('k-two')),
            Size(w, 4000));
        expect(t.takeException(), isNull);
        expect(find.text('LINE User ID'), findsNothing);
        expect(find.text('連携済み（保護者 2人）'), findsOneWidget);
        expect(find.byKey(const ValueKey('customerLineContact_0')), findsOneWidget);
        expect(find.byKey(const ValueKey('customerLineContact_1')), findsOneWidget);
        await t.ensureVisible(find.byKey(const Key('customerLineSection')));
        await _ms(t, 300);
        checkTapTargets(t, find.byKey(const Key('customerLineSection')));
        checkNoOverlap(t, [
          find.byKey(const Key('customerLineIssueCode')),
          find.byKey(const Key('customerLineUnlinkAll')),
        ]);
        await leave(t);
      });

      testWidgets('幅 $w: LINE の自動送信の設定の画面（はみ出し・押せる範囲）', (t) async {
        await open(t, const LineAutomationScreen(), Size(w, 900));
        await openAllFolds(t, 'lineAuto');
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('lineUsageCard')), findsOneWidget);
        checkTapTargets(t, find.byType(LineAutomationScreen));
        for (final k in ['lineWeeklyRequestTime', 'lineDayConfirmTime', 'lineResendCountPlus']) {
          await t.ensureVisible(find.byKey(Key(k)));
          await _ms(t, 200);
          expect(t.takeException(), isNull);
        }
        checkTapTargets(t, find.byType(LineAutomationScreen));
        await leave(t);
      });
    }

    testWidgets('設定の画面で入れた値を保存すると、丸めて保存する', (t) async {
      await open(t, const LineAutomationScreen(), const Size(820, 3000));
      await openAllFolds(t, 'lineAuto');
      await t.tap(find.byKey(const Key('lineAutoEnabled')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('lineResendCountPlus')));
      await _ms(t, 200);
      expect(find.text('2回'), findsOneWidget);
      await t.enterText(find.byKey(const Key('lineMonthlyLimit')), '99999');
      await t.enterText(find.byKey(const Key('lineTemplate_policy')), '架空の文面');
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('lineAutoSave')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await _ms(t, 600);
      final s = LineService.instance.automation;
      expect(s.enabled, isTrue);
      expect(s.dayConfirmResendCount, 2);
      expect(s.monthlyLimit, 30000, reason: '上限は 30,000 に丸める');
      expect(s.templates.policy, '架空の文面');
      final d = (await t.runAsync(() =>
          FacilityContext.instance.col(FsPaths.settings).doc(FsPaths.settingsDocId).get()))!;
      expect(LineAutomationSettings.read(d.data()![LineService.fieldAutomation]), s);
      await leave(t);
      await t.runAsync(() => LineService.instance.saveAutomation(const LineAutomationSettings()));
    });

    for (final w in [390.0, 820.0, 1280.0]) {
      testWidgets('幅 $w: ホームの LINE の通数の知らせは、上限に近い・止めたときだけ出る', (t) async {
        final month = LineService.monthKeyJst(DateTime.now());
        final ref = FacilityContext.instance.col(LineService.colUsage).doc(month);
        await t.runAsync(() => ref.set({'count': 100, 'limit': 4500}));
        await open(t, const HomeScreen(), Size(w, 900));
        expect(find.byKey(const Key('homeLineQuota')), findsNothing);
        await t.runAsync(() => ref.set({'count': 4300, 'limit': 4500, 'stoppedAt': DateTime(2026, 12, 9, 9)}));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await _ms(t, 500);
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('homeLineQuota')), findsOneWidget);
        expect(find.textContaining('上限に達したため送っていません（4300/4500通）'), findsOneWidget);
        checkTapTargets(t, find.byKey(const Key('homeLineQuota')));
        await t.runAsync(() => ref.delete());
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await leave(t);
      });
    }
  });
}
