@Timeout(Duration(seconds: 180))
library;

import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/line_automation_settings.dart';
import 'package:linkday_app/models/notification_log.dart';
import 'package:linkday_app/models/weekly_submission.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/line_automation_screen.dart';
import 'package:linkday_app/screens/weekly_approval_screen.dart';
import 'package:linkday_app/screens/weekly_schedule_screen.dart';
import 'package:linkday_app/screens/weekly_submission_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/line_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/services/weekly_submission_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:linkday_app/widgets/request_entries.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 段3-A（2026-12-10）: 週の依頼の提出状況（アプリ側）
///  - 記録の読み取り・一覧の状態（未提出／期日を過ぎた未提出／提出済み（承認待ち）／LINE 未連携）
///  - 期日を過ぎた未提出が上・遅れ・知らせの回数・提出された中身
///  - 手での送り直し（Functions の呼び出しは差し替え）
///  - ホームの「未提出 N名」（最後の再送のあと・期日のあと。使わない設定では出さない）
///  - 設定の「週の依頼を使う」（既定は使わない）
/// 連絡先の印は形式だけの架空の値
const _c1 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _w = '2026-W51'; // 2026-12-14（月）〜19（土）

Future<void> _ms(WidgetTester t, int ms) async {
  var left = ms;
  while (left > 0) {
    final step = left > 16 ? 16 : left;
    await t.pump(Duration(milliseconds: step));
    left -= step;
  }
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 60));

Future<void> _linked(String customerId) =>
    FacilityContext.instance.col(LineService.colLinkStatus).doc(customerId).set({
      'customerId': customerId,
      'linked': true,
      'contactCount': 1,
      'contacts': [
        {'contactId': _c1, 'linkedAt': DateTime(2026, 12, 1, 10), 'blocked': false},
      ],
    });

Customer _kid(String id) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 3, 5],
      transportLocations: ['$id の家'],
    );

List<Map<String, Object?>> _days(List<bool> use) => [
      for (var i = 0; i < 6; i++)
        {
          'date': '2026-12-${14 + i}',
          'use': use[i],
          'typeId': i == 0 && use[i] ? 't5' : null,
          'typeName': i == 0 && use[i] ? '5時間' : null,
          'time': i == 2 && use[i] ? '15:30' : null,
        },
    ];

/// Functions が書く記録を置く（テストの保存先はルールを見ない）
Future<void> _rec(String cid, String status, Map<String, Object?> extra) =>
    FacilityContext.instance.col(WeeklySubmission.collection).doc('${_w}_$cid').set({
      'weekKey': _w,
      'customerId': cid,
      'customerName': '架空 $cid',
      'status': status,
      'late': false,
      'revision': 0,
      'noticeCount': 0,
      ...extra,
    });

/// 日曜 22:00（期日の日曜 21:00 のあと）
DateTime _sun22() => DateTime(2026, 12, 13, 22);

/// 土曜 20:00（依頼のあと・期日の前）
DateTime _sat20() => DateTime(2026, 12, 12, 20);

Future<void> _enable(bool on) => LineService.instance.saveAutomation(
    LineService.instance.automation.copyWith(enabled: on, weeklyEnabled: on));

void main() {
  late Directory tmp;
  final svc = WeeklySubmissionService.instance;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_weekly_');
    Hive.init(tmp.path);
    if (!Hive.isAdapterRegistered(11)) Hive.registerAdapter(NotificationLogAdapter());
    if (!Hive.isAdapterRegistered(12)) Hive.registerAdapter(NotificationStatusAdapter());
    WeeklySubmissionService.now = _sun22;
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.init();
    await VacancyNotificationService.instance.init(remoteEnabled: false);
    SlotService.instance.remoteEnabled = false;
    AppMotion.debugDisableLooping = true;
    for (final id in ['k-sub', 'k-late', 'k-wait', 'k-wait2', 'k-none']) {
      await CustomerService.instance.addCustomer(_kid(id));
    }
    for (final id in ['k-sub', 'k-late', 'k-wait', 'k-wait2']) {
      await _linked(id);
    }
    final at = DateTime(2026, 12, 12, 20, 15);
    await _rec('k-sub', 'submitted', {
      'submittedAt': at, 'days': _days([true, false, true, false, true, false]), 'revision': 1, 'noticeCount': 1,
    });
    await _rec('k-late', 'submitted', {
      'submittedAt': DateTime(2026, 12, 13, 21, 30), 'late': true,
      'days': _days([false, false, true, false, false, false]), 'revision': 2, 'noticeCount': 3,
    });
    await _rec('k-wait', 'not_submitted', {'noticeCount': 2, 'lastNoticeAt': DateTime(2026, 12, 13, 18)});
    await _rec('k-none', 'not_linked', {});
    await FacilityContext.instance
        .col(WeeklySubmissionService.colRequests)
        .doc(_w)
        .set({'weekKey': _w, 'finalReminderAt': DateTime(2026, 12, 13, 18)});
    await _settle();
  });

  tearDownAll(() async {
    WeeklySubmissionService.resetForTest();
    AppMotion.debugDisableLooping = false;
    await Future.any<Object?>([Hive.close(), Future<Object?>.delayed(const Duration(seconds: 3))]);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('設定', () {
    test('「週の依頼を使う」は既定で使わない。保存の値を読み書きする', () {
      expect(const LineAutomationSettings().weeklyEnabled, isFalse);
      expect(LineAutomationSettings.read(const {}).weeklyEnabled, isFalse);
      expect(LineAutomationSettings.read(const {'weeklyEnabled': 'yes'}).weeklyEnabled, isFalse);
      final s = LineAutomationSettings.read(const {'weeklyEnabled': true});
      expect(s.weeklyEnabled, isTrue);
      expect(s.toMap()['weeklyEnabled'], isTrue);
      expect(s.copyWith(weeklyEnabled: false).weeklyEnabled, isFalse);
    });
  });

  group('記録と一覧', () {
    test('保存の値を読む。欠けた記録は読まない', () {
      DateTime? rt(Object? v) => v is DateTime ? v : null;
      final r = WeeklySubmission.fromFirestore('x', {
        'weekKey': _w,
        'customerId': 'k',
        'status': 'submitted',
        'late': true,
        'revision': 2,
        'noticeCount': 1,
        'days': _days([true, false, true, false, false, false]),
      }, readTime: rt)!;
      expect(r.isSubmitted, isTrue);
      expect(r.late, isTrue);
      expect(r.days!.map((d) => d.text).toList().sublist(0, 3),
          ['使う・5時間', '使わない', '使う・お迎え 15:30']);
      expect(WeeklySubmission.fromFirestore('x', {'weekKey': _w}, readTime: rt), isNull);
      expect(const WeeklySubmissionDay(date: 'd', use: true).text, '使う（時間割は施設にお任せ）');
    });

    test('依頼の対象は次の週。期日は前の週の日曜 21:00（既定）', () {
      expect(svc.targetWeekKey, _w);
      expect(svc.weekKey, _w);
      expect(svc.deadline, DateTime(2026, 12, 13, 21));
      expect(svc.deadlinePassed, isTrue);
      expect(svc.finalReminderAt, isNotNull);
    });

    test('期日のあと: 期日を過ぎた未提出が上。提出済み・LINE 未連携・遅れ・知らせの回数', () {
      final rows = svc.rows();
      final byId = {for (final r in rows) r.customerId: r};
      expect(rows.take(2).map((r) => r.state).toSet(), {WeeklySubmissionState.overdue});
      expect(byId['k-wait']!.state, WeeklySubmissionState.overdue);
      expect(byId['k-wait']!.noticeCount, 2);
      expect(byId['k-wait2']!.state, WeeklySubmissionState.overdue, reason: '記録が無くてもつながっていれば未提出');
      expect(byId['k-sub']!.state, WeeklySubmissionState.submitted);
      expect(byId['k-sub']!.late, isFalse);
      expect(byId['k-late']!.late, isTrue);
      expect(byId['k-late']!.record!.revision, 2);
      expect(byId['k-none']!.state, WeeklySubmissionState.notLinked);
      expect(rows.last.state, WeeklySubmissionState.notLinked);
      expect(byId['k-wait']!.canResend, isTrue);
      expect(byId['k-sub']!.canResend, isFalse);
      expect(byId['k-none']!.canResend, isFalse);
    });

    test('期日の前は「未提出」（赤にしない）', () {
      WeeklySubmissionService.now = _sat20;
      addTearDown(() => WeeklySubmissionService.now = _sun22);
      expect(svc.deadlinePassed, isFalse);
      final byId = {for (final r in svc.rows()) r.customerId: r};
      expect(byId['k-wait']!.state, WeeklySubmissionState.notSubmitted);
    });

    test('ホームの「未提出 N名」: 使わない設定では出さない。使う設定で最後の再送のあとに出す', () async {
      expect(svc.homeUnsubmittedCount, 0, reason: '使わない設定');
      await _enable(true);
      addTearDown(() => _enable(false));
      expect(svc.homeUnsubmittedCount, 2);
    });
  });

  group('手での送り直し', () {
    tearDown(() => WeeklySubmissionService.resendCaller = (_) async => const {});

    test('Functions の結果を文にする（送った・今日はもう送った・上限）', () async {
      final calls = <String>[];
      WeeklySubmissionService.resendCaller = (cid) async {
        calls.add(cid);
        return {'sent': 1, 'skipped': 0, 'stopped': 0};
      };
      expect((await svc.resend('k-wait')).message, '知らせを送り直しました（1通）');
      expect(calls, ['k-wait']);
      WeeklySubmissionService.resendCaller = (_) async => {'sent': 0, 'skipped': 1};
      expect((await svc.resend('k-wait')).message, contains('1 日 1 回まで'));
      WeeklySubmissionService.resendCaller = (_) async => {'stopped': 1};
      expect((await svc.resend('k-wait')).message, contains('上限'));
    });
  });

  group('画面', () {
    Future<void> open(WidgetTester t, Widget w, Size size) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: w));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await _ms(t, 800);
    }

    Future<void> leave(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      await _ms(t, 2000);
    }

    String label(WidgetTester t, String id) => t
        .widget<Text>(
            find.descendant(of: find.byKey(Key('weeklyState_$id')), matching: find.byType(Text)))
        .data!;

    for (final w in [390.0, 820.0, 1280.0]) {
      testWidgets('幅 $w: 週の提出状況の一覧（状態・遅れ・知らせの回数・中身。はみ出し・押せる範囲）', (t) async {
        await open(t, const WeeklySubmissionScreen(), Size(w, 2400));
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('weeklyDisabled')), findsOneWidget, reason: '使わない設定の知らせ');
        expect(find.byKey(const Key('weeklySummary')), findsOneWidget);
        expect(label(t, 'k-wait'), '未提出（期日を過ぎた）');
        expect(label(t, 'k-sub'), '提出済み（承認待ち）');
        expect(label(t, 'k-none'), 'LINE 未連携');
        expect(find.byKey(const Key('weeklyLate_k-late')), findsOneWidget);
        expect(find.byKey(const Key('weeklyLate_k-sub')), findsNothing);
        expect(t.widget<Text>(find.byKey(const Key('weeklyDetail_k-wait'))).data, contains('知らせ 2回'));
        expect(t.widget<Text>(find.byKey(const Key('weeklyDetail_k-late'))).data, contains('2回目'));
        // 期日を過ぎた未提出が上
        final yWait = t.getTopLeft(find.byKey(const Key('weeklyRow_k-wait'))).dy;
        final ySub = t.getTopLeft(find.byKey(const Key('weeklyRow_k-sub'))).dy;
        expect(yWait, lessThan(ySub));
        expect(find.byKey(const Key('weeklyResend_k-wait')), findsOneWidget);
        expect(find.byKey(const Key('weeklyResend_k-sub')), findsNothing);
        expect(find.byKey(const Key('weeklyResend_k-none')), findsNothing);
        expect(find.byKey(const Key('weeklyOpen_k-sub')), findsOneWidget);
        checkTapTargets(t, find.byType(WeeklySubmissionScreen));
        // 提出された中身を読む
        await t.tap(find.byKey(const Key('weeklyOpen_k-sub')));
        await _ms(t, 600);
        expect(find.byKey(const Key('weeklyDetail')), findsOneWidget);
        expect(find.text('使う・5時間'), findsOneWidget);
        expect(find.text('使う・お迎え 15:30'), findsOneWidget);
        expect(find.text('使わない'), findsNWidgets(3));
        expect(t.takeException(), isNull);
        await t.tap(find.text('閉じる'));
        await _ms(t, 600);
        await leave(t);
      });

      testWidgets('幅 $w: ホームの「来週の予定：提出 N/M名・承認待ち N名」（使う設定の間は出す。未提出が期日を過ぎたら赤）', (t) async {
        await open(t, const HomeScreen(), Size(w, 1200));
        // 使わない設定: 承認待ちが残っているので出す（赤にはしない）
        expect(find.byKey(const Key('homeWeekly')), findsOneWidget);
        expect(find.byKey(const Key('homeWeeklyUnsubmitted')), findsNothing);
        await leave(t);
        await t.runAsync(() => _enable(true));
        await open(t, const HomeScreen(), Size(w, 1200));
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('homeWeekly')), findsOneWidget);
        expect(t.widget<Text>(find.byKey(const Key('homeWeeklyText'))).data,
            '来週の予定：提出 2/4名・承認待ち 2名');
        expect(find.byKey(const Key('homeWeeklyUnsubmitted')), findsOneWidget);
        expect(find.text('未提出 2名'), findsOneWidget);
        expect(find.byKey(const Key('homeWeeklyPendingApproval')), findsOneWidget);
        expect(t.getSize(find.byKey(const Key('homeWeekly'))).height, greaterThanOrEqualTo(48));
        checkTapTargets(t, find.byKey(const Key('homeWeekly')));
        // 押すと週の提出状況
        await t.tap(find.byKey(const Key('homeWeeklyText')));
        await _ms(t, 800);
        expect(find.byType(WeeklySubmissionScreen), findsOneWidget);
        await leave(t);
        // 期日の前（最後の再送の前）: 赤にしない（帯は出る）
        WeeklySubmissionService.now = _sat20;
        await t.runAsync(() => FacilityContext.instance
            .col(WeeklySubmissionService.colRequests)
            .doc(_w)
            .update({'finalReminderAt': null}));
        await t.runAsync(_settle);
        await open(t, const HomeScreen(), Size(w, 1200));
        expect(find.byKey(const Key('homeWeekly')), findsOneWidget);
        expect(find.byKey(const Key('homeWeeklyUnsubmitted')), findsNothing);
        await leave(t);
        WeeklySubmissionService.now = _sun22;
        await t.runAsync(() => FacilityContext.instance
            .col(WeeklySubmissionService.colRequests)
            .doc(_w)
            .update({'finalReminderAt': DateTime(2026, 12, 13, 18)}));
        await t.runAsync(_settle);
        await t.runAsync(() => _enable(false));
      });

      testWidgets('幅 $w: 設定の画面に「週の依頼を使う」と依頼・再送・期日・文面', (t) async {
        await open(t, const LineAutomationScreen(), Size(w, 900));
        expect(t.takeException(), isNull);
        for (final k in [
          'lineWeeklyEnabled',
          'lineWeeklyRequestWeekday',
          'lineWeeklyReminder1Time',
          'lineWeeklyDeadlineTime',
          'lineTemplate_weeklyRequest',
          'lineTemplate_weeklyReminder',
        ]) {
          await t.scrollUntilVisible(find.byKey(Key(k)), 200,
              scrollable: find.byType(Scrollable).first);
          await _ms(t, 200);
          expect(t.takeException(), isNull);
          expect(find.byKey(Key(k)), findsOneWidget);
        }
        checkTapTargets(t, find.byType(LineAutomationScreen));
        await leave(t);
      });
    }

    testWidgets('一覧から手で送り直す（確かめてから。結果を出す）', (t) async {
      await t.runAsync(() => _enable(true));
      final calls = <String>[];
      WeeklySubmissionService.resendCaller = (cid) async {
        calls.add(cid);
        return {'sent': 1};
      };
      addTearDown(() => WeeklySubmissionService.resendCaller = (_) async => const {});
      await open(t, const WeeklySubmissionScreen(), const Size(820, 2400));
      expect(find.byKey(const Key('weeklyDisabled')), findsNothing);
      await t.tap(find.byKey(const Key('weeklyResend_k-wait')));
      await _ms(t, 400);
      expect(calls, isEmpty, reason: '確かめる前は送らない');
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('weeklyResendConfirm')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await _ms(t, 600);
      expect(calls, ['k-wait']);
      expect(find.text('知らせを送り直しました（1通）'), findsOneWidget);
      await leave(t);
      await t.runAsync(() => _enable(false));
    });

    testWidgets('人数が 0 でも、使う設定の間はホームに出す。使わない設定で承認待ちも無ければ出さない', (t) async {
      // 記録の無い週（12/21〜）を依頼の対象にする。期日（12/20 21:00）の前
      WeeklySubmissionService.now = () => DateTime(2026, 12, 19, 20);
      await t.runAsync(() async {
        await svc.showWeek('2026-W52');
        await _settle();
      });
      expect(svc.weekKey, svc.targetWeekKey);
      await open(t, const HomeScreen(), const Size(390, 1200));
      expect(find.byKey(const Key('homeWeekly')), findsNothing, reason: '使わない設定・承認待ちなし');
      await leave(t);
      await t.runAsync(() => _enable(true));
      await open(t, const HomeScreen(), const Size(390, 1200));
      expect(t.takeException(), isNull);
      expect(t.widget<Text>(find.byKey(const Key('homeWeeklyText'))).data,
          '来週の予定：提出 0/4名・承認待ち 0名');
      expect(find.byKey(const Key('homeWeeklyUnsubmitted')), findsNothing, reason: '期日の前');
      expect(find.byKey(const Key('homeWeeklyPendingApproval')), findsNothing);
      await leave(t);
      await t.runAsync(() async {
        await _enable(false);
        WeeklySubmissionService.now = _sun22;
        await svc.showWeek(_w);
        await _settle();
      });
      expect(svc.weekKey, _w);
    });

    testWidgets('週を渡して開くとその週を出し、閉じると依頼の対象の週に戻る', (t) async {
      await open(t, const WeeklySubmissionScreen(weekKey: '2026-W50'), const Size(820, 2400));
      await t.runAsync(_settle);
      await _ms(t, 200);
      expect(svc.weekKey, '2026-W50');
      expect(find.byKey(const Key('weeklyLate_k-late')), findsNothing, reason: '前の週の記録は無い');
      await leave(t);
      await t.runAsync(_settle);
      await _ms(t, 200);
      expect(svc.weekKey, _w);
    });

    testWidgets('週間利用計画の上に「保護者の提出状況」「申請の承認」。表示している週を開く', (t) async {
      await t.runAsync(() => _enable(true));
      await open(t, const WeeklyScheduleScreen(), const Size(390, 1400));
      await t.runAsync(_settle);
      await _ms(t, 400);
      expect(t.takeException(), isNull);
      expect(find.byKey(const Key('planWeeklyEntries')), findsOneWidget);
      checkTapTargets(t, find.byKey(const Key('planWeeklyEntries')));
      for (final k in ['planWeeklySubmissions', 'planWeeklyApproval']) {
        expect(t.getSize(find.byKey(Key(k))).height, greaterThanOrEqualTo(48));
      }
      await t.tap(find.byKey(const Key('planWeeklyApproval')));
      await t.runAsync(_settle);
      await _ms(t, 800);
      expect(find.byType(WeeklyApprovalScreen), findsOneWidget);
      // 週間利用計画は実の時計で来週を開く。その週を開いている
      final planWeek = WeekUtil.weekKeyFromDate(
          WeekUtil.nextWeekStart(WeekUtil.weekStartFromDate(DateTime.now())));
      expect(svc.weekKey, planWeek);
      await leave(t);
      await t.runAsync(_settle);
      await _ms(t, 200);
      expect(svc.weekKey, _w, reason: '閉じたら依頼の対象の週に戻る');
      await t.runAsync(() => _enable(false));
    });

    testWidgets('週間利用計画: 人数は依頼の対象の週を表示しているときに出す', (t) async {
      await t.runAsync(() => _enable(true));
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: WeeklyRequestButtons(weekKey: _w))));
      await _ms(t, 400);
      expect(t.widget<Text>(find.byKey(const Key('planWeeklySubmissionsText'))).data,
          '保護者の提出状況　提出 2/4名・未提出 2名');
      expect(t.widget<Text>(find.byKey(const Key('planWeeklyApprovalText'))).data,
          '申請の承認　承認待ち 2名');
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: WeeklyRequestButtons(weekKey: '2026-W50'))));
      await _ms(t, 400);
      expect(t.widget<Text>(find.byKey(const Key('planWeeklySubmissionsText'))).data, '保護者の提出状況');
      expect(t.widget<Text>(find.byKey(const Key('planWeeklyApprovalText'))).data, '申請の承認');
      await leave(t);
      await t.runAsync(() => _enable(false));
    });

    testWidgets('当日の確認を使わない設定で記録も無ければ、当日の確認の帯は出さない', (t) async {
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.lightTheme,
          home: const Scaffold(body: PickupConfirmBanner(keyPrefix: 'x'))));
      await _ms(t, 200);
      expect(find.byKey(const Key('xPickupConfirm')), findsNothing);
      await leave(t);
    });

    testWidgets('前の週に切り替えられる。来週より先には進めない', (t) async {
      await open(t, const WeeklySubmissionScreen(), const Size(820, 2400));
      expect(t.widget<IconButton>(find.byKey(const Key('weeklyNext'))).onPressed, isNull);
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('weeklyPrev')));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await _ms(t, 400);
      expect(svc.weekKey, '2026-W50');
      expect(find.byKey(const Key('weeklyLate_k-late')), findsNothing, reason: '前の週の記録は無い');
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('weeklyNext')));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await _ms(t, 400);
      expect(svc.weekKey, _w);
      await leave(t);
    });

    testWidgets('設定の画面で「週の依頼を使う」を入れて保存できる', (t) async {
      await open(t, const LineAutomationScreen(), const Size(820, 3000));
      await t.ensureVisible(find.byKey(const Key('lineWeeklyEnabled')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('lineWeeklyEnabled')));
      await _ms(t, 200);
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('lineAutoSave')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await _ms(t, 600);
      expect(LineService.instance.automation.weeklyEnabled, isTrue);
      expect(LineService.instance.automation.enabled, isFalse, reason: '自動送信の大元は別の切り替え');
      await leave(t);
      await t.runAsync(() => LineService.instance.saveAutomation(const LineAutomationSettings()));
    });
  });
}
