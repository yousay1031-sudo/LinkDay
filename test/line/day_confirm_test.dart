@Timeout(Duration(seconds: 180))
library;

import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/attendance_record.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/line_automation_settings.dart';
import 'package:linkday_app/models/notification_log.dart';
import 'package:linkday_app/models/pickup_confirmation.dart';
import 'package:linkday_app/screens/customer_edit_screen.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/line_automation_screen.dart';
import 'package:linkday_app/screens/next_day_booking_screen.dart';
import 'package:linkday_app/screens/pickup_confirm_screen.dart';
import 'package:linkday_app/screens/transport_screen.dart';
import 'package:linkday_app/services/attendance_service.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/line_service.dart';
import 'package:linkday_app/services/pickup_confirm_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';
import '../support/fold_helpers.dart';

/// 段3-C（2026-12-10）: 利用当日の確認（アプリ側）
///  - 記録の読み取り・一覧の状態（送る前／送った／再送した／はい／中止／電話待ち／LINE 未連携）
///  - 「電話で確認した」「電話で中止」（担当者の記録付き。中止は予定をお休み・出席を欠席に）
///  - 当日の確認を送る保護者の選び直し
///  - 一覧の画面・ホームの印・送迎計画の知らせ（3 つの幅）、設定の新しい項目
/// 連絡先の印は形式だけの架空の値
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

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 60));

Future<void> _status(String customerId, List<(String, bool)> contacts) async {
  await FacilityContext.instance.col(LineService.colLinkStatus).doc(customerId).set({
    'customerId': customerId,
    'linked': contacts.any((c) => !c.$2),
    'contactCount': contacts.length,
    'contacts': [
      for (var i = 0; i < contacts.length; i++)
        {
          'contactId': contacts[i].$1,
          'linkedAt': DateTime(2026, 12, 1 + i, 10),
          'blocked': contacts[i].$2,
        },
    ],
  });
}

Customer _kid(String id, {String? lineUserId}) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4, 5, 6, 7],
      lineUserId: lineUserId,
      transportLocations: ['$id の家'],
    );

String get _today => PickupConfirmService.instance.todayKey;

/// Functions が書く記録を置く（テストの保存先はルールを見ない）
Future<void> _rec(String cid, String status, Map<String, Object?> extra) =>
    FacilityContext.instance
        .col(PickupConfirmation.collection)
        .doc(PickupConfirmation.docId(_today, cid))
        .set({
      'date': _today,
      'customerId': cid,
      'customerName': '架空 $cid',
      'status': status,
      ...extra,
    });

void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_day_confirm_');
    Hive.init(tmp.path);
    if (!Hive.isAdapterRegistered(11)) Hive.registerAdapter(NotificationLogAdapter());
    if (!Hive.isAdapterRegistered(12)) Hive.registerAdapter(NotificationStatusAdapter());
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.init();
    await VacancyNotificationService.instance.init(remoteEnabled: false);
    SlotService.instance.remoteEnabled = false;
    AppMotion.debugDisableLooping = true;
    for (final id in ['k-sent', 'k-yes', 'k-cancel', 'k-wait', 'k-before', 'k-none', 'k-resent', 'k-two', 'k-phone']) {
      await CustomerService.instance.addCustomer(_kid(id));
    }
    await CustomerService.instance.addCustomer(_kid('k-legacy', lineUserId: 'U${'4' * 32}'));
    for (final id in ['k-sent', 'k-yes', 'k-cancel', 'k-wait', 'k-before', 'k-resent', 'k-phone']) {
      await _status(id, [(_c1, false)]);
    }
    await _status('k-two', [(_c1, false), (_c2, false)]);
    final at = DateTime.now();
    await _rec('k-sent', 'sent', {'pickupTime': '14:40', 'sendCount': 1, 'firstSentAt': at, 'lastSentAt': at});
    await _rec('k-resent', 'resent', {'sendCount': 2, 'firstSentAt': at, 'lastSentAt': at});
    await _rec('k-yes', 'yes', {'pickupTime': '15:00', 'sendCount': 1, 'firstSentAt': at, 'answeredAt': at});
    await _rec('k-cancel', 'cancelled', {'cancelSource': 'line', 'sendCount': 1, 'firstSentAt': at, 'answeredAt': at});
    await _rec('k-wait', 'phone_wait', {'phoneWaitReason': 'no_answer', 'sendCount': 2, 'firstSentAt': at});
    await _rec('k-none', 'not_linked', {});
    await _settle();
  });

  tearDownAll(() async {
    AppMotion.debugDisableLooping = false;
    await Future.any<Object?>([Hive.close(), Future<Object?>.delayed(const Duration(seconds: 3))]);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('記録と一覧', () {
    test('保存の値を読む。知らない状態・欠けた記録は読まない', () {
      DateTime? rt(Object? v) => v is DateTime ? v : null;
      final r = PickupConfirmation.fromFirestore('x', {
        'date': '2026-12-10',
        'customerId': 'k',
        'status': 'phone_wait',
        'phoneWaitReason': 'quota',
        'staffAction': {'kind': 'phone_ok', 'staffName': '職員 冬子'},
      }, readTime: rt)!;
      expect(r.state, PickupConfirmState.phoneWait);
      expect(r.phoneWaitReasonLabel, '月の上限で送れませんでした');
      expect(r.staffAction!.isCancel, isFalse);
      expect(PickupConfirmation.fromFirestore('x', {'date': 'd', 'customerId': 'k', 'status': 'zzz'}, readTime: rt),
          isNull);
      expect(PickupConfirmation.fromFirestore('x', {'status': 'sent'}, readTime: rt), isNull);
      for (final s in ['sent', 'resent', 'yes', 'confirming_no', 'cancelled', 'phone_wait', 'phone_ok', 'not_linked']) {
        expect(PickupConfirmState.fromStored(s), isNotNull, reason: s);
      }
      expect(PickupConfirmState.cancelled.canCancelByPhone, isFalse);
      expect(PickupConfirmState.yes.canMarkPhoneOk, isFalse);
      expect(PickupConfirmState.phoneWait.canMarkPhoneOk, isTrue);
    });

    test('一覧: 送った・再送した・はい・中止・電話待ち・未連携・送る前を見分ける。人数を数える', () {
      final svc = PickupConfirmService.instance;
      final rows = {for (final r in svc.rows()) r.customerId: r};
      expect(rows['k-sent']!.state, PickupConfirmState.sent);
      expect(rows['k-sent']!.pickupLabel, '14:40');
      expect(rows['k-resent']!.state, PickupConfirmState.resent);
      expect(rows['k-yes']!.state, PickupConfirmState.yes);
      expect(rows['k-cancel']!.state, PickupConfirmState.cancelled);
      expect(rows['k-wait']!.state, PickupConfirmState.phoneWait);
      expect(rows['k-none']!.state, PickupConfirmState.notLinked);
      expect(rows['k-before']!.state, PickupConfirmState.beforeSend, reason: 'つながっていて記録がまだ無い');
      expect(rows['k-legacy']!.state, PickupConfirmState.notLinked);
      expect(rows['k-legacy']!.legacyOnly, isTrue, reason: '古い形の連携は当日の確認の対象外');
      expect(svc.phoneWaitCount, 1);
      expect(svc.cancelledCount, 1);
      expect(svc.cancelledToday.map((r) => r.customerId), ['k-cancel']);
      // 注意の要る順（電話待ちが先頭）
      expect(svc.rows().first.state, PickupConfirmState.phoneWait);
    });

    test('設定: 当日の確認は自動送信と当日の確認の両方が「使う」のときだけ', () async {
      final svc = PickupConfirmService.instance;
      expect(svc.enabled, isFalse, reason: '既定は使わない');
      await LineService.instance.saveAutomation(const LineAutomationSettings(dayConfirmEnabled: true));
      await _settle();
      expect(svc.enabled, isFalse, reason: '自動送信が止まっていれば使わない');
      await LineService.instance
          .saveAutomation(const LineAutomationSettings(enabled: true, dayConfirmEnabled: true));
      await _settle();
      expect(svc.enabled, isTrue);
      await LineService.instance.saveAutomation(const LineAutomationSettings());
      await _settle();
    });

    test('設定の新しい項目（当日の確認を使う・時刻の無い児童の締め切り・時刻の無い文面）を丸めて保存する', () {
      final s = LineAutomationSettings.read(const {
        'dayConfirmEnabled': true,
        'dayConfirmNoTimeCutoff': '9:05',
        'templates': {'dayConfirmNoTime': '  '},
      });
      expect(s.dayConfirmEnabled, isTrue);
      expect(s.dayConfirmNoTimeCutoff, '09:05');
      expect(s.templates.dayConfirmNoTime, LineTemplates.defaults.dayConfirmNoTime);
      expect(LineAutomationSettings.read(s.toMap()), s);
      expect(LineAutomationSettings.read(const {'dayConfirmNoTimeCutoff': '25:00'}).dayConfirmNoTimeCutoff, '13:00');
    });
  });

  group('職員の操作', () {
    test('電話で確認した: 担当者の記録付きで書く', () async {
      final svc = PickupConfirmService.instance;
      final row = svc.rows().firstWhere((r) => r.customerId == 'k-wait');
      await svc.markPhoneOk(row);
      await _settle();
      final d = (await FacilityContext.instance
              .col(PickupConfirmation.collection)
              .doc(PickupConfirmation.docId(_today, 'k-wait'))
              .get())
          .data()!;
      expect(d['status'], 'phone_ok');
      expect((d['staffAction'] as Map)['kind'], 'phone_ok');
      expect((d['staffAction'] as Map)['staffName'], FakeBackend.staffA.name);
      expect(d['updatedByStaffName'], FakeBackend.staffA.name);
      expect(svc.phoneWaitCount, 0);
    });

    test('電話で確認した: 記録の無い児童（送る前）にも付けられる（記録を作る）', () async {
      final svc = PickupConfirmService.instance;
      final row = svc.rows().firstWhere((r) => r.customerId == 'k-before');
      await svc.markPhoneOk(row);
      await _settle();
      final d = (await FacilityContext.instance
              .col(PickupConfirmation.collection)
              .doc(PickupConfirmation.docId(_today, 'k-before'))
              .get())
          .data()!;
      expect(d['status'], 'phone_ok');
      expect(d['date'], _today);
      expect(d['customerId'], 'k-before');
    });

    test('電話で中止: 予定をお休みに、出席の記録を欠席（理由付き）に、記録を中止にする', () async {
      final svc = PickupConfirmService.instance;
      final day = svc.today;
      final c = CustomerService.instance.getCustomerById('k-sent')!;
      await AttendanceService.instance.upsertRecord(AttendanceRecord(
          customerId: c.id, customerName: c.name, dateKey: AttendanceRecord.makeDateKey(day)));
      await _settle();
      final row = svc.rows().firstWhere((r) => r.customerId == 'k-sent');
      await svc.cancelByPhone(row);
      await _settle();
      final ws = WeeklyScheduleService.instance;
      expect(ws.hasWeekFor(day), isTrue, reason: '週が無ければ作ってからお休みにする');
      expect(ws.getEntriesForDate(day).any((e) => e.customerId == 'k-sent'), isFalse);
      final att = AttendanceService.instance.getRecord('k-sent', day)!;
      expect(att.status, AttendanceStatus.absent);
      expect(att.absenceReason, PickupConfirmService.phoneCancelReason);
      final d = (await FacilityContext.instance
              .col(PickupConfirmation.collection)
              .doc(PickupConfirmation.docId(_today, 'k-sent'))
              .get())
          .data()!;
      expect(d['status'], 'cancelled');
      expect((d['staffAction'] as Map)['kind'], 'phone_cancel');
      expect(svc.recordOf('k-sent')!.cancelledByPhone, isTrue);
      expect(svc.cancelledCount, 2);
      // 中止のあとは、また中止にも確認にもできない
      final again = svc.rows().firstWhere((r) => r.customerId == 'k-sent');
      expect(again.state.canCancelByPhone, isFalse);
      expect(again.state.canMarkPhoneOk, isFalse);
    });

    test('中止（電話・LINE）のあとも、中止の前のお迎えの時刻を「〜の予定でした」で見せる', () async {
      final svc = PickupConfirmService.instance;
      final ws = WeeklyScheduleService.instance;
      final day = svc.today;
      // 送る前の児童（記録なし）。予定のお迎えは 15:20
      await ws.getOrCreateSchedule(DateTime(day.year, day.month, day.day - (day.weekday - 1)),
          CustomerService.instance.getAllCustomers());
      await ws.setPickupTime(day, 'k-phone', '15:20');
      await ws.setPickupTime(day, 'k-cancel', '14:50');
      await _settle();
      var row = svc.rows().firstWhere((r) => r.customerId == 'k-phone');
      expect(row.pickupText, 'お迎え 15:20（予定）');
      await svc.cancelByPhone(row);
      await _settle();
      expect(ws.getEntriesForDate(day).any((e) => e.customerId == 'k-phone'), isFalse, reason: '予定はお休み');
      row = svc.rows().firstWhere((r) => r.customerId == 'k-phone');
      expect(row.state, PickupConfirmState.cancelled);
      expect(row.pickupText, 'お迎え 15:20 の予定でした', reason: '電話で中止（送る前）でも時刻を残す');
      // 送ったあとに電話で中止: 送った時刻（前のテストで中止済みでなければここで中止する）
      final sentRow = svc.rows().firstWhere((r) => r.customerId == 'k-sent');
      if (sentRow.state.canCancelByPhone) {
        await svc.cancelByPhone(sentRow);
        await _settle();
      }
      expect(svc.rows().firstWhere((r) => r.customerId == 'k-sent').pickupText, 'お迎え 14:40 の予定でした');
      // LINE で中止: 同じ見せ方（記録に時刻が無ければ予定の時刻）
      expect(svc.rows().firstWhere((r) => r.customerId == 'k-cancel').pickupText, 'お迎え 14:50 の予定でした');
      PickupConfirmRow line(Map<String, Object?> extra) => PickupConfirmRow(
            customerId: 'x',
            name: '架空 x',
            state: PickupConfirmState.cancelled,
            record: PickupConfirmation.fromFirestore('x', {
              'date': _today,
              'customerId': 'x',
              'status': 'cancelled',
              'cancelSource': 'line',
              'sendCount': 1,
              ...extra,
            }, readTime: (v) => v is DateTime ? v : null),
          );
      expect(line({'pickupTime': '16:00', 'firstSentAt': DateTime.now()}).pickupText, 'お迎え 16:00 の予定でした');
      expect(line({'noPickup': true, 'firstSentAt': DateTime.now()}).pickupText, 'お迎えなしの予定でした');
      expect(line({'firstSentAt': DateTime.now()}).pickupText, 'お迎えの時刻は決まっていませんでした');
      expect(svc.rows().firstWhere((r) => r.customerId == 'k-yes').pickupText, 'お迎え 15:00', reason: '中止でなければ今まで通り');
    });

    test('当日の確認を送る保護者を選ぶ（担当者の記録付き）', () async {
      final svc = PickupConfirmService.instance;
      expect(svc.confirmTargetOf('k-two'), isNull);
      await svc.setConfirmTarget('k-two', _c2);
      await _settle();
      final d = (await FacilityContext.instance.col(PickupConfirmService.colTargets).doc('k-two').get())
          .data()!;
      expect(d['contactId'], _c2);
      expect(d['customerId'], 'k-two');
      expect(d['createdByStaffName'] ?? d['updatedByStaffName'], FakeBackend.staffA.name);
      expect(svc.confirmTargetOf('k-two'), _c2);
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

    for (final w in [390.0, 820.0, 1280.0]) {
      testWidgets('幅 $w: 当日の確認の一覧（状態・時刻・電話の操作。はみ出し・押せる範囲）', (t) async {
        await open(t, const PickupConfirmScreen(), Size(w, 2400));
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('pickupDisabled')), findsOneWidget, reason: '使わない設定の知らせ');
        expect(find.byKey(const Key('pickupSummary')), findsOneWidget);
        String label(String id) => t
            .widget<Text>(find.descendant(
                of: find.byKey(Key('pickupState_$id')), matching: find.byType(Text)))
            .data!;
        expect(label('k-resent'), '再送した');
        expect(label('k-yes'), 'はい');
        expect(label('k-cancel'), '中止');
        expect(label('k-none'), 'LINE 未連携');
        expect(find.byKey(const Key('pickupVacancy_k-cancel')), findsOneWidget);
        expect(find.byKey(const Key('pickupPhoneCancel_k-cancel')), findsNothing);
        expect(find.byKey(const Key('pickupPhoneOk_k-resent')), findsOneWidget);
        expect(find.byKey(const Key('pickupPhoneOk_k-yes')), findsNothing);
        expect(find.textContaining('答えた'), findsWidgets);
        checkTapTargets(t, find.byType(PickupConfirmScreen));
        checkNoOverlap(t, [
          find.byKey(const Key('pickupPhoneOk_k-resent')),
          find.byKey(const Key('pickupPhoneCancel_k-resent')),
        ]);
        await leave(t);
      });

      testWidgets('幅 $w: ホームに「電話待ち N名」「当日の中止 N名」', (t) async {
        await open(t, const HomeScreen(), Size(w, 1200));
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('homePickupConfirm')), findsOneWidget);
        final svc = PickupConfirmService.instance;
        expect(find.text('電話待ち ${svc.phoneWaitCount}名'), findsOneWidget);
        expect(find.text('当日の中止 ${svc.cancelledCount}名'), findsOneWidget);
        checkTapTargets(t, find.byKey(const Key('homePickupConfirm')));
        expect(t.getSize(find.byKey(const Key('homePickupConfirm'))).height,
            greaterThanOrEqualTo(48));
        await leave(t);
      });

      testWidgets('幅 $w: 送迎計画の上に当日の中止の知らせ（ルートは自動で外さない）', (t) async {
        final cs = CustomerService.instance.getAllCustomers();
        await open(t, TransportScreen(scheduledCustomersLoader: (_) async => cs), Size(w, 1200));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _ms(t, 600);
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('transportDayCancel')), findsOneWidget);
        final text = t.widget<Text>(find.byKey(const Key('transportDayCancelText'))).data!;
        expect(text, contains('架空 k-cancel'));
        expect(text, contains('自動で外していません'));
        expect(t.getSize(find.byKey(const Key('transportDayCancel'))).height,
            greaterThanOrEqualTo(48));
        // 当日の確認の一覧を開く帯（2026-12-11）
        expect(find.byKey(const Key('transportTodayPickupConfirm')), findsOneWidget);
        expect(t.getSize(find.byKey(const Key('transportTodayPickupConfirm'))).height,
            greaterThanOrEqualTo(48));
        checkTapTargets(t, find.byKey(const Key('transportTodayPickupConfirm')));
        await t.tap(find.byKey(const Key('transportTodayPickupConfirm')));
        await _ms(t, 800);
        expect(find.byType(PickupConfirmScreen), findsOneWidget);
        await leave(t);
      });

      testWidgets('幅 $w: 翌日予約選択から当日の確認の一覧を開ける', (t) async {
        await open(t, NextDayBookingScreen(initialDate: DateTime.now().add(const Duration(days: 1))),
            Size(w, 1200));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _ms(t, 600);
        expect(t.takeException(), isNull);
        final svc = PickupConfirmService.instance;
        expect(find.byKey(const Key('nextDayPickupConfirm')), findsOneWidget);
        expect(find.descendant(
                of: find.byKey(const Key('nextDayPickupConfirm')),
                matching: find.text('電話待ち ${svc.phoneWaitCount}名')),
            findsOneWidget);
        checkTapTargets(t, find.byKey(const Key('nextDayPickupConfirm')));
        await t.tap(find.byKey(const Key('nextDayPickupConfirm')));
        await _ms(t, 800);
        expect(find.byType(PickupConfirmScreen), findsOneWidget);
        await leave(t);
      });

      testWidgets('幅 $w: 保護者が 2 人の児童は、当日の確認を送る保護者を選べる', (t) async {
        await open(t, CustomerEditScreen(customer: CustomerService.instance.getCustomerById('k-two')),
            Size(w, 4000));
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('customerLineConfirmTarget')), findsOneWidget);
        await leave(t);
        await open(t, CustomerEditScreen(customer: CustomerService.instance.getCustomerById('k-yes')),
            Size(w, 4000));
        expect(find.byKey(const Key('customerLineConfirmTarget')), findsNothing, reason: '保護者 1 人なら出さない');
        await leave(t);
      });

      testWidgets('幅 $w: 設定の画面に当日の確認の項目（使う・時刻の無い児童の締め切り・文面）', (t) async {
        await open(t, const LineAutomationScreen(), Size(w, 900));
        await openAllFolds(t, 'lineAuto');
        expect(t.takeException(), isNull);
        for (final k in ['lineDayConfirmEnabled', 'lineNoTimeCutoff', 'lineTemplate_dayConfirmNoTime']) {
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

    testWidgets('設定の画面で当日の確認を「使う」にして保存できる', (t) async {
      await open(t, const LineAutomationScreen(), const Size(820, 3000));
      await openAllFolds(t, 'lineAuto');
      await t.ensureVisible(find.byKey(const Key('lineDayConfirmEnabled')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('lineDayConfirmEnabled')));
      await _ms(t, 200);
      await t.runAsync(() async {
        await t.tap(find.byKey(const Key('lineAutoSave')));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await _ms(t, 600);
      expect(LineService.instance.automation.dayConfirmEnabled, isTrue);
      expect(LineService.instance.automation.enabled, isFalse, reason: '自動送信の大元は別の切り替え');
      await leave(t);
      await t.runAsync(() => LineService.instance.saveAutomation(const LineAutomationSettings()));
    });
  });
}
