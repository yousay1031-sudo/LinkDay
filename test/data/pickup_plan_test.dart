import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_load.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/models/weekly_schedule.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/pickup_plan.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:linkday_app/services/weekly_schedule_service.dart';
import 'package:linkday_app/utils/week_util.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// その日のお迎え先（2026-12-01）
///
/// - 最初の値: その児童の前回の予定で選んだお迎え先 → ふだんのお迎え先 → 候補1
/// - 変えたら、選んでいない次の予定にも引き継がれる
/// - 「お迎えなし」はルートにも人数にも入れない
/// - ルートを作ったあとで変えたら、そのルートが古いことが分かる（自動では組み直さない）
final _mon = DateTime(2026, 11, 30); // 月曜
final _tue = DateTime(2026, 12, 1);
final _wed = DateTime(2026, 12, 2);
final _thu = DateTime(2026, 12, 3);

Customer _child(String id,
        {int? usual, bool usualNone = false, int locs = 3}) =>
    Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      regularDays: const [1, 2, 3, 4],
      transportLocations: [
        for (var i = 0; i < locs; i++) '$id の場所${i + 1}',
      ],
      transportLocationLabels: const ['自宅', '五中', '母職場'].take(locs).toList(),
      usualPickupIndex: usual,
      usualNoPickup: usualNone,
    );

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 30));

WeeklyScheduleService get _w => WeeklyScheduleService.instance;

ScheduleEntry _entry(DateTime d, String cid) =>
    _w.getAllEntriesForDate(d).firstWhere((e) => e.customerId == cid);

Future<Map<String, dynamic>> _stored(DateTime d, String cid) async =>
    (await FacilityContext.instance
            .col(FsPaths.scheduleEntries)
            .doc(WeeklyScheduleService.entryDocId(d, cid))
            .get())
        .data()!;

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
  });
  tearDown(FakeBackend.detach);

  Future<List<Customer>> seed(List<Customer> cs) async {
    for (final c in cs) {
      await CustomerService.instance.addCustomer(c);
    }
    await _w.getOrCreateSchedule(_mon, cs);
    await _settle();
    return cs;
  }

  group('最初の値', () {
    test('前回が無ければふだんのお迎え先、それも無ければ候補1', () async {
      final cs = await seed([
        _child('c1'),
        _child('c2', usual: 2),
        _child('c3', usualNone: true),
      ]);
      expect(_w.pickupFor(cs[0], _entry(_tue, 'c1'), _tue), PickupChoice.first);
      expect(_w.pickupFor(cs[1], _entry(_tue, 'c2'), _tue),
          const PickupChoice.location(2));
      expect(_w.pickupFor(cs[2], _entry(_tue, 'c3'), _tue),
          const PickupChoice.none());
    });

    test('前回の予定で選んだお迎え先が最初から選ばれている（ふだんより前回が先）', () async {
      final cs = await seed([_child('c1', usual: 0)]);
      await _w.setPickup(_mon, 'c1', const PickupChoice.location(1));
      await _settle();
      // 火曜は選んでいない → 月曜（前回）の「五中」
      expect(_w.pickupFor(cs[0], _entry(_tue, 'c1'), _tue),
          const PickupChoice.location(1));
      // 月曜より前の日には効かない（その前はふだんのお迎え先）
      final sun = DateTime(2026, 11, 29);
      expect(_w.pickupFor(cs[0], null, sun), const PickupChoice.location(0));
    });

    test('前の週で選んだお迎え先も引き継ぐ（前の週を読み込んでから）', () async {
      final c = _child('c1');
      await CustomerService.instance.addCustomer(c);
      final prevMon = DateTime(2026, 11, 23);
      await _w.getOrCreateSchedule(prevMon, [c]);
      await _w.getOrCreateSchedule(_mon, [c]);
      await _settle();
      await _w.setPickup(DateTime(2026, 11, 26), 'c1', const PickupChoice.location(2));
      await _settle();
      await _w.ensurePickupHistory(_tue);
      expect(_w.pickupFor(c, _entry(_tue, 'c1'), _tue),
          const PickupChoice.location(2));
    });

    test('登録の無い番号（送迎場所を消した）は使わず、ふだん → 候補1', () {
      final c = _child('c1', locs: 1, usual: 0);
      expect(WeeklyScheduleService.resolvePickup(c, const PickupChoice.location(2)),
          const PickupChoice.location(0));
      expect(WeeklyScheduleService.resolvePickup(c, const PickupChoice.none()),
          const PickupChoice.none());
    });
  });

  group('変えたら次の予定にも引き継がれる', () {
    test('火曜を「母職場」にすると、選んでいない水・木も「母職場」。予定に番号が残る', () async {
      final cs = await seed([_child('c1')]);
      await _w.setPickup(_tue, 'c1', const PickupChoice.location(2));
      await _settle();
      for (final d in [_tue, _wed, _thu]) {
        expect(_w.pickupFor(cs[0], _entry(d, 'c1'), d),
            const PickupChoice.location(2),
            reason: '$d');
      }
      // 保存先: 火曜の予定だけに書く（既存の項目 transportLocationIndex を使う）
      final tue = await _stored(_tue, 'c1');
      expect(tue['transportLocationIndex'], 2);
      expect(tue['noPickup'], false);
      expect(tue['updatedByStaffName'], '職員 冬子');
      final wed = await _stored(_wed, 'c1');
      expect(wed['transportLocationIndex'], isNull);
      // 水曜を「お迎えなし」にすると、木曜も「お迎えなし」。火曜はそのまま
      await _w.setPickup(_wed, 'c1', const PickupChoice.none());
      await _settle();
      expect(_w.pickupFor(cs[0], _entry(_thu, 'c1'), _thu),
          const PickupChoice.none());
      expect(_w.pickupFor(cs[0], _entry(_tue, 'c1'), _tue),
          const PickupChoice.location(2));
      final wed2 = await _stored(_wed, 'c1');
      expect(wed2['noPickup'], true);
      expect(wed2['transportLocationIndex'], isNull);
    });

    test('翌週へのコピーでも選んだお迎え先は残る', () async {
      await seed([_child('c1')]);
      await _w.setPickup(_tue, 'c1', const PickupChoice.none());
      await _settle();
      final next = await _w.copyScheduleToNextWeek(WeekUtil.weekKeyFromDate(_mon));
      await _settle();
      expect(next.slotForDay(2)!.findEntry('c1')!.noPickup, isTrue);
    });
  });

  group('送迎計画', () {
    test('自動グループ分け: お迎えなしは入れない。停留所はその日のお迎え先の住所と呼び名', () async {
      final cs = [_child('c1'), _child('c2'), _child('c3')];
      cs[1].setTransportCoord(1, 42.9, 143.2, Customer.locResolved);
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-02',
        customers: cs,
        type: TransportType.pickup,
        pickupChoices: {
          'c1': PickupChoice.first,
          'c2': const PickupChoice.location(1),
          'c3': const PickupChoice.none(),
        },
      );
      final stops = {for (final r in routes) for (final s in r.stops) s.customerId: s};
      expect(stops.keys.toSet(), {'c1', 'c2'}, reason: 'お迎えなしはルートに入れない');
      expect(stops['c1']!.address, 'c1 の場所1');
      expect(stops['c1']!.locationLabel, '自宅');
      expect(stops['c2']!.address, 'c2 の場所2');
      expect(stops['c2']!.locationIndex, 1);
      expect(stops['c2']!.locationLabel, '五中');
      expect(stops['c2']!.lat, 42.9, reason: '選んだ場所の座標を使う');
      expect(PickupPlan.stopPlaceText(stops['c2']!), '五中　c2 の場所2');
      // 保存の形（停留所に番号と呼び名の写し）
      expect(stops['c2']!.toFirestoreData()['locationIndex'], 1);
      expect(TransportStop.fromFirestore(stops['c2']!.toFirestoreData())
          .locationLabel, '五中');
    });

    test('お送りは今までどおり（全員・送迎場所1）', () async {
      final cs = [_child('c1'), _child('c3')];
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-02',
        customers: cs,
        type: TransportType.dropoff,
        pickupChoices: {'c3': const PickupChoice.none()},
      );
      final stops = [for (final r in routes) ...r.stops];
      expect(stops.map((s) => s.address).toSet(), {'c1 の場所1', 'c3 の場所1'});
    });

    test('「お迎えなし」は乗る人数に入れない（お休みとは別に数える）', () {
      final r = TransportVehicleRoute(
        vehicleName: '車両A',
        vehicleIndex: 0,
        transportType: TransportType.pickup,
        dateKey: '2026-12-02',
        capacity: 2,
        stops: [
          for (final id in ['a', 'b', 'c', 'd'])
            TransportStop(customerId: id, customerName: id, address: id),
        ],
      );
      final load = RouteLoad.of(r, absentIds: {'a'}, noPickupIds: {'a', 'b'});
      expect(load.riding, 2);
      expect(load.absent, 1);
      expect(load.noPickup, 1);
      expect(load.over, 0);
      expect(TransportShortage.notes([r], noPickupIds: {'a', 'b'}), isEmpty);
      expect(TransportShortage.notes([r]), ['お迎え：車が足りません。乗れない人数 2名']);
    });

    test('ルートを作ったあとでお迎え先を変えたら、その車のルートが古いと分かる（自動では組み直さない）',
        () async {
      final cs = await seed([_child('c1'), _child('c2')]);
      PickupChoice pickupOf(Customer c) =>
          _w.pickupFor(c, _entry(_wed, c.id), _wed);
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-02',
        customers: cs,
        type: TransportType.pickup,
        pickupChoices: {for (final c in cs) c.id: pickupOf(c)},
      );
      Customer? byId(String id) => cs.firstWhere((c) => c.id == id);
      Map<String, PickupStopState> stale() => {
            for (final r in routes)
              ...PickupPlan.staleStops(r, customerOf: byId, pickupOf: pickupOf)
          };
      expect(stale(), isEmpty, reason: '作った直後は合っている');

      // 火曜に c1 を「五中」へ → 水曜（選んでいない）も五中に変わるので、水曜のルートが古い
      await _w.setPickup(_tue, 'c1', const PickupChoice.location(1));
      await _settle();
      expect(stale(), {'c1': PickupStopState.changed});
      // c2 を水曜だけ「お迎えなし」
      await _w.setPickup(_wed, 'c2', const PickupChoice.none());
      await _settle();
      expect(stale(), {
        'c1': PickupStopState.changed,
        'c2': PickupStopState.noPickup,
      });
      // ルートの中身はそのまま（自動で組み直さない）
      final addrs = {for (final r in routes) for (final s in r.stops) s.address};
      expect(addrs, {'c1 の場所1', 'c2 の場所1'});
      // 元に戻すと古い印も消える
      await _w.setPickup(_wed, 'c1', PickupChoice.first);
      await _w.setPickup(_wed, 'c2', PickupChoice.first);
      await _settle();
      expect(stale(), isEmpty);
    });
  });
}
