@Timeout(Duration(seconds: 150))
library;

import 'dart:io';
import 'dart:typed_data';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/transport_plan.dart';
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

/// 送迎計画の便（2026-12-02）
///
/// - ルートを車 × 便で持つ。今あるルート（便の項目なし）は 1 便として読む
/// - 画面は便ごとに車を並べ、車の見出しに時刻の範囲と人数。便の追加・便の間の移動
/// - PDF も便ごとに出し、停留所にお迎えの時刻
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(FakeBackend.detach);

  String keyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  TransportStop stop(String id, {String? time}) => TransportStop(
      customerId: id, customerName: '架空 $id', address: '$id の家', pickupTime: time);

  TransportVehicleRoute route(int v, int trip, List<TransportStop> stops,
          {String date = '2026-12-02', TransportType type = TransportType.pickup}) =>
      TransportVehicleRoute(
        vehicleName: '車両${String.fromCharCode(65 + v)}',
        vehicleIndex: v,
        transportType: type,
        dateKey: date,
        trip: trip,
        capacity: 4,
        stops: stops,
      );

  group('持ち方', () {
    test('1 便の保存先は今までと同じ名前。2 便からは末尾に _t{便}。便の番号を足して保存する', () {
      expect(TransportPlanService.docIdOf('2026-12-02', 1, TransportType.pickup),
          '2026-12-02_pickup_1');
      expect(TransportPlanService.docIdOf('2026-12-02', 1, TransportType.pickup, trip: 2),
          '2026-12-02_pickup_1_t2');
      final r = route(0, 2, [stop('a', time: '14:40')]);
      final d = r.toFirestoreData();
      expect(d['trip'], 2);
      expect((d['stops'] as List).single['pickupTime'], '14:40');
      final back = TransportVehicleRoute.fromFirestore(d);
      expect(back.trip, 2);
      expect(back.stops.single.pickupTime, '14:40');
    });

    test('今あるルート（便の項目なし）は 1 便として読める。既存の項目の名前と意味は変えない', () async {
      await FakeBackend.attachWithStaff();
      // 2026-12-02 より前の形のまま置く
      await FacilityContext.instance
          .col(FsPaths.transportRoutes)
          .doc('2026-12-02_pickup_0')
          .set({
        'routeId': 'old-route',
        'date': '2026-12-02',
        'transportType': 'pickup',
        'vehicleIndex': 0,
        'vehicleName': '車両A',
        'capacity': 5,
        'stops': [
          {'customerId': 'a', 'customerName': '架空 a', 'address': 'a の家', 'orderIndex': 0},
        ],
      });
      await TransportPlanService.instance.ensureDate('2026-12-02');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final r = TransportPlanService.instance.getPickupRoutes('2026-12-02').single;
      expect(r.trip, 1);
      expect(r.id, 'old-route');
      expect(r.stops.single.customerId, 'a');
      expect(TransportPlanService.instance.tripsOf('2026-12-02', TransportType.pickup), [1]);
      // そのまま保存しても同じ保存先（名前は変わらない）
      await TransportPlanService.instance.saveRoute(r);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final docs = await FacilityContext.instance.col(FsPaths.transportRoutes).get();
      expect(docs.docs.map((d) => d.id), ['2026-12-02_pickup_0']);
      expect(docs.docs.single.data()['trip'], 1);
    });

    test('便を足す・便の間で移す（両方のルートを一度に書く）。並びは便・車の順', () async {
      await FakeBackend.attachWithStaff();
      await SettingsService.instance.updateVehicles(2, ['車両A', '車両B'], [4, 4]);
      final svc = TransportPlanService.instance;
      await svc.ensureDate('2026-12-02');
      final r1 = route(0, 1, [stop('a'), stop('b')]);
      await svc.saveRoute(r1);
      expect(await svc.addTrip('2026-12-02', TransportType.pickup), 2);
      final routes = svc.getPickupRoutes('2026-12-02');
      expect([for (final r in routes) (r.trip, r.vehicleIndex)], [(1, 0), (2, 0), (2, 1)]);
      final t2b = routes.last;
      await svc.moveStop(r1, 1, t2b);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final stored = {
        for (final d in (await FacilityContext.instance.col(FsPaths.transportRoutes).get()).docs)
          d.id: [for (final s in d.data()['stops'] as List) s['customerId']]
      };
      expect(stored, {
        '2026-12-02_pickup_0': ['a'],
        '2026-12-02_pickup_0_t2': [],
        '2026-12-02_pickup_1_t2': ['b'],
      });
    });

    test('翌日予約選択の車の表示: 2 便からのルートがあれば便も出す', () {
      final routes = [route(0, 1, [stop('a')]), route(1, 2, [stop('b')])];
      expect(NextDayTransport.routeParts('b', routes), ['お迎え 車両B・2便']);
      expect(NextDayTransport.routeParts('a', [route(0, 1, [stop('a')])]), ['お迎え 車両A']);
    });
  });

  group('PDF', () {
    setUpAll(() => initializeDateFormatting('ja'));
    Future<(pw.Font, pw.Font)> fonts() async {
      final path = Platform.environment['LINKDAY_PDF_FONT'];
      if (path != null && File(path).existsSync()) {
        final f = pw.Font.ttf(ByteData.sublistView(
            Uint8List.fromList(File(path).readAsBytesSync())));
        return (f, f);
      }
      return (pw.Font.helvetica(), pw.Font.helveticaBold());
    }

    test('便ごとの見出し（時刻の範囲）と、停留所のお迎えの時刻（予定の時刻 → 写し）', () async {
      final t1 = [route(0, 1, [stop('a', time: '14:40'), stop('b', time: '15:00')])];
      expect(TransportPdfService.tripTitle(1, t1, const {}), '1便　14:40〜15:00');
      expect(TransportPdfService.tripTitle(1, t1, const {'a': '14:30'}), '1便　14:30〜15:00');
      expect(TransportPdfService.tripTitle(2, [route(0, 2, [stop('c')])], const {}), '2便');
      expect(TransportPdfService.stopTime(stop('c', time: '13:00'), const {'c': null}), '13:00');
      final (r, b) = await fonts();
      final bytes = await TransportPdfService.buildPdf(
          '2026-12-02',
          [...t1, route(0, 2, [stop('c', time: '16:00')])],
          pickupTimes: const {'a': '14:40'},
          regular: r,
          bold: b);
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      final out = Platform.environment['LINKDAY_PDF_OUT'];
      if (out != null) File('$out/transport_trips.pdf').writeAsBytesSync(bytes);
    });
  });

  group('画面', () {
    Future<void> ms(WidgetTester t, int n) async {
      for (var left = n; left > 0; left -= 16) {
        await t.pump(const Duration(milliseconds: 16));
      }
    }

    Customer child(String id) => Customer(
        id: id,
        name: '架空 $id',
        nameKana: 'カクウ $id',
        regularDays: const [1, 2, 3, 4, 5, 6, 7],
        transportLocations: ['$id の家']);

    for (final size in const [Size(390, 844), Size(820, 1180), Size(1280, 900)]) {
      testWidgets('幅 ${size.width.toInt()}: 便ごとに車を並べ、見出しに時刻の範囲と人数。便の間で移せる',
          (t) async {
        final today = DateTime.now();
        final dk = keyOf(today);
        final cs = [child('a'), child('b'), child('c')];
        await t.runAsync(() async {
          await FakeBackend.attachWithStaff();
          await SettingsService.instance.updateVehicles(2, ['車両A', '車両B'], [4, 4]);
          for (final c in cs) {
            await CustomerService.instance.addCustomer(c);
          }
          await WeeklyScheduleService.instance
              .getOrCreateSchedule(WeekUtil.weekStartFromDate(today), cs);
          await WeeklyScheduleService.instance.setPickupTime(today, 'a', '14:40');
          await WeeklyScheduleService.instance.setPickupTime(today, 'b', '15:00');
          await WeeklyScheduleService.instance.setPickupTime(today, 'c', '16:20');
          await TransportPlanService.instance.saveRoutes([
            route(0, 1, [stop('a'), stop('b')], date: dk),
            route(1, 1, [], date: dk),
            route(0, 2, [stop('c')], date: dk),
          ]);
          await Future<void>.delayed(const Duration(milliseconds: 40));
        });
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(MaterialApp(
            home: TransportScreen(scheduledCustomersLoader: (_) async => cs)));
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await ms(t, 900);
        expect(t.takeException(), isNull);

        String text(Key k) => t.widget<Text>(find.byKey(k)).data ?? '';
        expect(text(const ValueKey('transportTripRange_1')), '14:40〜15:00');
        expect(text(const ValueKey('transportTripCount_1')), '2名');
        final routes = TransportPlanService.instance.getPickupRoutes(dk);
        final a1 = routes.firstWhere((r) => r.trip == 1 && r.vehicleIndex == 0);
        expect(find.byKey(ValueKey('${a1.id}_timeRange')), findsOneWidget);
        expect(find.descendant(of: find.byKey(ValueKey('${a1.id}_timeRange')),
            matching: find.text('14:40〜15:00')), findsOneWidget);
        expect(find.descendant(of: find.byKey(ValueKey('${a1.id}_count')),
            matching: find.text('2/4名')), findsOneWidget);

        // 2 便の見出しは 1 便の車のあと
        await t.scrollUntilVisible(find.byKey(const ValueKey('transportTrip_2')), 200,
            scrollable: find.byType(Scrollable).last);
        await ms(t, 200);
        expect(text(const ValueKey('transportTripRange_2')), '16:20');

        // 1 便の車両A の b を 2 便の車両A へ移す（押せる範囲 48）
        await t.scrollUntilVisible(find.byKey(ValueKey('${a1.id}_stop_1_move')), -200,
            scrollable: find.byType(Scrollable).last);
        await ms(t, 200);
        final move = find.byKey(ValueKey('${a1.id}_stop_1_move'));
        expect(t.getSize(move).height, greaterThanOrEqualTo(48));
        expect(t.getSize(move).width, greaterThanOrEqualTo(48));
        expect(t.getRect(move).right, lessThanOrEqualTo(size.width));
        await t.tap(move);
        await ms(t, 400);
        final dest = find.byKey(const ValueKey('transportMoveTo_2_0'));
        expect(t.getSize(dest).height, greaterThanOrEqualTo(48));
        await t.tap(dest);
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await ms(t, 600);
        final after = TransportPlanService.instance.getPickupRoutes(dk);
        expect([for (final r in after) [for (final s in r.stops) s.customerId]],
            [['a'], [], ['c', 'b']]);
        expect(text(const ValueKey('transportTripRange_1')), '14:40');
        expect(t.takeException(), isNull);

        // 便を足す（3 便。車ごとに空のルート）
        final add = find.byKey(const Key('transportAddTrip'));
        await t.scrollUntilVisible(add, 300, scrollable: find.byType(Scrollable).last);
        await ms(t, 200);
        expect(t.getSize(add).height, greaterThanOrEqualTo(48));
        await t.tap(add);
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await ms(t, 600);
        expect(TransportPlanService.instance.tripsOf(dk, TransportType.pickup), [1, 2, 3]);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      });
    }
  });
}
