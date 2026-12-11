@Timeout(Duration(seconds: 150))
library;

import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/screens/settings_screen.dart';
import 'package:linkday_app/screens/transport_screen.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/next_day_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/transport_pdf_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/fold_helpers.dart';

/// 設定「帰りのお送りも行う」（2026-12-01。既定は行わない）
///
/// 行わないときは、送迎計画のお送りのタブ・人数・注意、翌日予約選択のお送り、
/// PDF のお送りの部分を出さず、自動グループ分けもお迎えだけ。
/// 行うにすると今までどおり。すでにあるお送りのデータは消さない。
void main() {
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('linkday_dropoff_');
    Hive.init(tmp.path);
    await SettingsService.instance.init();
    await initializeDateFormatting('ja');
  });

  tearDownAll(() async {
    await Hive.close();
    await tmp.delete(recursive: true);
  });

  String keyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  void setDropoff(bool on) {
    final s = SettingsService.instance.getSettings();
    SettingsService.instance.debugSetSettings(AppSettings(
      facilityName: s.facilityName,
      vehicleCount: 2,
      vehicleNames: const ['車両A', '車両B'],
      vehicleCapacities: const [2, 2],
      dropoffEnabled: on,
    ));
  }

  TransportVehicleRoute route(TransportType type, String date, List<String> ids,
          {int capacity = 2, int v = 0}) =>
      TransportVehicleRoute(
        vehicleName: type == TransportType.pickup ? '車両A' : '車両B',
        vehicleIndex: v,
        transportType: type,
        dateKey: date,
        capacity: capacity,
        stops: [
          for (final id in ids)
            TransportStop(customerId: id, customerName: '送迎 $id', address: '$id の家'),
        ],
      );

  group('設定の値', () {
    test('既定は「行わない」。項目の無い古い設定も「行わない」。保存の形で往復する', () {
      expect(AppSettings().dropoffEnabled, isFalse);
      expect(AppSettings.fromFirestore(const {'facilityName': 'x'}).dropoffEnabled,
          isFalse);
      final on = AppSettings(dropoffEnabled: true);
      expect(on.toFirestoreData()['dropoffEnabled'], true);
      expect(AppSettings.fromFirestore(on.toFirestoreData()).dropoffEnabled, isTrue);
    });

    test('「行う」にすると、その項目だけを書く（ほかの設定は変えない）', () async {
      SharedPreferences.setMockInitialValues({});
      await FakeBackend.attachWithStaff();
      final doc = FacilityContext.instance
          .col(FsPaths.settings)
          .doc(FsPaths.settingsDocId);
      await doc.set({...AppSettings(facilityName: '架空').toFirestoreData()});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await SettingsService.instance.updateDropoffEnabled(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final d = (await doc.get()).data()!;
      expect(d['dropoffEnabled'], true);
      expect(d['facilityName'], '架空');
      expect(d['updatedByStaffName'], '職員 冬子');
      await FakeBackend.detach();
    });
  });

  group('翌日予約選択・PDF', () {
    final routes = [
      route(TransportType.pickup, '2026-12-02', ['c1']),
      route(TransportType.dropoff, '2026-12-02', ['c1']),
    ];

    test('行わないときは、車の行にお送りを出さない', () {
      expect(NextDayTransport.routeParts('c1', routes, includeDropoff: false),
          ['お迎え 車両A']);
      expect(NextDayTransport.routeParts('c1', routes), ['お迎え 車両A', 'お送り 車両B']);
    });

    test('PDF: 行わないときは【お送り】の部分・お送りの注意を出さない', () async {
      expect(TransportPdfService.sectionTitles(routes, includeDropoff: false),
          ['【お迎え】']);
      expect(TransportPdfService.sectionTitles(routes), ['【お迎え】', '【お送り】']);
      expect(TransportPdfService.typesFor(false), [TransportType.pickup]);
      final bytes = await TransportPdfService.buildPdf('2026-12-02', routes,
          includeDropoff: false,
          regular: pw.Font.helvetica(),
          bold: pw.Font.helveticaBold());
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
    });
  });

  group('送迎計画の画面', () {
    Future<void> ms(WidgetTester t, int n) async {
      for (var left = n; left > 0; left -= 16) {
        await t.pump(const Duration(milliseconds: 16));
      }
    }

    final today = DateTime.now();
    final cs = [
      for (final id in ['p', 'q', 'r'])
        Customer(
            id: id,
            name: '送迎 $id',
            nameKana: 'ソウゲイ $id',
            regularDays: const [1, 2, 3, 4, 5, 6, 7],
            transportLocations: ['$id の家']),
    ];

    Future<void> seed(WidgetTester t) => t.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          await FakeBackend.attachWithStaff();
          for (final c in cs) {
            await CustomerService.instance.addCustomer(c);
          }
          await WeeklyScheduleService.instance
              .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
          // お迎えは定員内、お送りは定員超過（お送りの注意が出るかで確かめる）
          await TransportPlanService.instance.saveRoute(
              route(TransportType.pickup, keyOf(today), ['p', 'q']));
          await TransportPlanService.instance.saveRoute(route(
              TransportType.dropoff, keyOf(today), ['p', 'q', 'r'],
              v: 1));
          await Future<void>.delayed(const Duration(milliseconds: 40));
        });

    Future<void> open(WidgetTester t) async {
      await t.binding.setSurfaceSize(const Size(820, 1180));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await ms(t, 900);
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await FakeBackend.detach();
      });
    }

    testWidgets('行わない: お送りのタブ・人数・注意を出さない。行うにすると戻り、データは残っている',
        (t) async {
      await seed(t);
      setDropoff(false);
      await open(t);
      expect(find.byType(TabBar), findsNothing);
      expect(find.byKey(const Key('transportTabDropoff')), findsNothing);
      expect(t.widget<Text>(find.byKey(const Key('transportTabPickup'))).data,
          'お迎え（2名）');
      expect(find.textContaining('お送り'), findsNothing, reason: '画面のどこにも出さない');
      expect(find.byKey(const Key('transportShortage')), findsNothing,
          reason: 'お送りの定員超過は注意に出さない');
      expect(t.takeException(), isNull);

      // 「行う」にすると今までどおり（タブ・お送りの人数・注意）
      setDropoff(true);
      await ms(t, 600);
      expect(find.byType(TabBar), findsOneWidget);
      expect(t.widget<Text>(find.byKey(const Key('transportTabDropoff'))).data,
          'お送り（3名）');
      expect(find.byKey(const Key('transportShortage')), findsOneWidget);
      expect(
          TransportPlanService.instance.getDropoffRoutes(keyOf(today)).single
              .stops
              .length,
          3,
          reason: 'お送りのデータは消えていない');
      await close(t);
    });

    testWidgets('行わない: 自動グループ分けはお迎えだけ（お送りは作らない・消さない）', (t) async {
      await seed(t);
      setDropoff(false);
      await open(t);
      await t.tap(find.byTooltip('自動グループ分け'));
      await ms(t, 400);
      await t.tap(find.text('簡易（定員均等）').last);
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await ms(t, 600);
      final pickup = TransportPlanService.instance.getPickupRoutes(keyOf(today));
      final dropoff = TransportPlanService.instance.getDropoffRoutes(keyOf(today));
      expect(pickup.length, 2, reason: 'お迎えは設定の 2 台で作り直した');
      expect({for (final r in pickup) ...r.stops.map((s) => s.customerId)},
          {'p', 'q', 'r'});
      expect(dropoff.length, 1, reason: 'お送りは作らず、元のルートも消さない');
      expect(dropoff.single.stops.length, 3);
      expect(find.textContaining('お送り'), findsNothing);
      await close(t);
    });
  });

  group('設定画面', () {
    testWidgets('「帰りのお送りも行う」を押すと保存される（押せる範囲 48）', (t) async {
      await t.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        await FakeBackend.attachWithStaff();
      });
      await t.binding.setSurfaceSize(const Size(900, 3000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(const MaterialApp(home: SettingsScreen()));
      await openAllFolds(t, 'settings');
      await t.pump(const Duration(milliseconds: 500));
      final sw = find.byKey(const Key('settingsDropoffEnabled'));
      expect(t.getSize(sw).height, greaterThanOrEqualTo(48));
      expect(t.widget<SwitchListTile>(sw).value, isFalse);
      await t.runAsync(() async {
        await t.tap(sw);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await t.pump(const Duration(milliseconds: 100));
      expect(SettingsService.instance.getSettings().dropoffEnabled, isTrue);
      expect(t.widget<SwitchListTile>(sw).value, isTrue);
      final stored = await t.runAsync(() async => (await FacilityContext.instance
              .col(FsPaths.settings)
              .doc(FsPaths.settingsDocId)
              .get())
          .data());
      expect(stored!['dropoffEnabled'], true);
      await t.pumpWidget(const SizedBox.shrink());
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await FakeBackend.detach();
      });
    });
  });
}
