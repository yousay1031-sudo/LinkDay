@Timeout(Duration(seconds: 240))
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/notification_log.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/models/weekly_submission.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/line_automation_screen.dart';
import 'package:linkday_app/screens/timetable_input_screen.dart';
import 'package:linkday_app/screens/weekly_approval_screen.dart';
import 'package:linkday_app/screens/weekly_submission_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/next_day_service.dart';
import 'package:linkday_app/services/pickup_confirm_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/services/timetable_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/services/weekly_approval_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/services/weekly_submission_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';
import '../support/fold_helpers.dart';

/// 段3-B（2026-12-10）: 週の申請の承認（アプリ側）
///  - 日ごとの違い（足す・休む・時刻が変わる）と注意（定員を超える・契約していない曜日・職員が変更済み・遅れ）
///  - 承認・直す・見送る・注意の無い日をまとめて承認（予定への書き込み。担当者は「保護者の申請（承認：職員名）」）
///  - 同時に承認しても二重に入らない・違う内容は断る・出し直された申請は断る
///  - 出し直し（承認待ちに戻る・前の承認との違い・前の予定はそのまま）
///  - 保護者の申請の時刻は、時間割の入力・学校の表の直しで上書きしない
///  - 今ある機能（定員の数え方・翌日予約選択・当日の確認・送迎計画の自動振り分け）で使われる
///  - 画面（3 つの幅）・ホームの「承認待ち N名」・提出状況から開く・時間割の入力の「申請をこの行に使う」
/// 名前・学校はすべて架空
const _w = '2026-W51'; // 2026-12-14（月）〜19（土）
final _mon = DateTime(2026, 12, 14);
final _tue = DateTime(2026, 12, 15);
final _wed = DateTime(2026, 12, 16);
const _school = '架空第一小学校';
const _fLat = 42.92, _fLng = 143.19; // 事業所（架空の位置）

Future<void> _settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

Future<void> _ms(WidgetTester t, int ms) async {
  var left = ms;
  while (left > 0) {
    final step = left > 16 ? 16 : left;
    await t.pump(Duration(milliseconds: step));
    left -= step;
  }
}

Customer _kid(String id, {double deg = 0}) {
  final c = Customer(
    id: id,
    name: '架空 $id',
    nameKana: 'カクウ $id',
    regularDays: const [1, 3, 5],
    transportLocations: ['架空の住所 $id'],
    school: _school,
    grade: '小3',
  );
  final r = deg * math.pi / 180;
  c.setTransportCoord(0, _fLat + 3 / 111 * math.cos(r),
      _fLng + 3 / (111 * math.cos(_fLat * math.pi / 180)) * math.sin(r), Customer.locResolved);
  return c;
}

/// 1 日分の申請（月=0 … 土=5）
Map<String, Object?> _d(int i, bool use, {String? type, String? time}) => {
      'date': '2026-12-${14 + i}',
      'use': use,
      'typeId': type,
      'typeName': type == null ? null : (type == 't5' ? '5時間' : '6時間'),
      'time': time,
    };

/// 既定の申請: 月 5時間・火 15:30（契約していない曜日）・水 使わない・木 使わない・金 使う（お任せ）・土 使わない
List<Map<String, Object?>> _std() => [
      _d(0, true, type: 't5'),
      _d(1, true, time: '15:30'),
      _d(2, false),
      _d(3, false),
      _d(4, true),
      _d(5, false),
    ];

List<Map<String, Object?>> _same() => [
      _d(0, true),
      _d(1, false),
      _d(2, true),
      _d(3, false),
      _d(4, true),
      _d(5, false),
    ];

/// Functions が書く申請を置く（テストの保存先はルールを見ない）
Future<void> _sub(String cid, List<Map<String, Object?>> days,
        {int revision = 1, bool late = false, Map<String, Object?>? extra}) =>
    FacilityContext.instance.col(WeeklySubmission.collection).doc('${_w}_$cid').set({
      'weekKey': _w,
      'customerId': cid,
      'customerName': '架空 $cid',
      'status': 'submitted',
      'submittedAt': DateTime(2026, 12, 12, 20, 15),
      'late': late,
      'revision': revision,
      'noticeCount': 1,
      'days': days,
      ...?extra,
    }, SetOptions(merge: true));

WeeklyScheduleService get _ws => WeeklyScheduleService.instance;
WeeklyApprovalService get _ap => WeeklyApprovalService.instance;

ScheduleEntry? _entry(DateTime d, String id) =>
    _ws.getAllEntriesForDate(d).where((e) => e.customerId == id).firstOrNull;

WeeklySubmission _rec(String id) => WeeklySubmissionService.instance.recordOf(id)!;

ApprovalDayView _day(ApprovalChildView v, DateTime d) => v.days.firstWhere((x) => x.date == d);

Future<Map<String, dynamic>> _raw(String coll, String id) async =>
    (await FacilityContext.instance.col(coll).doc(id).get()).data()!;

void main() {
  late Directory tmp;
  final notices = <List<String>>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = await Directory.systemTemp.createTemp('linkday_approval_');
    Hive.init(tmp.path);
    if (!Hive.isAdapterRegistered(11)) Hive.registerAdapter(NotificationLogAdapter());
    if (!Hive.isAdapterRegistered(12)) Hive.registerAdapter(NotificationStatusAdapter());
    AppMotion.debugDisableLooping = true;
  });

  tearDownAll(() async {
    WeeklySubmissionService.now = DateTime.now;
    WeeklyApprovalService.resetForTest();
    AppMotion.debugDisableLooping = false;
    await Future.any<Object?>([Hive.close(), Future<Object?>.delayed(const Duration(seconds: 3))]);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  /// 3 人（月・水・金が契約の曜日）。下校の表は 5時間 14:25（迎えに行くまで 10 分 → 14:35）
  Future<void> seed({List<String> ids = const ['a', 'b', 'c']}) async {
    SharedPreferences.setMockInitialValues({});
    WeeklySubmissionService.now = () => DateTime(2026, 12, 13, 22);
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.init();
    await VacancyNotificationService.instance.init(remoteEnabled: false);
    SlotService.instance.remoteEnabled = false;
    notices.clear();
    WeeklyApprovalService.noticeCaller = (wk, ids) async {
      notices.add([wk, ...ids]);
      return {'sent': 1, 'stopped': 0};
    };
    var deg = 0.0;
    for (final id in ids) {
      await CustomerService.instance.addCustomer(_kid(id, deg: deg));
      deg += 40;
    }
    final s = await SchoolService.instance.ensure(_school);
    await SchoolService.instance.save(s.copyWith(bands: [
      s.bands.first.withTime('t5', '14:25').withTime('t6', '15:20'),
    ]));
    await _ws.getOrCreateSchedule(_mon, CustomerService.instance.getAllCustomers());
    await _settle();
  }

  group('承認の中身と書き込み', () {
    setUp(() => seed());
    tearDown(FakeBackend.detach);

    test('日ごとに 申請・今の予定・違い・注意（職員が変更済み・契約していない曜日・定員）', () async {
      await _ws.setPickupTime(_mon, 'a', '13:00'); // 職員が手で入れた時刻
      await _sub('a', _std(), late: true);
      await _settle();
      final v = _ap.viewOf(_rec('a'));
      expect(v.state, WeeklySubmissionState.submitted);
      expect(v.submission.late, isTrue);
      final mon = _day(v, _mon), tue = _day(v, _tue), wed = _day(v, _wed);
      expect(mon.request!.text, '使う・5時間');
      expect(mon.currentText, '利用（お迎え 13:00）');
      expect(mon.proposed!.pickupTime, '14:35', reason: '下校 14:25 + 10 分');
      expect(mon.change, ApprovalChange.time);
      expect(mon.warnings, {ApprovalWarning.staffChanged});
      expect(tue.currentText, '予定なし');
      expect(tue.change, ApprovalChange.add);
      expect(tue.warnings, {ApprovalWarning.notContracted});
      expect(wed.change, ApprovalChange.rest);
      expect(wed.warnings, isEmpty);
      expect(_day(v, DateTime(2026, 12, 17)).change, ApprovalChange.none, reason: '木は予定なし・使わない');
      expect(_day(v, DateTime(2026, 12, 18)).change, ApprovalChange.none, reason: '金は利用のまま（時刻はお任せ）');
      expect([for (final d in v.days) if (d.bulkOk) d.date.day], [16, 17, 18, 19]);
      expect(v.warningCount, 2);

      // 定員: 水に 3 人の予定があり、定員 2 で b が水を使うと超える
      final st = SettingsService.instance.getSettings();
      await SettingsService.instance.updateOperatingHours(st.defaultPickupStart, st.defaultDropoffEnd, 2);
      await _sub('b', _same());
      await _settle();
      final bw = _day(_ap.viewOf(_rec('b')), _wed);
      expect(bw.change, ApprovalChange.none);
      expect(bw.warnings, {ApprovalWarning.overCapacity});
      expect(bw.countAfter, 3);
      expect(bw.bulkOk, isFalse);
    });

    test('まとめて承認は注意の無い日だけ。1 件ずつの承認・見送りで、予定に入れ・承認の欄を書く', () async {
      await _ws.setPickupTime(_mon, 'a', '13:00');
      await _sub('a', _std());
      await _settle();
      var r = await _ap.approveClean([_ap.viewOf(_rec('a'))]);
      await _settle();
      expect(r.decidedDays, 4, reason: '水・木・金・土');
      expect(notices, isEmpty, reason: 'まだ決めていない日がある');
      // 水は「お休み」。担当者の欄は「保護者の申請（承認：職員名）」
      expect(_entry(_wed, 'a')!.status, ScheduleStatus.cancelled);
      final wd = await _raw('scheduleEntries', '2026-12-16_a');
      expect(wd['updatedByStaffName'], '保護者の申請（承認：${FakeBackend.staffA.name}）');
      expect(wd['updatedByStaffId'], FakeBackend.staffA.id);
      expect(_entry(DateTime(2026, 12, 17), 'a'), isNull, reason: '使わない日に予定は作らない');
      expect(_entry(_mon, 'a')!.pickupTime, '13:00', reason: '注意のある日は入れない');
      expect(_rec('a').approvalState, WeeklySubmissionState.submitted);

      // 火を承認: 契約していない曜日は「追加」。お迎えの時刻は保護者の申請
      var v = _ap.viewOf(_rec('a'));
      await _ap.decide(v.submission, {'2026-12-15': _day(v, _tue).proposed!});
      await _settle();
      final tue = _entry(_tue, 'a')!;
      expect(tue.status, ScheduleStatus.additional);
      expect(tue.pickupTime, '15:30');
      expect(tue.pickupTimeSource, PickupTimeSource.guardian);

      // 月を見送り → すべて決めた・一部承認・保護者へ知らせる（1 回）
      v = _ap.viewOf(_rec('a'));
      final m = _day(v, _mon);
      r = await _ap.decide(v.submission,
          {'2026-12-14': WeeklyDayDecision(decision: WeeklyDecisionKind.skipped, use: true, typeId: m.request!.typeId)});
      await _settle();
      expect(_entry(_mon, 'a')!.pickupTime, '13:00', reason: '見送りは予定を変えない');
      expect(notices, [
        [_w, 'a']
      ]);
      expect(r.notice!.message, contains('知らせました'));
      final a = _rec('a');
      expect(a.approvalState, WeeklySubmissionState.partial);
      expect(a.approval!.notify, isTrue);
      expect(a.approval!.complete, isTrue);
      expect(a.approval!.staffName, FakeBackend.staffA.name);
      final raw = await _raw('weeklySubmissions', '${_w}_a');
      expect((raw['approval'] as Map)['days'], hasLength(6));
      expect(raw['updatedByStaffName'], FakeBackend.staffA.name);
      expect(raw['days'], hasLength(6), reason: '申請の欄はそのまま');
    });

    test('直して承認・すべて申請どおりなら知らせない・知らせの上限は承認を止めない', () async {
      await _sub('b', _same());
      await _sub('c', _same());
      await _settle();
      final vb = _ap.viewOf(_rec('b'));
      final rb = await _ap.approveClean([vb]);
      await _settle();
      expect(rb.decidedDays, 6);
      expect(_rec('b').approvalState, WeeklySubmissionState.approved);
      expect(_rec('b').approval!.notify, isFalse);
      expect(notices, isEmpty, reason: 'すべて申請どおり');

      // c: 月を直す（16:00）。ほかはまとめて。上限で止まった
      WeeklyApprovalService.noticeCaller = (wk, ids) async => {'sent': 0, 'stopped': 1};
      var v = _ap.viewOf(_rec('c'));
      await _ap.decide(v.submission, {
        '2026-12-14': const WeeklyDayDecision(
            decision: WeeklyDecisionKind.modified, use: true, time: '16:00', pickupTime: '16:00'),
      });
      await _settle();
      v = _ap.viewOf(_rec('c'));
      final r = await _ap.approveClean([v]);
      await _settle();
      expect(_rec('c').approvalState, WeeklySubmissionState.approved, reason: '直した日も承認');
      expect(_entry(_mon, 'c')!.pickupTime, '16:00');
      expect(r.notice!.stopped, 1);
      expect(r.notice!.message, contains('送れませんでした'));
      expect(r.notice!.message, contains('承認は済んでいます'));
      WeeklyApprovalService.noticeCaller = (wk, ids) async => throw Exception('x');
      expect((await _ap.sendNotice(_w, ['c'])).message, contains('送れませんでした'));
    });

    test('同じ日を 2 人が同時に承認しても二重に入らない。違う内容・出し直された申請は断る', () async {
      await _sub('a', _std());
      await _settle();
      final v = _ap.viewOf(_rec('a'));
      final dec = {'2026-12-15': _day(v, _tue).proposed!};
      // 2 台が同じ画面（まだ決めていない）から同じ内容で決める。テストの保存先は transaction の
      // 取り合いを再現しないので、2 つを並べて走らせたあと、後から決めた側が何もしないことを確かめる
      await Future.wait([
        _ap.decide(v.submission, dec, expected: {'2026-12-15': null}),
        _ap.decide(v.submission, dec, expected: {'2026-12-15': null}),
      ]);
      await _settle();
      final again = await _ap.decide(v.submission, dec, expected: {'2026-12-15': null});
      expect(again.decidedDays, 0, reason: '同じ内容で決まっているので何もしない');
      final docs = await FacilityContext.instance
          .col('scheduleEntries')
          .where('customerId', isEqualTo: 'a')
          .where('date', isEqualTo: '2026-12-15')
          .get();
      expect(docs.docs, hasLength(1));
      // 画面を開いたまま、ほかの人が先に決めた日を違う内容で決める → 断る
      await expectLater(
          _ap.decide(v.submission, {
            '2026-12-15': const WeeklyDayDecision(decision: WeeklyDecisionKind.skipped, use: true)
          }, expected: {'2026-12-15': null}),
          throwsA(isA<WeeklyApprovalConflict>()));
      expect(_entry(_tue, 'a')!.status, ScheduleStatus.additional, reason: '先の承認のまま');
      // 保護者が出し直した（revision 2）あとに、古い画面で決める → 断る
      await _sub('a', _std(), revision: 2);
      await _settle();
      await expectLater(_ap.decide(v.submission, {'2026-12-16': _day(v, _wed).proposed!}),
          throwsA(isA<WeeklyApprovalConflict>()));
    });

    test('出し直し: 承認待ちに戻り、前の承認との違いを出す。前に入れた予定はそのまま', () async {
      await _sub('a', _std());
      await _settle();
      var v = _ap.viewOf(_rec('a'));
      await _ap.decide(v.submission, {for (final d in v.days) d.dateKey: d.proposed!});
      await _settle();
      expect(_rec('a').approvalState, WeeklySubmissionState.approved);
      expect(_entry(_tue, 'a')!.pickupTime, '15:30');
      // 保護者が火を「使わない」、水を「使う」に出し直す（Functions は承認の欄を残す）
      final days = _std()
        ..[1] = _d(1, false)
        ..[2] = _d(2, true, time: '16:10');
      await _sub('a', days, revision: 2);
      await _settle();
      final a = _rec('a');
      expect(a.approvalState, WeeklySubmissionState.resubmitted);
      expect(a.approvalState.label, '出し直し（承認待ち）');
      expect(WeeklySubmissionService.instance.pendingApprovalCount, 1);
      v = _ap.viewOf(a);
      expect(_day(v, _tue).previous!.use, isTrue);
      expect(_day(v, _tue).changedSincePrevious, isTrue);
      expect(_day(v, _mon).changedSincePrevious, isFalse);
      expect(_day(v, _tue).decided, isNull);
      expect(_entry(_tue, 'a')!.status, ScheduleStatus.additional, reason: '新しい承認まで前の予定のまま');
      // 前に承認して入れた「利用」を「使わない」にされた日: 今の予定は利用・印は「休む」
      expect(_day(v, _tue).currentText, startsWith('利用'));
      expect(_day(v, _tue).change, ApprovalChange.rest);
      expect(_day(v, _tue).change.label, '休む');
      // 前の承認で「使わない」だった水を「使う」に: 今の予定はお休み・印は「足す」
      expect(_day(v, _wed).currentText, isNot(startsWith('利用')));
      expect(_day(v, _wed).change, ApprovalChange.add);
      expect(_day(v, _tue).warnings, isNot(contains(ApprovalWarning.staffChanged)),
          reason: '前の承認で入れた予定は職員の変更ではない');
      // 新しく承認すると、前の承認を previous に残す
      await _ap.decide(v.submission, {'2026-12-15': _day(v, _tue).proposed!});
      await _settle();
      expect(_entry(_tue, 'a')!.status, ScheduleStatus.cancelled);
      final ap = _rec('a').approval!;
      expect(ap.revision, 2);
      expect(ap.previousRevision, 1);
      expect(ap.previous!['2026-12-15']!.use, isTrue);
      expect(_rec('a').approvalState, WeeklySubmissionState.submitted, reason: 'まだ決めていない日がある');
    });

    test('保護者の申請の時刻は、時間割の入力・学校の表の直しで上書きしない', () async {
      await _sub('a', [_d(0, true, time: '15:50'), _d(1, false), _d(2, true), _d(3, false), _d(4, true), _d(5, false)]);
      await _settle();
      final v = _ap.viewOf(_rec('a'));
      await _ap.decide(v.submission, {'2026-12-14': _day(v, _mon).proposed!});
      await _settle();
      expect(_entry(_mon, 'a')!.pickupTime, '15:50');
      expect(_entry(_mon, 'a')!.pickupTimeByHand, isTrue);
      final week = await TimetableService.instance.load(_mon);
      const k = TimetableRowKey(_school, '小3');
      final r = await TimetableService.instance.save(week, {(k, 1): const DayChoice.type('t5', '5時間')});
      await _settle();
      expect(r.byHand, contains('a'));
      expect(_entry(_mon, 'a')!.pickupTime, '15:50');
      expect(_entry(_mon, 'b')!.pickupTime, '14:35', reason: 'ほかの児童には入る');
      // 学校の表を直して入れ直す
      final s = SchoolService.instance.byName(_school)!;
      await SchoolService.instance.save(s.copyWith(bands: [s.bands.first.withTime('t5', '14:45')]));
      await TimetableService.instance.reapplyFuture(today: DateTime(2026, 12, 10), schoolName: _school);
      await _settle();
      expect(_entry(_mon, 'a')!.pickupTime, '15:50');
      expect(_entry(_mon, 'b')!.pickupTime, '14:55');
    });
  });

  group('今ある機能で数え・使われる', () {
    setUp(() => seed());
    tearDown(() async {
      PickupConfirmService.now = DateTime.now;
      await FakeBackend.detach();
    });

    test('定員の数え方・翌日予約選択・当日の確認・送迎計画の自動振り分け', () async {
      await _sub('a', [_d(0, true), _d(1, true, time: '15:30'), _d(2, true), _d(3, false), _d(4, true), _d(5, false)]);
      await _sub('b', [_d(0, true), _d(1, true, time: '17:30'), _d(2, false), _d(3, false), _d(4, true), _d(5, false)]);
      await _settle();
      for (final id in ['a', 'b']) {
        final v = _ap.viewOf(_rec(id));
        await _ap.decide(v.submission, {for (final d in v.days) d.dateKey: d.proposed!});
      }
      await _settle();
      // 定員の数え方（翌日予約選択の人数の帯と同じ）: 火は 2 人の利用、水は b がお休み
      final cap = SettingsService.instance.getSettings().maxStudentsPerDay;
      final tue = NextDayCounts.of(_ws.getAllEntriesForDate(_tue), cap);
      expect(tue.using, 2);
      final wed = NextDayCounts.of(_ws.getAllEntriesForDate(_wed), cap);
      expect((wed.using, wed.absent), (2, 1));
      // 翌日予約選択: 月曜に開くと、承認で入れた火の予定のある日を選ぶ
      expect(await NextDayService.findTargetDate(_mon), _tue);
      // お迎えの時刻
      expect(_ws.pickupTimeFor('a', _entry(_tue, 'a'), _tue).time, '15:30');
      // 当日の確認（火）: 予定の時刻として出る
      PickupConfirmService.now = () => DateTime(2026, 12, 15, 8);
      final rows = {for (final r in PickupConfirmService.instance.rows()) r.customerId: r};
      expect(rows['a']!.plannedPickupTime, '15:30');
      expect(rows['b']!.plannedPickupTime, '17:30');
      // 送迎計画の自動振り分け: 時刻で便に分かれる
      await SettingsService.instance.saveFacilityGeocode(_fLat, _fLng);
      final cs = [for (final id in ['a', 'b']) CustomerService.instance.getCustomerById(id)!];
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-15',
        customers: cs,
        type: TransportType.pickup,
        pickupChoices: {for (final c in cs) c.id: PickupChoice.first},
        pickupTimes: {for (final c in cs) c.id: _ws.pickupTimeFor(c.id, _entry(_tue, c.id), _tue).time},
      );
      final tripOf = {
        for (final r in routes)
          for (final s in r.stops) s.customerId: r.trip
      };
      expect(tripOf.keys.toSet(), {'a', 'b'});
      expect(tripOf['a'], isNot(tripOf['b']), reason: '15:30 と 17:30 は別の便');
    });
  });

  group('画面', () {
    setUp(() async {
      await seed();
      await _ws.setPickupTime(_mon, 'a', '13:00');
      await _sub('a', _std(), late: true);
      await _sub('b', _same());
      await _sub('c', _same());
      await _settle();
      // c は承認済み → 出し直し
      final v = _ap.viewOf(_rec('c'));
      await _ap.decide(v.submission, {for (final d in v.days) d.dateKey: d.proposed!});
      await _sub('c', _same()..[1] = _d(1, true, time: '16:00'), revision: 2);
      final st = SettingsService.instance.getSettings();
      await SettingsService.instance.updateOperatingHours(st.defaultPickupStart, st.defaultDropoffEnd, 2);
      await _settle(120);
    });
    tearDown(FakeBackend.detach);

    Future<void> open(WidgetTester t, Widget w, Size size) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: w));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await _ms(t, 800);
    }

    Future<void> leave(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      await _ms(t, 2000);
    }

    String text(WidgetTester t, Key k) => t
        .widget<Text>(find.descendant(of: find.byKey(k), matching: find.byType(Text)).first)
        .data!;

    for (final w in [390.0, 820.0, 1280.0]) {
      testWidgets('幅 $w: 承認の一覧・1 人分（注意 4 種類・出し直し・まとめて承認）', (t) async {
        await open(t, const WeeklyApprovalScreen(), Size(w, 2400));
        expect(t.takeException(), isNull);
        expect(text(t, const Key('approvalPendingCount')), '承認待ち 3名');
        expect(text(t, const Key('approvalState_a')), '提出済み（承認待ち）');
        expect(text(t, const Key('approvalState_c')), '出し直し（承認待ち）');
        expect(find.byKey(const Key('approvalLate_a')), findsOneWidget);
        expect(find.byKey(const Key('approvalLate_b')), findsNothing);
        expect(find.byKey(const Key('approvalOver_b')), findsOneWidget, reason: '月・水・金は 3 人の予定で定員 2 を超える');
        checkTapTargets(t, find.byType(WeeklyApprovalScreen));
        checkNoOverlap(t, [find.byKey(const Key('approvalPendingCount')), find.byKey(const Key('approvalBulk'))]);

        // 1 人分（a）: 職員が変更済み・契約していない曜日・遅れ
        await t.tap(find.byKey(const Key('approvalRow_a')));
        await _ms(t, 800);
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('approvalDetailLate')), findsOneWidget);
        expect(find.byKey(const Key('approvalWarn_2026-12-14_staffChanged')), findsOneWidget);
        expect(find.byKey(const Key('approvalWarn_2026-12-15_notContracted')), findsOneWidget);
        expect(t.widget<Text>(find.byKey(const Key('approvalRequest_2026-12-14'))).data, '使う・5時間');
        expect(t.widget<Text>(find.byKey(const Key('approvalCurrent_2026-12-14'))).data, '利用（お迎え 13:00）');
        expect(text(t, const Key('approvalChange_2026-12-15')), '足す');
        checkTapTargets(t, find.byType(WeeklyApprovalDetailScreen));
        // 承認のボタンは押せる見た目（濃い塗りに白い字）。押せないときは灰色
        ButtonStyle? styleOf(String k) => t.widget<ButtonStyleButton>(find.byKey(Key(k))).style;
        Color? bg(String k, Set<WidgetState> st) => styleOf(k)!.backgroundColor!.resolve(st);
        final approve = t.widget<ButtonStyleButton>(find.byKey(const Key('approvalApprove_2026-12-15')));
        expect(approve.onPressed, isNotNull);
        expect(bg('approvalApprove_2026-12-15', {}), AppColors.primaryDark);
        expect(styleOf('approvalApprove_2026-12-15')!.foregroundColor!.resolve({}), Colors.white);
        expect(bg('approvalApprove_2026-12-15', {WidgetState.disabled}), AppColors.divider);
        // 火を承認
        await t.tap(find.byKey(const Key('approvalApprove_2026-12-15')));
        await t.runAsync(() => _settle(200));
        await _ms(t, 600);
        expect(find.byKey(const Key('approvalDecided_2026-12-15')), findsOneWidget);
        // 申請どおりに決めたあとは、同じ承認は押せない（灰色）
        final done = t.widget<ButtonStyleButton>(find.byKey(const Key('approvalApprove_2026-12-15')));
        expect(done.onPressed, isNull);
        expect(find.descendant(of: find.byKey(const Key('approvalApprove_2026-12-15')), matching: find.text('申請どおりに決めました')),
            findsOneWidget);
        await t.pageBack();
        await _ms(t, 600);

        // 出し直し（c）: 前の承認との違い
        await t.tap(find.byKey(const Key('approvalRow_c')));
        await _ms(t, 800);
        expect(find.byKey(const Key('approvalResubmitted')), findsOneWidget);
        expect(t.widget<Text>(find.byKey(const Key('approvalPrevious_2026-12-15'))).data, contains('申請が変わった'));
        await t.pageBack();
        await _ms(t, 600);
        await leave(t);
      });
    }

    testWidgets('定員を超える日（赤）と、まとめて承認から除く', (t) async {
      await open(t, const WeeklyApprovalDetailScreen(customerId: 'b'), const Size(820, 2400));
      expect(find.byKey(const Key('approvalWarn_2026-12-16_overCapacity')), findsOneWidget);
      expect(text(t, const Key('approvalWarn_2026-12-16_overCapacity')), contains('3/2名'));
      await t.tap(find.byKey(const Key('approvalChildBulk')));
      await t.runAsync(() => _settle(300));
      await _ms(t, 600);
      expect(find.byKey(const Key('approvalDecided_2026-12-16')), findsNothing, reason: '定員を超える日は除く');
      expect(find.byKey(const Key('approvalDecided_2026-12-15')), findsOneWidget, reason: '火は使わない・予定なし');
      await leave(t);
    });

    testWidgets('直す（お休みに直して承認）', (t) async {
      await open(t, const WeeklyApprovalDetailScreen(customerId: 'b'), const Size(820, 2400));
      await t.tap(find.byKey(const Key('approvalModify_2026-12-18')));
      await _ms(t, 600);
      expect(find.byKey(const Key('approvalModifyDialog')), findsOneWidget);
      await t.tap(find.byKey(const Key('modifyRest')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('modifyOk')));
      await t.runAsync(() => _settle(300));
      await _ms(t, 600);
      expect(t.widget<Text>(find.byKey(const Key('approvalDecidedText_2026-12-18'))).data, 'お休み');
      expect(_entry(DateTime(2026, 12, 18), 'b')!.status, ScheduleStatus.cancelled);
      await leave(t);
    });

    testWidgets('ホームの「承認待ち N名」と、提出状況の一覧から開く', (t) async {
      await open(t, const HomeScreen(), const Size(820, 2400));
      expect(find.byKey(const Key('homeWeeklyPendingApproval')), findsOneWidget);
      expect(find.textContaining('承認待ち 3名'), findsOneWidget);
      await leave(t);
      await open(t, const WeeklySubmissionScreen(), const Size(390, 2400));
      expect(find.byKey(const Key('weeklyOpenApproval')), findsOneWidget);
      expect(find.byKey(const Key('weeklyApprove_a')), findsOneWidget);
      final st = t.widget<Text>(find.descendant(
          of: find.byKey(const Key('weeklyState_c')), matching: find.byType(Text)));
      expect(st.data, '出し直し（承認待ち）');
      await t.tap(find.byKey(const Key('weeklyApprove_a')));
      await _ms(t, 800);
      expect(find.byType(WeeklyApprovalDetailScreen), findsOneWidget);
      await leave(t);
    });

    testWidgets('文面の設定に「承認の結果」', (t) async {
      await open(t, const LineAutomationScreen(), const Size(820, 4000));
      await openAllFolds(t, 'lineAuto');
      expect(find.byKey(const Key('lineTemplate_weeklyResult')), findsOneWidget);
      await leave(t);
    });

    testWidgets('時間割の入力: 同じ行の児童の申請がそろっているときだけ「申請をこの行に使う」', (t) async {
      await open(t, TimetableInputScreen(initialDate: _mon), const Size(820, 2400));
      await t.runAsync(() => _settle(200));
      await _ms(t, 600);
      // a・b・c はみな提出済み。月: a は 5時間、b・c は型なし → そろわない。火: a 15:30・c 16:00 → そろわない
      // 水: b・c が使う（型なし）→ 入れない。このため使える日が無い → ボタンは出ない
      expect(find.byKey(const ValueKey('ttRowRequests_${_school}_小3')), findsNothing);
      await leave(t);
      // b と c を 6時間に出し直すと、そろう日（月）だけ入る
      await t.runAsync(() async {
        for (final id in ['b', 'c']) {
          await _sub(id, [_d(0, true, type: 't5'), _d(1, false), _d(2, true, type: 't6'), _d(3, false), _d(4, true), _d(5, false)],
              revision: 3);
        }
        await _sub('a', [_d(0, true, type: 't5'), _d(1, false), _d(2, false), _d(3, false), _d(4, true), _d(5, false)],
            revision: 3);
        await _settle(120);
      });
      await open(t, TimetableInputScreen(initialDate: _mon), const Size(820, 2400));
      await t.runAsync(() => _settle(200));
      await _ms(t, 600);
      final btn = find.byKey(const ValueKey('ttRowRequests_${_school}_小3'));
      expect(btn, findsOneWidget);
      await t.tap(btn);
      await _ms(t, 400);
      expect(find.textContaining('申請から 2日分を入れました'), findsOneWidget, reason: '月 5時間・水 6時間');
      await leave(t);
    });
  });

  test('承認の状態を決める（すべて承認・一部・見送り・まだ）', () {
    const ok = WeeklyDayDecision(decision: WeeklyDecisionKind.approved, use: true);
    const mod = WeeklyDayDecision(decision: WeeklyDecisionKind.modified, use: false);
    const sk = WeeklyDayDecision(decision: WeeklyDecisionKind.skipped, use: true);
    expect(WeeklyApproval.stateOf({'1': ok, '2': ok}, 2), ('approved', true, false));
    expect(WeeklyApproval.stateOf({'1': ok, '2': mod}, 2), ('approved', true, true));
    expect(WeeklyApproval.stateOf({'1': ok, '2': sk}, 2), ('partial', true, true));
    expect(WeeklyApproval.stateOf({'1': sk, '2': sk}, 2), ('skipped', true, true));
    expect(WeeklyApproval.stateOf({'1': ok}, 2), ('pending', false, false));
  });
}
