@Timeout(Duration(seconds: 240))
library;

import 'dart:io';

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
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/models/weekly_submission.dart';
import 'package:linkday_app/screens/weekly_approval_screen.dart';
import 'package:linkday_app/screens/weekly_submission_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/slot_service.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/services/weekly_approval_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/services/weekly_submission_service.dart';
import 'package:linkday_app/theme/app_motion.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/layout_checks.dart';

/// 2026-12-13: 保護者の申請の、日ごとのお迎え場所（アプリ側）
///  - 承認の画面に、申請の場所と今の予定の場所を並べ、違うときは「お迎え先が変わる」
///  - 承認すると予定のお迎え先（お迎えなしを含む）に入る。「直す」で職員が場所を変えられる
///  - 申請に場所が無い（古い入力ページ・指定なし）ときは、予定のお迎え先を変えない
///  - 職員がその日に選んだお迎え先と違う申請は「職員が変更済み」（まとめての承認に入れない）
///  - 提出状況の「中身を見る」にお迎え場所
/// 名前・住所はすべて架空
const _w = '2026-W51'; // 2026-12-14（月）〜19（土）
final _mon = DateTime(2026, 12, 14);
final _wed = DateTime(2026, 12, 16);
final _fri = DateTime(2026, 12, 18);

Future<void> _settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

Future<void> _ms(WidgetTester t, int ms) async {
  var left = ms;
  while (left > 0) {
    final step = left > 16 ? 16 : left;
    await t.pump(Duration(milliseconds: step));
    left -= step;
  }
}

/// 場所 3 つ（自宅・祖父母宅・呼び名なし）。ふだんは [usual]
Customer _kid(String id, {int? usual, bool usualNone = false, int places = 3}) => Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 3, 5],
      transportLocations: [for (var i = 0; i < places; i++) '架空の住所 $id-$i'],
      transportLocationLabels: [for (var i = 0; i < places; i++) i == 0 ? '自宅' : i == 1 ? '祖父母宅' : null],
      usualPickupIndex: usual,
      usualNoPickup: usualNone,
    );

/// 1 日分の申請（月=0 … 土=5）。pickup: 場所の番号 / 'none' / 無し（指定なし）
Map<String, Object?> _d(int i, bool use, {Object? pickup, String? label}) => {
      'date': '2026-12-${14 + i}',
      'use': use,
      'typeId': null,
      'typeName': null,
      'time': null,
      if (pickup != null) 'pickup': pickup,
      if (label != null) 'pickupLabel': label,
    };

/// Functions が書く申請を置く
Future<void> _sub(String cid, List<Map<String, Object?>> days, {int revision = 1}) =>
    FacilityContext.instance.col(WeeklySubmission.collection).doc('${_w}_$cid').set({
      'weekKey': _w,
      'customerId': cid,
      'customerName': '架空 $cid',
      'status': 'submitted',
      'submittedAt': DateTime(2026, 12, 12, 20, 15),
      'late': false,
      'revision': revision,
      'noticeCount': 1,
      'days': days,
    }, SetOptions(merge: true));

WeeklyScheduleService get _ws => WeeklyScheduleService.instance;
WeeklyApprovalService get _ap => WeeklyApprovalService.instance;

ScheduleEntry? _entry(DateTime d, String id) =>
    _ws.getAllEntriesForDate(d).where((e) => e.customerId == id).firstOrNull;

WeeklySubmission _rec(String id) => WeeklySubmissionService.instance.recordOf(id)!;

ApprovalDayView _day(ApprovalChildView v, DateTime d) => v.days.firstWhere((x) => x.date == d);

PickupChoice _pickupOn(DateTime d, String id) =>
    _ws.pickupFor(CustomerService.instance.getCustomerById(id)!, _entry(d, id), d);

void main() {
  late Directory tmp;
  final notices = <List<String>>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = await Directory.systemTemp.createTemp('linkday_place_');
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

  /// a: 場所 3 つ・ふだんは自宅（決めていない）。b: ふだんは祖父母宅。n: ふだんはお迎えなし（場所 1 つ）
  Future<void> seed() async {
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
    await CustomerService.instance.addCustomer(_kid('a'));
    await CustomerService.instance.addCustomer(_kid('b', usual: 1));
    await CustomerService.instance.addCustomer(_kid('n', usualNone: true, places: 1));
    await _ws.getOrCreateSchedule(_mon, CustomerService.instance.getAllCustomers());
    await _settle();
  }

  group('承認の中身と書き込み', () {
    setUp(seed);
    tearDown(FakeBackend.detach);

    test('申請の場所と今の予定の場所を並べ、違う日は「お迎え先が変わる」。承認で予定のお迎え先に入る', () async {
      // 月: 祖父母宅（今は自宅）→ 変わる。水: 自宅（今も自宅）→ 変わらない。金: お迎えなし → 変わる
      await _sub('a', [
        _d(0, true, pickup: 1, label: '祖父母宅'),
        _d(1, false),
        _d(2, true, pickup: 0, label: '自宅'),
        _d(3, false),
        _d(4, true, pickup: 'none'),
        _d(5, false),
      ]);
      await _settle();
      final v = _ap.viewOf(_rec('a'));
      final mon = _day(v, _mon), wed = _day(v, _wed), fri = _day(v, _fri);
      expect(mon.request!.pickup, const PickupChoice.location(1));
      expect(mon.currentPickup, const PickupChoice.location(0));
      expect(mon.placeChanged, isTrue);
      expect(mon.change, ApprovalChange.place);
      expect(wed.placeChanged, isFalse);
      expect(wed.change, ApprovalChange.none);
      expect(fri.placeChanged, isTrue);
      expect(fri.proposed!.pickup, const PickupChoice.none());
      expect(mon.warnings, isEmpty, reason: '職員が選んだお迎え先ではない（ふだんのまま）');
      expect(v.bulkCount, 6);

      await _ap.approveClean([v]);
      await _settle();
      expect(_entry(_mon, 'a')!.transportLocationIndex, 1);
      expect(_entry(_mon, 'a')!.noPickup, isFalse);
      expect(_pickupOn(_mon, 'a'), const PickupChoice.location(1));
      expect(_pickupOn(_wed, 'a'), const PickupChoice.location(0));
      expect(_entry(_fri, 'a')!.noPickup, isTrue);
      expect(_pickupOn(_fri, 'a'), const PickupChoice.none());
      // 決めた内容にお迎え先が残る（知らせに使う）。申請どおりなので知らせは送らない
      final raw = (await FacilityContext.instance.col(WeeklySubmission.collection).doc('${_w}_a').get()).data()!;
      final days = (raw['approval'] as Map)['days'] as Map;
      expect((days['2026-12-14'] as Map)['pickup'], 1);
      expect((days['2026-12-18'] as Map)['pickup'], 'none');
      expect(notices, isEmpty);
    });

    test('申請に場所が無い（古い入力ページ）ときは、予定のお迎え先を変えない', () async {
      // 職員がその日のお迎え先を祖父母宅にしてある
      await _ws.setPickup(_mon, 'a', const PickupChoice.location(1));
      await _sub('a', [_d(0, true), _d(1, false), _d(2, true), _d(3, false), _d(4, true), _d(5, false)]);
      await _settle();
      final v = _ap.viewOf(_rec('a'));
      expect(_day(v, _mon).request!.pickup, isNull);
      expect(_day(v, _mon).placeChanged, isFalse);
      expect(_day(v, _mon).proposed!.pickup, isNull);
      await _ap.approveClean([v]);
      await _settle();
      expect(_pickupOn(_mon, 'a'), const PickupChoice.location(1), reason: '職員が選んだお迎え先のまま');
      final raw = (await FacilityContext.instance.col(WeeklySubmission.collection).doc('${_w}_a').get()).data()!;
      expect(((raw['approval'] as Map)['days'] as Map)['2026-12-14'], isNot(contains('pickup')),
          reason: '今までの承認と同じ形');
    });

    test('職員がその日に選んだお迎え先と違う申請は「職員が変更済み」（まとめての承認に入れない）', () async {
      await _ws.setPickup(_mon, 'b', const PickupChoice.location(2));
      await _sub('b', [_d(0, true, pickup: 0), _d(1, false), _d(2, true, pickup: 1), _d(3, false), _d(4, true), _d(5, false)]);
      await _settle();
      final v = _ap.viewOf(_rec('b'));
      final mon = _day(v, _mon);
      expect(mon.placeChanged, isTrue);
      expect(mon.warnings, contains(ApprovalWarning.staffChanged));
      expect(mon.bulkOk, isFalse);
      // 水は、月に職員が選んだお迎え先（送迎場所3）を引き継いでいる（今までの決まり）ので「変わる」。
      // ただし水の予定そのものは職員が選んでいないので、注意は付けない
      expect(_day(v, _wed).currentPickup, const PickupChoice.location(2));
      expect(_day(v, _wed).placeChanged, isTrue);
      expect(_day(v, _wed).warnings, isEmpty);
      await _ap.approveClean([v]);
      await _settle();
      expect(_pickupOn(_mon, 'b'), const PickupChoice.location(2), reason: 'まとめての承認では変えない');
      // 1 件ずつ承認すれば入る
      final v2 = _ap.viewOf(_rec('b'));
      await _ap.decide(v2.submission, {'2026-12-14': _day(v2, _mon).proposed!});
      await _settle();
      expect(_pickupOn(_mon, 'b'), const PickupChoice.location(0));
    });

    test('予定が無い日を足すときも、申請の場所で予定を作る。ふだんお迎えなしの児童が場所を選んだ日', () async {
      // n は火（契約していない曜日）を使い、その日は場所1 でお迎え
      await _sub('n', [_d(0, false), _d(1, true, pickup: 0), _d(2, false), _d(3, false), _d(4, false), _d(5, false)]);
      await _settle();
      final v = _ap.viewOf(_rec('n'));
      final tue = _day(v, DateTime(2026, 12, 15));
      expect(tue.change, ApprovalChange.add);
      expect(tue.placeChanged, isTrue, reason: 'ふだんはお迎えなし');
      await _ap.decide(v.submission, {'2026-12-15': tue.proposed!});
      await _settle();
      final e = _entry(DateTime(2026, 12, 15), 'n')!;
      expect(e.status, ScheduleStatus.additional);
      expect(e.transportLocationIndex, 0);
      expect(e.noPickup, isFalse);
    });

    test('今は登録の無い番号の申請は、予定に入れない（お迎え先は変えない）', () async {
      await _sub('n', [_d(0, true, pickup: 2, label: '場所3'), _d(1, false), _d(2, false), _d(3, false), _d(4, false), _d(5, false)]);
      await _settle();
      final v = _ap.viewOf(_rec('n'));
      expect(_day(v, _mon).proposed!.pickup, isNull);
      expect(_day(v, _mon).placeChanged, isFalse);
      expect(pickupPlaceLabel(v.customer, _day(v, _mon).request!.pickup!, snapshot: '場所3'), '場所3（今は登録が無い）');
    });

    test('出し直しで場所だけ変えたときも「申請が変わった」', () async {
      await _sub('a', [_d(0, true, pickup: 0), _d(1, false), _d(2, false), _d(3, false), _d(4, false), _d(5, false)]);
      await _settle();
      var v = _ap.viewOf(_rec('a'));
      await _ap.decide(v.submission, {for (final d in v.days) d.dateKey: d.proposed!});
      await _sub('a', [_d(0, true, pickup: 1), _d(1, false), _d(2, false), _d(3, false), _d(4, false), _d(5, false)],
          revision: 2);
      await _settle();
      v = _ap.viewOf(_rec('a'));
      expect(_day(v, _mon).changedSincePrevious, isTrue);
      expect(_day(v, _mon).placeChanged, isTrue);
    });
  });

  group('画面', () {
    setUp(() async {
      await seed();
      await _sub('a', [
        _d(0, true, pickup: 1, label: '祖父母宅'),
        _d(1, false),
        _d(2, true),
        _d(3, false),
        _d(4, true, pickup: 'none'),
        _d(5, false),
      ]);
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
      testWidgets('幅 $w: 承認の画面に申請の場所と今の予定の場所。違う日は「お迎え先が変わる」', (t) async {
        await open(t, const WeeklyApprovalDetailScreen(customerId: 'a'), Size(w, 2400));
        expect(t.takeException(), isNull);
        expect(t.widget<Text>(find.byKey(const Key('approvalPlace_2026-12-14'))).data,
            '申請: 祖父母宅 ／ 今の予定: 自宅');
        expect(text(t, const Key('approvalChange_2026-12-14')), 'お迎え先が変わる');
        expect(t.widget<Text>(find.byKey(const Key('approvalPlace_2026-12-16'))).data,
            '申請: 指定なし（今の予定のまま） ／ 今の予定: 自宅');
        expect(text(t, const Key('approvalChange_2026-12-16')), '変わらない');
        expect(t.widget<Text>(find.byKey(const Key('approvalPlace_2026-12-18'))).data,
            '申請: お迎えなし ／ 今の予定: 自宅');
        expect(find.byKey(const Key('approvalPlace_2026-12-15')), findsNothing, reason: '使わない日は出さない');
        checkTapTargets(t, find.byType(WeeklyApprovalDetailScreen));
        // 承認すると、決めた内容にお迎え先
        await t.tap(find.byKey(const Key('approvalApprove_2026-12-14')));
        await t.runAsync(() => _settle(200));
        await _ms(t, 600);
        expect(t.widget<Text>(find.byKey(const Key('approvalDecidedText_2026-12-14'))).data, '利用・お迎え先 祖父母宅');
        expect(_pickupOn(_mon, 'a'), const PickupChoice.location(1));
        await leave(t);
      });
    }

    testWidgets('直す: お迎え先を選び直して承認（申請に場所がある日は「今の予定のまま」を出さない）', (t) async {
      await open(t, const WeeklyApprovalDetailScreen(customerId: 'a'), const Size(820, 2400));
      await t.tap(find.byKey(const Key('approvalModify_2026-12-14')));
      await _ms(t, 600);
      expect(find.byKey(const Key('approvalModifyDialog')), findsOneWidget);
      expect(find.byKey(const Key('modifyPlaceKeep')), findsNothing);
      expect(t.widget<ChoiceChip>(find.byKey(const Key('modifyPlace_1'))).selected, isTrue, reason: '最初は申請の場所');
      expect(find.text('送迎場所3'), findsOneWidget, reason: '呼び名の無い場所');
      await t.tap(find.byKey(const Key('modifyPlace_2')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('modifyOk')));
      await t.runAsync(() => _settle(300));
      await _ms(t, 600);
      expect(t.widget<Text>(find.byKey(const Key('approvalDecidedText_2026-12-14'))).data, '利用・お迎え先 送迎場所3');
      expect(_pickupOn(_mon, 'a'), const PickupChoice.location(2));
      final d = _rec('a').currentApproval!.days['2026-12-14']!;
      expect(d.decision, WeeklyDecisionKind.modified);
      expect(d.pickup, const PickupChoice.location(2));

      // 申請に場所が無い日は「今の予定のまま」が最初
      await t.tap(find.byKey(const Key('approvalModify_2026-12-16')));
      await _ms(t, 600);
      expect(t.widget<ChoiceChip>(find.byKey(const Key('modifyPlaceKeep'))).selected, isTrue);
      await t.tap(find.byKey(const Key('modifyPlaceNone')));
      await _ms(t, 200);
      await t.tap(find.byKey(const Key('modifyOk')));
      await t.runAsync(() => _settle(300));
      await _ms(t, 600);
      expect(_pickupOn(_wed, 'a'), const PickupChoice.none());
      await leave(t);
    });

    testWidgets('提出状況の「中身を見る」にお迎え場所', (t) async {
      await open(t, const WeeklySubmissionScreen(), const Size(390, 2400));
      await t.tap(find.byKey(const Key('weeklyOpen_a')));
      await _ms(t, 600);
      expect(find.byKey(const Key('weeklyDetail')), findsOneWidget);
      expect(t.widget<Text>(find.byKey(const Key('weeklyDetailPlace_2026-12-14'))).data, 'お迎え場所: 祖父母宅');
      expect(t.widget<Text>(find.byKey(const Key('weeklyDetailPlace_2026-12-16'))).data, 'お迎え場所: 指定なし');
      expect(t.widget<Text>(find.byKey(const Key('weeklyDetailPlace_2026-12-18'))).data, 'お迎え場所: お迎えなし');
      expect(find.byKey(const Key('weeklyDetailPlace_2026-12-15')), findsNothing);
      expect(t.takeException(), isNull);
      await t.tap(find.text('閉じる'));
      await _ms(t, 600);
      await leave(t);
    });
  });

  test('保存の値の読み書き（番号・お迎えなし・指定なし）', () {
    expect(pickupToField(null), isNull);
    expect(pickupToField(const PickupChoice.none()), 'none');
    expect(pickupToField(const PickupChoice.location(2)), 2);
    expect(pickupFromField('none'), const PickupChoice.none());
    expect(pickupFromField(1), const PickupChoice.location(1));
    expect(pickupFromField(1.0), const PickupChoice.location(1));
    for (final bad in [null, -1, 1.5, '1', 'x', true]) {
      expect(pickupFromField(bad), isNull, reason: '$bad');
    }
    // 使わない日の場所は読まない
    expect(WeeklySubmissionDay.read({'date': 'd', 'use': false, 'pickup': 1})!.pickup, isNull);
    expect(WeeklySubmissionDay.read({'date': 'd', 'use': true})!.pickup, isNull);
  });
}
