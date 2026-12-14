@Timeout(Duration(seconds: 180))
library;

import 'dart:io';
import 'dart:typed_data';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/audit.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/data/staff_session.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/attendance_record.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/driving_log.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/screens/driving_log_month_screen.dart';
import 'package:linkday_app/screens/driving_log_screen.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/services/attendance_service.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/driving_log_pdf_service.dart';
import 'package:linkday_app/services/driving_log_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_bar_checks.dart';
import '../support/fake_backend.dart';

/// 運転日誌（2026-12-13 段1）
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    DrivingLogService.instance.now = DateTime.now;
    StaffSession.instance.prompter = null;
    await FakeBackend.detach();
  });

  const stamp = AuditStamp(staffId: 's-a', staffName: '職員 冬子');
  // 2026-12-14 は月曜日
  final day = DateTime(2026, 12, 14);
  const dk = '2026-12-14';
  DateTime at(int h, int m) => DateTime(2026, 12, 14, h, m);
  const r1 = LogRider(customerId: 'c1', name: '架空 一郎');
  const r2 = LogRider(customerId: 'c2', name: '架空 花子');
  const r3 = LogRider(customerId: 'c3', name: '見本 次郎');

  // ── 決まり（保存先を使わない）──────────────────────────────

  group('決まり', () {
    test('メーターの数字: 前回より小さい・差が目安を超える・最初の 1 回（前回なし）', () {
      expect(DrivingLog.check(12345, 12354, 100), OdometerIssue.none);
      expect(DrivingLog.check(12345, 12345, 100), OdometerIssue.none);
      expect(DrivingLog.check(12345, 12300, 100), OdometerIssue.smaller);
      expect(DrivingLog.check(12345, 12446, 100), OdometerIssue.tooLarge);
      expect(DrivingLog.check(12345, 12445, 100), OdometerIssue.none);
      expect(DrivingLog.check(null, 5, 100), OdometerIssue.none);
      expect(DrivingLog.num3(1234567), '1,234,567');
      expect(DrivingLog.num3(-12), '-12');
      expect(DrivingLog.num3(null), '');
    });

    test('乗った児童の下書き（案B）: お休み・当日の中止・欠席・お迎えなし（迎えだけ）を外す', () {
      const r4 = LogRider(customerId: 'c4', name: '見本 四郎');
      const r5 = LogRider(customerId: 'c5', name: '見本 五郎');
      final planned = [r1, r2, r3, r4, r5];
      final d = DrivingLogService.draftRiders(planned,
          kind: DrivingKind.pickup,
          cancelled: {'c2'},
          confirmCancelled: {'c3'},
          absent: {'c4'},
          noPickup: {'c5'});
      expect([for (final x in d) x.checked], [true, false, false, false, false]);
      expect([for (final x in d) x.off?.label],
          [null, 'お休み', '当日の中止', '欠席', 'お迎えなし']);
      // 送りでは「お迎えなし」で外さない
      final s = DrivingLogService.draftRiders(planned,
          kind: DrivingKind.dropoff, noPickup: {'c5'});
      expect(s.every((x) => x.checked), isTrue);
    });

    DrivingLog done(String id, String date, int v, int prev, int odo,
            {bool voided = false, int dep = 16}) =>
        DrivingLog(
          id: id,
          dateKey: date,
          kind: DrivingKind.pickup,
          vehicleIndex: v,
          vehicleName: v == 0 ? '車両A' : '車両B',
          departedAt: DateTime.parse('$date ${dep.toString().padLeft(2, '0')}:00:00'),
          returnedAt: DateTime.parse('$date ${(dep + 1).toString().padLeft(2, '0')}:00:00'),
          odometer: odo,
          prevOdometer: prev,
          riders: const [r1],
          planned: const [r1],
          voided: voided,
        );

    test('月の並び（日付 → 出発）と、車ごとの月のキロ数（取り消し・キロ数の無い行は入れない）', () {
      final logs = [
        done('b', '2026-12-02', 1, 500, 520, dep: 9),
        done('a', '2026-12-01', 0, 100, 110),
        done('c', '2026-12-02', 0, 110, 125, dep: 14),
        done('x', '2026-12-02', 0, 125, 999, voided: true),
        DrivingLog(id: 'r', dateKey: '2026-12-01', kind: DrivingKind.dropoff, vehicleIndex: 1,
            vehicleName: '車両B', departedAt: DateTime(2026, 12, 1, 17)),
      ];
      expect([for (final l in DrivingLogService.sortForMonth(logs)) l.id], ['a', 'r', 'b', 'c', 'x']);
      final t = DrivingLogService.monthTotals(logs);
      expect([for (final x in t) '${x.name} ${x.km} ${x.count}'], ['車両A 25 2', '車両B 20 1']);
    });

    test('印刷の中身: Excel と同じ並び。取り消し・出発していない行は出さない。帰社なしは「（帰社なし）」', () {
      final logs = [
        done('a', '2026-12-01', 0, 12345, 12354),
        done('x', '2026-12-01', 0, 1, 2, voided: true),
        const DrivingLog(id: 'n', dateKey: '2026-12-01', kind: DrivingKind.pickup, vehicleIndex: 1,
            vehicleName: '車両B'),
        DrivingLog(id: 'r', dateKey: '2026-12-01', kind: DrivingKind.dropoff, vehicleIndex: 1,
            vehicleName: '車両B', departedAt: DateTime(2026, 12, 1, 17, 30),
            planned: const [r2, r3]),
      ];
      final p = DrivingMonthPrintData.from(year: 2026, month: 12, logs: logs, facilityName: ' 架空の事業所 ');
      expect(DrivingMonthPrintData.headers,
          ['日付', '曜日', '車', 'メーター', 'キロ数', '出発', '帰社', '迎え/送り', '利用者']);
      expect(p.title, '運転日誌　2026年12月');
      expect(p.rows, [
        ['12/1', '火', '車両A', '12,354', '9', '16:00', '17:00', '迎え', '架空 一郎'],
        ['12/1', '火', '車両B', '', '', '17:30', '（帰社なし）', '送り', '架空 花子、見本 次郎'],
      ]);
      expect(p.totals, ['車両A　9 km（1 回）']);
      expect(p.lines.first, '運転日誌　2026年12月');
      expect(p.lines, contains('事業所名　架空の事業所'));
    });

    test('印刷の PDF: A4 横。1 か月分（60 行）でも作れて、見出しは各ページに付く', () async {
      final logs = [
        for (var i = 0; i < 60; i++)
          done('p$i', '2026-12-${(1 + i ~/ 3).toString().padLeft(2, '0')}', i % 2, 1000 + i * 10, 1009 + i * 10, dep: 9 + i % 3),
      ];
      final d = DrivingMonthPrintData.from(year: 2026, month: 12, logs: logs, facilityName: '架空の事業所');
      // 日本語のフォントを指定すれば使う（検証環境で見た目を確かめる用）
      final path = Platform.environment['LINKDAY_PDF_FONT'];
      final font = path != null && File(path).existsSync()
          ? pw.Font.ttf(ByteData.sublistView(Uint8List.fromList(File(path).readAsBytesSync())))
          : null;
      final bytes = await DrivingLogPdfService.buildPdf(d,
          regular: font ?? pw.Font.helvetica(), bold: font ?? pw.Font.helveticaBold());
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      final text = String.fromCharCodes(bytes);
      // A4 横（842 x 595）
      expect(RegExp(r'/MediaBox\s*\[\s*0\s+0\s+841\.\d+\s+595\.\d+').hasMatch(text), isTrue);
      expect(RegExp(r'/Type\s*/Page(?![s\w])').allMatches(text).length, greaterThanOrEqualTo(2));
      final out = Platform.environment['LINKDAY_PDF_OUT'];
      if (out != null) File('$out/driving_month.pdf').writeAsBytesSync(bytes);
    });

    test('直しの記録の中身: 変えた項目だけ・前の値と後の値', () {
      final a = done('a', '2026-12-01', 0, 100, 110);
      final b = a.copyWith(odometer: 111, riders: const [r1, r2], note: '寄り道', driverName: '架空 太郎', driverStaffId: 's-b');
      final c = a.changesTo(b);
      expect([for (final x in c) '${x.label}:${x.before}→${x.after}'],
          ['運転した人:→架空 太郎', 'メーター:110→111', '乗った児童:架空 一郎→架空 一郎、架空 花子', '備考:→寄り道']);
      expect(a.changesTo(a), isEmpty);
    });

    test('直したあとの車の前回の数字: この行のものなら合わせる・取り消しなら前回に戻す・ほかの行なら変えない', () {
      final a = done('a', '2026-12-01', 0, 100, 110);
      const cur = VehicleOdometer(vehicleIndex: 0, vehicleName: '車両A', odometer: 110, logId: 'a');
      expect(DrivingLogService.odometerAfterEdit(a.copyWith(odometer: 112), cur)?.odometer, 112);
      final v = DrivingLogService.odometerAfterEdit(a.copyWith(voided: true), cur);
      expect(v?.odometer, 100);
      expect(v?.logId, isNull);
      expect(DrivingLogService.odometerAfterEdit(a.copyWith(odometer: 112),
          const VehicleOdometer(vehicleIndex: 0, vehicleName: '車両A', odometer: 150, logId: 'z')), isNull);
      expect(DrivingLogService.odometerAfterEdit(a.copyWith(note: 'x'), cur), isNull);
    });

    test('設定: 項目の無い設定は「使わない」・100km。範囲の外は丸める', () {
      final s = AppSettings.fromFirestore({});
      expect(s.drivingLogEnabled, isFalse);
      expect(s.odometerJumpKm, 100);
      expect(AppSettings.fromFirestore({'odometerJumpKm': 5}).odometerJumpKm, 10);
      expect(AppSettings.fromFirestore({'drivingLogEnabled': true}).drivingLogEnabled, isTrue);
    });
  });

  // ── 保存先を使う ────────────────────────────────────────────

  Future<T> io<T>(WidgetTester t, Future<T> Function() f) async =>
      (await t.runAsync(() async {
        final v = await f();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return v;
      })) as T;

  CollectionReference<Map<String, dynamic>> col(String name) {
    final b = FakeBackend.current;
    return b.db.collection(FsPaths.facilities).doc(b.facilityId).collection(name);
  }

  Future<Map<String, dynamic>?> logDoc(WidgetTester t, String id) async =>
      (await io(t, () => col(FsPaths.drivingLogs).doc(id).get())).data();

  Future<void> setUpData(WidgetTester t, {bool enabled = true, bool route = true}) =>
      io(t, () async {
        await FakeBackend.attachWithStaff();
        DrivingLogService.instance.now = () => at(16, 5);
        SettingsService.instance.debugSetSettings(AppSettings(
            drivingLogEnabled: enabled, vehicleCount: 2, vehicleNames: ['車両A', '車両B']));
        final cs = [
          for (final (id, name) in [('c1', '架空 一郎'), ('c2', '架空 花子'), ('c3', '見本 次郎')])
            Customer(id: id, name: name, nameKana: 'カクウ', regularDays: const [1]),
          // 予定の無い児童（探して足す）
          Customer(id: 'c4', name: '例示 四郎', nameKana: 'レイジ シロウ', regularDays: const [3]),
        ];
        for (final c in cs) {
          await CustomerService.instance.addCustomer(c, stamp: stamp);
        }
        // 今週の予定（3 人とも月曜）
        await WeeklyScheduleService.instance
            .getOrCreateSchedule(WeekUtil.weekStartFromDate(day), cs);
        await AttendanceService.instance.ensureDate(day);
        await AttendanceService.instance.upsertRecord(
            AttendanceRecord(customerId: 'c2', customerName: '架空 花子', dateKey: dk,
                status: AttendanceStatus.absent, absenceReason: '通院'),
            stamp: stamp);
        await AttendanceService.instance.upsertRecord(
            AttendanceRecord(customerId: 'c3', customerName: '見本 次郎', dateKey: dk,
                status: AttendanceStatus.present, checkInTime: at(15, 0)),
            stamp: stamp);
        if (route) {
          TransportStop stop(String id, String name, int i) => TransportStop(
              customerId: id, customerName: name, address: '架空の住所', orderIndex: i,
              scheduledTime: '15:3$i');
          await TransportPlanService.instance.saveRoute(
              TransportVehicleRoute(
                  id: 'route-a',
                  vehicleName: '車両A',
                  vehicleIndex: 0,
                  transportType: TransportType.pickup,
                  dateKey: dk,
                  stops: [stop('c1', '架空 一郎', 0), stop('c2', '架空 花子', 1)]),
              stamp: stamp);
        }
      });

  Future<void> open(WidgetTester t, Widget home, {Size size = const Size(390, 844)}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: home));
    await io(t, () async {});
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await io(t, () async {});
    await t.pumpAndSettle();
  }

  Future<void> enter(WidgetTester t, String key, String v) async {
    final f = find.byKey(Key(key));
    await t.ensureVisible(f);
    await t.enterText(f, v);
    await t.pumpAndSettle();
  }

  const planId = '${dk}_pickup_0';

  testWidgets('帯の上の「月の一覧」・印刷の印が帯の色の上で読める（2026-12-14 オレンジの上にオレンジで見えなかった）', (t) async {
    await setUpData(t);
    await open(t, DrivingLogScreen(initialDate: day));
    expect(find.byKey(const Key('driveOpenMonth')), findsOneWidget);
    expectAppBarReadable(t);
    await open(t, DrivingLogMonthScreen(initialMonth: day), size: const Size(1280, 900));
    expectAppBarReadable(t);
  });

  testWidgets('幅 390: 出発 → 帰社（最初の 1 回・欠席の児童は外れた下書き）→ 前回の数字が残る', (t) async {
    await setUpData(t);
    await open(t, DrivingLogScreen(initialDate: day));
    expect(find.byKey(const Key('driveCard_$planId')), findsOneWidget);
    expect(find.text('乗る予定（2人）: 架空 一郎、架空 花子'), findsOneWidget);
    // 出発: 押した担当者・押したときの端末の時刻
    await tap(t, find.byKey(const Key('driveDepart_$planId')));
    var d = (await logDoc(t, planId))!;
    expect(d['driverName'], '職員 冬子');
    expect(d['driverStaffId'], 's-a');
    expect((d['departedAt'] as Timestamp).toDate(), at(16, 5));
    expect(d['source'], 'plan');
    expect(d['routeId'], 'route-a');
    expect(d['createdAt'], isNotNull);
    expect(d['editCount'], 0);
    expect(find.text('出発　16:05'), findsOneWidget);

    // 帰社
    DrivingLogService.instance.now = () => at(17, 10);
    await tap(t, find.byKey(const Key('driveReturn_$planId')));
    expect(find.byKey(const Key('driveFirstHint')), findsOneWidget);
    // 欠席の児童はチェックが外れて、理由が出る
    expect(t.widget<CheckboxListTile>(find.byKey(const Key('driveRider_c1'))).value, isTrue);
    expect(t.widget<CheckboxListTile>(find.byKey(const Key('driveRider_c2'))).value, isFalse);
    expect(find.text('欠席'), findsOneWidget);
    // 最初の 1 回の数字が無いと保存しない
    await enter(t, 'driveOdometer', '12354');
    await tap(t, find.byKey(const Key('driveReturnSave')));
    expect(find.byKey(const Key('driveReturnError')), findsOneWidget);
    await enter(t, 'driveFirstOdometer', '12345');
    expect(find.text('走ったキロ数: 9 km'), findsOneWidget);
    await tap(t, find.byKey(const Key('driveReturnSave')));
    d = (await logDoc(t, planId))!;
    expect((d['returnedAt'] as Timestamp).toDate(), at(17, 10));
    expect(d['odometer'], 12354);
    expect(d['prevOdometer'], 12345);
    expect(d['riders'], [{'customerId': 'c1', 'name': '架空 一郎'}]);
    expect(d['planned'], [
      {'customerId': 'c1', 'name': '架空 一郎'},
      {'customerId': 'c2', 'name': '架空 花子'},
    ]);
    final o = (await io(t, () => col(FsPaths.vehicleOdometers).doc('0').get())).data()!;
    expect(o['odometer'], 12354);
    expect(o['logId'], planId);
    expect(find.byKey(const Key('driveState_$planId')), findsOneWidget);
    expect(find.text('帰社済み'), findsOneWidget);
    expect(find.byKey(const Key('driveDiff_$planId')), findsOneWidget);
    expect(find.text('メーター　12,354（9 km）'), findsOneWidget);
  });

  testWidgets('帰社のメーター: 前回の数字を大きく出す。小さい数字・差が大きすぎる数字は確かめる', (t) async {
    await setUpData(t);
    await io(t, () => col(FsPaths.vehicleOdometers).doc('0').set({
          'vehicleIndex': 0, 'vehicleName': '車両A', 'odometer': 12354, 'at': null, 'logId': 'old'}));
    await open(t, DrivingLogScreen(initialDate: day));
    await tap(t, find.byKey(const Key('driveDepart_$planId')));
    await tap(t, find.byKey(const Key('driveReturn_$planId')));
    expect(find.text('12,354 km'), findsOneWidget);
    expect(find.byKey(const Key('driveFirstHint')), findsNothing);
    await enter(t, 'driveOdometer', '12300');
    await tap(t, find.byKey(const Key('driveReturnSave')));
    expect(find.byKey(const Key('odometerSmaller')), findsOneWidget);
    await tap(t, find.byKey(const Key('odometerRetry')));
    expect((await logDoc(t, planId))!['returnedAt'], isNull);
    await enter(t, 'driveOdometer', '12500');
    await tap(t, find.byKey(const Key('driveReturnSave')));
    expect(find.byKey(const Key('odometerTooLarge')), findsOneWidget);
    await tap(t, find.byKey(const Key('odometerKeep')));
    final d = (await logDoc(t, planId))!;
    expect(d['odometer'], 12500);
    expect(d['prevOdometer'], 12354);
  });

  testWidgets('送りに出る（計画に無い運行）: お送りを使わない設定でも、在室中の児童を選んで出発できる', (t) async {
    await setUpData(t, route: false);
    expect(SettingsService.instance.getSettings().dropoffEnabled, isFalse);
    await open(t, DrivingLogScreen(initialDate: day));
    expect(find.byKey(const Key('driveEmpty')), findsOneWidget);
    await tap(t, find.byKey(const Key('driveStartManual')));
    // 車を選ばないと出発しない
    await tap(t, find.byKey(const Key('driveStartGo')));
    expect(find.byKey(const Key('driveStartError')), findsOneWidget);
    // 在室中（c3）が先、今日の予定（c1・c2）が次
    final order = [
      for (final id in ['c3', 'c1', 'c2'])
        t.getTopLeft(find.byKey(Key('driveStartRider_$id'))).dy
    ];
    expect(order[0] < order[1] && order[1] < order[2], isTrue);
    await tap(t, find.byKey(const Key('driveVehicle_1')));
    await tap(t, find.byKey(const Key('driveStartRider_c3')));
    // ほかの児童を探して足す
    await tap(t, find.byKey(const Key('driveStartRiderAddOther')));
    // 一覧にいる児童は出さない
    await t.enterText(find.byKey(const Key('riderSearchField')), '一郎');
    await t.pumpAndSettle();
    expect(find.byKey(const Key('riderSearch_c1')), findsNothing);
    await t.enterText(find.byKey(const Key('riderSearchField')), 'シロウ');
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('riderSearch_c4')));
    await tap(t, find.byKey(const Key('driveStartGo')));
    final snap = await io(t, () => col(FsPaths.drivingLogs).get());
    expect(snap.docs.length, 1);
    final doc = snap.docs.single;
    expect(doc.id, startsWith('${dk}_manual_'));
    final d = doc.data();
    expect(d['source'], 'manual');
    expect(d['kind'], 'dropoff');
    expect(d['vehicleIndex'], 1);
    expect(d['vehicleName'], '車両B');
    expect(d['routeId'], isNull);
    expect(d['planned'], [
      {'customerId': 'c3', 'name': '見本 次郎'},
      {'customerId': 'c4', 'name': '例示 四郎'},
    ]);
    expect(find.text('車両B　送り'), findsOneWidget);
    expect(find.text('計画に無い運行'), findsOneWidget);
    // そのあとは同じ流れ（帰社の下書きは選んだ児童）
    await tap(t, find.byKey(Key('driveReturn_${doc.id}')));
    expect(t.widget<CheckboxListTile>(find.byKey(const Key('driveRider_c3'))).value, isTrue);
    expect(t.widget<CheckboxListTile>(find.byKey(const Key('driveRider_c4'))).value, isTrue);
  });

  testWidgets('出発の押し間違いを取り消す: 計画の運行は出発前に戻り、直しの記録が残る', (t) async {
    await setUpData(t);
    await open(t, DrivingLogScreen(initialDate: day));
    await tap(t, find.byKey(const Key('driveDepart_$planId')));
    await tap(t, find.byKey(const Key('driveUndo_$planId')));
    await tap(t, find.byKey(const Key('driveUndoOk')));
    final d = (await logDoc(t, planId))!;
    expect(d['departedAt'], isNull);
    expect(d['driverName'], '');
    expect(d['editCount'], 1);
    final e = (await io(t, () => col(FsPaths.drivingLogs).doc(planId).collection('edits').doc(d['lastEditId'] as String).get())).data()!;
    expect(e['logId'], planId);
    expect(e['reason'], '出発の押し間違い');
    expect([for (final c in e['changes'] as List) c['field']], ['driverName', 'departedAt']);
    expect(e['updatedByStaffName'], '職員 冬子');
    expect(find.byKey(const Key('driveDepart_$planId')), findsOneWidget);
  });

  testWidgets('担当者が選ばれていなければ出発しない', (t) async {
    await setUpData(t);
    await io(t, () async => StaffSession.instance.debugSet(facilityId: FakeBackend.defaultFacilityId, staffId: null));
    StaffSession.instance.prompter = () async => null;
    await open(t, DrivingLogScreen(initialDate: day));
    await tap(t, find.byKey(const Key('driveDepart_$planId')));
    expect(await logDoc(t, planId), isNull);
    expect(find.text('担当者を選ぶと記録できます'), findsOneWidget);
  });

  Future<void> seedMonth(WidgetTester t) => io(t, () async {
        Map<String, dynamic> row(String date, int v, int prev, int odo, int h,
                {bool voided = false, List<LogRider> riders = const [r1]}) =>
            {
              ...DrivingLog(
                id: 'x',
                dateKey: date,
                kind: DrivingKind.pickup,
                vehicleIndex: v,
                vehicleName: v == 0 ? '車両A' : '車両B',
                driverStaffId: 's-a',
                driverName: '職員 冬子',
                departedAt: DateTime.parse('$date ${h.toString().padLeft(2, '0')}:00:00'),
                returnedAt: DateTime.parse('$date ${(h + 1).toString().padLeft(2, '0')}:00:00'),
                odometer: odo,
                prevOdometer: prev,
                riders: riders,
                planned: const [r1],
                voided: voided,
              ).toFirestoreData(),
              'createdAt': Timestamp.fromDate(DateTime(2026, 12, 1)),
            };
        await col(FsPaths.drivingLogs).doc('2026-12-01_pickup_0').set(row('2026-12-01', 0, 12345, 12354, 15));
        await col(FsPaths.drivingLogs).doc('2026-12-01_pickup_1').set(row('2026-12-01', 1, 500, 512, 15, riders: const [r1, r2]));
        await col(FsPaths.drivingLogs).doc('2026-12-02_pickup_0').set(row('2026-12-02', 0, 12354, 12370, 15));
        await col(FsPaths.drivingLogs).doc('2026-12-02_manual_abcdef123456').set(
            {...row('2026-12-02', 0, 12370, 12999, 17, voided: true), 'source': 'manual', 'kind': 'dropoff'});
        await col(FsPaths.drivingLogs).doc('2026-11-30_pickup_0').set(row('2026-11-30', 0, 12000, 12345, 15));
        await col(FsPaths.vehicleOdometers).doc('0').set({
          'vehicleIndex': 0, 'vehicleName': '車両A', 'odometer': 12370, 'at': null, 'logId': '2026-12-02_pickup_0'});
      });

  testWidgets('月の一覧（1280）: Excel と同じ並び・印・車ごとの合計。行を押して直すと直しの記録と前回の数字も合わせる', (t) async {
    await setUpData(t, route: false);
    await seedMonth(t);
    DrivingMonthPrintData? printed;
    await open(
        t,
        DrivingLogMonthScreen(
            initialMonth: day,
            printer: (d, y, m) async => printed = d),
        size: const Size(1280, 900));
    expect(find.byKey(const Key('driveMonthTable')), findsOneWidget);
    // 11 月の行は出さない。取り消しの行は出す（印つき）
    expect(find.byKey(const ValueKey('driveMonthRow_2026-11-30_pickup_0')), findsNothing);
    expect(find.byKey(const ValueKey('driveMonthRow_2026-12-02_manual_abcdef123456')), findsOneWidget);
    expect(find.text('取り消し'), findsOneWidget);
    expect(find.text('計画と違う'), findsOneWidget);
    // 取り消しは合計に入れない
    expect(find.text('車両A　25 km（2 回）'), findsOneWidget);
    expect(find.text('車両B　12 km（1 回）'), findsOneWidget);

    // 印刷（取り消しは出さない）
    await tap(t, find.byKey(const Key('driveMonthPrint')));
    expect(printed!.rows.length, 3);
    expect(printed!.rows.first, ['12/1', '火', '車両A', '12,354', '9', '15:00', '16:00', '迎え', '架空 一郎']);

    // 12/2 の車両A を直す（前回の数字もこの行のもの）
    await tap(t, find.text('12,370'));
    await enter(t, 'driveEditOdometer', '12371');
    await enter(t, 'driveEditReason', '読み間違い');
    await tap(t, find.byKey(const Key('driveEditSave')));
    final d = (await logDoc(t, '2026-12-02_pickup_0'))!;
    expect(d['odometer'], 12371);
    expect(d['editCount'], 1);
    final e = (await io(t, () => col(FsPaths.drivingLogs).doc('2026-12-02_pickup_0').collection('edits').get())).docs.single.data();
    expect(e['changes'], [{'field': 'odometer', 'before': '12,370', 'after': '12,371'}]);
    expect(e['reason'], '読み間違い');
    final o = (await io(t, () => col(FsPaths.vehicleOdometers).doc('0').get())).data()!;
    expect(o['odometer'], 12371);
    expect(find.text('直した 1回'), findsOneWidget);
    expect(find.text('車両A　26 km（2 回）'), findsOneWidget);
  });

  testWidgets('月の一覧で取り消しの印を付けると、合計から外れ、直しの記録が残る（行は消えない）', (t) async {
    await setUpData(t, route: false);
    await seedMonth(t);
    await open(t, DrivingLogMonthScreen(initialMonth: day), size: const Size(1280, 900));
    await tap(t, find.text('512'));
    await tap(t, find.byKey(const Key('driveEditVoided')));
    await tap(t, find.byKey(const Key('driveEditSave')));
    final d = (await logDoc(t, '2026-12-01_pickup_1'))!;
    expect(d['voided'], isTrue);
    expect(d['editCount'], 1);
    expect(find.byKey(const ValueKey('driveMonthRow_2026-12-01_pickup_1')), findsOneWidget);
    expect(find.byKey(const Key('driveMonthTotal_1')), findsNothing);
  });

  testWidgets('月の一覧は幅 390 でもはみ出さない（1 行を 1 枚のカードで）', (t) async {
    await setUpData(t, route: false);
    await seedMonth(t);
    await open(t, DrivingLogMonthScreen(initialMonth: day));
    expect(find.byKey(const Key('driveMonthTable')), findsNothing);
    expect(find.byKey(const ValueKey('driveMonthRow_2026-12-01_pickup_0')), findsOneWidget);
  });

  testWidgets('ホームの入口: 運転日誌を使わない設定では出さない・使う設定では送迎計画の次に出す', (t) async {
    await setUpData(t, enabled: false, route: false);
    await open(t, const HomeScreen(), size: const Size(1280, 900));
    expect(find.text('運転日誌'), findsNothing);
    await io(t, () async => SettingsService.instance.debugSetSettings(AppSettings(
        drivingLogEnabled: true, vehicleCount: 2, vehicleNames: ['車両A', '車両B'])));
    await t.pumpAndSettle();
    expect(find.text('運転日誌'), findsOneWidget);
    final transport = t.getTopLeft(find.text('送迎計画'));
    final drive = t.getTopLeft(find.text('運転日誌'));
    final attendance = t.getTopLeft(find.text('出席管理'));
    expect(drive.dy > transport.dy || drive.dx > transport.dx, isTrue);
    expect(attendance.dy > drive.dy || attendance.dx > drive.dx, isTrue);
  });

  testWidgets('設定の運転日誌: ほかの欄（車両）を保存しても「使う」は戻らない', (t) async {
    await setUpData(t, enabled: false, route: false);
    await io(t, () async {
      // 保存先に設定が全部ある状態から（ほかの端末で保存したのと同じ）
      await col(FsPaths.settings).doc(FsPaths.settingsDocId).set(AppSettings(
          vehicleCount: 2, vehicleNames: ['車両A', '車両B']).toFirestoreData());
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await SettingsService.instance.updateDrivingLog(enabled: true, odometerJumpKm: 150);
      await SettingsService.instance.updateVehicles(2, ['車両A', '車両C'], [5, 6]);
    });
    final s = SettingsService.instance.getSettings();
    expect(s.drivingLogEnabled, isTrue);
    expect(s.odometerJumpKm, 150);
    expect(s.vehicleNames, ['車両A', '車両C']);
    final saved = (await io(t, () => col(FsPaths.settings).doc(FsPaths.settingsDocId).get())).data()!;
    expect(saved['drivingLogEnabled'], isTrue);
    expect(saved['odometerJumpKm'], 150);
  });
}
