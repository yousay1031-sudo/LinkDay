import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/pickup_choice.dart';
import 'package:linkday_app/models/transport_load.dart';
import 'package:linkday_app/models/transport_plan.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/transport_plan_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 自動グループ分けの「時刻で便に分ける段」（2026-12-02）
///
/// 1fe72c5 の振り分け（同じお迎え先は同じ車・方角の順に連続したかたまり）は、
/// 便の候補の中でそのまま使う。その前に、時刻で便の候補に分ける。
const _fLat = 42.92, _fLng = 143.19;

Customer _at(String id, double deg, {double km = 3, String? addr}) {
  final r = deg * math.pi / 180;
  final c = Customer(
    id: id,
    name: '架空 $id',
    nameKana: 'カクウ $id',
    transportLocations: [addr ?? '架空の住所 $id'],
  );
  c.setTransportCoord(0, _fLat + km / 111 * math.cos(r),
      _fLng + km / (111 * math.cos(_fLat * math.pi / 180)) * math.sin(r), Customer.locResolved);
  return c;
}

Customer _noGeo(String id, String addr) => Customer(
    id: id, name: '架空 $id', nameKana: 'カクウ $id', transportLocations: [addr]);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.saveFacilityGeocode(_fLat, _fLng);
  });
  tearDown(FakeBackend.detach);

  Future<void> cars(List<int> caps,
      {int window = 20, int turnaround = 40, int maxTrips = 2}) async {
    await SettingsService.instance.updateVehicles(
        caps.length, [for (var i = 0; i < caps.length; i++) '車両${String.fromCharCode(65 + i)}'], caps);
    await SettingsService.instance.updatePickupTrips(
        tripWindowMinutes: window,
        vehicleTurnaroundMinutes: turnaround,
        maxTripsPerVehicle: maxTrips);
  }

  Future<List<TransportVehicleRoute>> group(List<Customer> cs, Map<String, String?> times,
          {Map<String, PickupChoice> choices = const {}}) =>
      TransportPlanService.instance.autoGroupCustomers(
        dateKey: '2026-12-02',
        customers: cs,
        type: TransportType.pickup,
        pickupChoices: {for (final c in cs) c.id: choices[c.id] ?? PickupChoice.first},
        pickupTimes: times,
      );

  /// 児童 ID → (便, 車)
  Map<String, (int, int)> where(List<TransportVehicleRoute> rs) => {
        for (final r in rs)
          for (final s in r.stops) s.customerId: (r.trip, r.vehicleIndex),
      };

  test('時刻の離れた児童は別の便になる（便の番号は出発の順）', () async {
    await cars([5, 5]);
    final cs = [_at('a', 10), _at('b', 20), _at('c', 200)];
    final w = where(await group(cs, {'a': '14:00', 'b': '15:00', 'c': '14:10'}));
    expect(w['a']!.$1, 1);
    expect(w['c']!.$1, 1, reason: '14:00 から 20 分の幅に入る');
    expect(w['b']!.$1, 2);
  });

  test('時刻の幅の設定を変えると、便の分かれ方が変わる', () async {
    final cs = [_at('a', 10), _at('b', 20)];
    final times = {'a': '14:00', 'b': '14:25'};
    await cars([5, 5], window: 20);
    final w20 = where(await group(cs, times));
    expect({w20['a']!.$1, w20['b']!.$1}, {1, 2});
    await cars([5, 5], window: 30);
    final w30 = where(await group(cs, times));
    expect((w30['a']!.$1, w30['b']!.$1), (1, 1));
  });

  test('車が足りない時間帯は、時刻の遅い児童が次の便に回る（同じお迎え先の組は分けない）', () async {
    await cars([3], turnaround: 40, maxTrips: 2);
    final cs = [
      _at('a', 10),
      _at('b', 40),
      _at('s1', 90, addr: '架空の学校'),
      _at('s2', 90, addr: '架空の学校'),
    ];
    final rs = await group(cs, {'a': '14:00', 'b': '14:05', 's1': '14:10', 's2': '14:15'});
    final w = where(rs);
    expect((w['a'], w['b']), ((1, 0), (1, 0)));
    // 席は 1 つ空くが、同じお迎え先の 2 人は分けずに次の便（14:40 に出られる）へ
    expect((w['s1'], w['s2']), ((2, 0), (2, 0)));
    for (final r in rs) {
      expect(r.stops.length, lessThanOrEqualTo(r.capacity));
    }
  });

  test('戻るまでの時間がたっていない車は使われない', () async {
    await cars([3, 3], turnaround: 40, maxTrips: 2);
    final cs = [
      for (final id in ['a1', 'a2', 'a3']) _at(id, 10),
      for (final id in ['b1', 'b2', 'b3']) _at(id, 120),
      for (final id in ['c1', 'c2']) _at(id, 240),
    ];
    final rs = await group(cs, {
      'a1': '14:00', 'a2': '14:00', 'a3': '14:00', // 車両A で足りる（車両B は残す）
      'b1': '14:30', 'b2': '14:30', 'b3': '14:30', // 車両A は 14:40 まで戻らない → 車両B
      'c1': '14:55', 'c2': '14:55', // 車両A は戻った・車両B は 15:10 まで戻らない → 車両A
    });
    final w = where(rs);
    expect({for (final id in ['a1', 'a2', 'a3']) w[id]}, {(1, 0)});
    expect({for (final id in ['b1', 'b2', 'b3']) w[id]}, {(2, 1)});
    expect({for (final id in ['c1', 'c2']) w[id]}, {(3, 0)});
  });

  test('便の上限を超えた児童は、どの便にも入れず「乗れていない児童」になる（詰め込まない）', () async {
    await cars([2], maxTrips: 1);
    final cs = [_at('a', 10), _at('b', 20), _at('c', 30), _at('d', 40)];
    final rs = await group(cs, {'a': '14:00', 'b': '14:01', 'c': '14:02', 'd': '14:03'});
    final w = where(rs);
    expect(w.keys.toSet(), {'a', 'b'});
    for (final r in rs) {
      expect(r.stops.length, lessThanOrEqualTo(r.capacity));
    }
    expect(TransportShortage.notes(rs), isEmpty, reason: '定員は超えていない');
    final plan = TransportPlanService.planPickupTrips(
      ids: [for (final c in cs) c.id],
      addresses: [for (final c in cs) c.transportLocations.first],
      latLngs: [for (final c in cs) c.transportCoord(0)],
      times: [840, 841, 842, 843],
      facilityLat: _fLat,
      facilityLng: _fLng,
      capacities: const [2],
      windowMinutes: 20,
      turnaroundMinutes: 40,
      maxTrips: 1,
    );
    expect([for (final i in plan.notRiding) cs[i].id], ['c', 'd']);
  });

  test('時刻未設定の児童は便の候補に入れず、空きのある便の車に同じお迎え先でまとめて入れる', () async {
    await cars([4, 4]);
    final cs = [
      _at('a', 10),
      _at('b', 15),
      _noGeo('u1', '架空町9-9'),
      _noGeo('u2', '架空町 9-9'),
      _noGeo('u3', '架空町8-8'),
    ];
    final rs = await group(cs, {'a': '14:00', 'b': '14:05', 'u1': null, 'u2': null, 'u3': null});
    final w = where(rs);
    expect(w['u1'], w['u2'], reason: '同じ住所は同じ車');
    expect(w.keys.toSet(), {'a', 'b', 'u1', 'u2', 'u3'});
    for (final r in rs) {
      expect(r.stops.length, lessThanOrEqualTo(r.capacity));
      // 停留所: 時刻の順。時刻の無い児童は後ろ。時刻の写しは入れたときの値
      final ts = [for (final s in r.stops) s.pickupTime];
      final firstNull = ts.indexOf(null);
      if (firstNull >= 0) expect(ts.skip(firstNull).every((t) => t == null), isTrue);
    }
    expect(rs.expand((r) => r.stops).firstWhere((s) => s.customerId == 'a').pickupTime, '14:00');
  });

  test('時刻未設定の児童も、空きが無ければ「乗れていない児童」（時刻のある児童が先）', () async {
    await cars([2], maxTrips: 1);
    final cs = [_at('a', 10), _at('b', 20), _noGeo('u1', '架空町9-9')];
    final w = where(await group(cs, {'a': '14:00', 'b': '14:05', 'u1': null}));
    expect(w.keys.toSet(), {'a', 'b'});
  });

  test('誰も時刻が無い日は、全部の車の 1 便に場所で振り分ける（定員は超えない）', () async {
    await cars([2, 2]);
    final cs = [_at('a', 10), _at('b', 15), _at('c', 200), _at('d', 210), _at('e', 220)];
    final rs = await group(cs, {for (final c in cs) c.id: null});
    expect(rs.every((r) => r.trip == 1), isTrue);
    expect(where(rs).length, 4);
    for (final r in rs) {
      expect(r.stops.length, lessThanOrEqualTo(2));
    }
  });

  test('同じ入力なら、毎回同じ結果（並べ替えて渡しても同じ）', () async {
    await cars([3, 2], window: 20, turnaround: 40, maxTrips: 2);
    List<Customer> make() => [
          for (var k = 0; k < 9; k++) _at('r$k', (k * 41) % 360 + 0.5),
          _noGeo('u1', '架空町6-6'),
          _noGeo('u2', '架空町6-6'),
        ];
    final times = {
      for (var k = 0; k < 9; k++) 'r$k': '14:${(k * 7 % 50).toString().padLeft(2, '0')}',
      'u1': null,
      'u2': null,
    };
    List<List<String>> ids(List<TransportVehicleRoute> rs) =>
        [for (final r in rs) ['${r.trip}-${r.vehicleIndex}', for (final s in r.stops) s.customerId]];
    final first = ids(await group(make(), times));
    for (var i = 0; i < 3; i++) {
      expect(ids(await group(make(), times)), first);
    }
    expect(ids(await group(make().reversed.toList(), times)), first);
  });

  test('「お迎えなし」は入れない。お送りは時刻と便を使わず、今までどおり 1 便で場所だけ', () async {
    await cars([2, 2]);
    final cs = [_at('a', 10), _at('b', 15), _at('c', 200), _at('d', 210), _at('e', 220)];
    final rs = await group(cs, {for (final c in cs) c.id: '14:00'},
        choices: {'e': const PickupChoice.none()});
    expect(where(rs).containsKey('e'), isFalse);

    final drop = await TransportPlanService.instance.autoGroupCustomers(
      dateKey: '2026-12-02',
      customers: cs,
      type: TransportType.dropoff,
    );
    expect(drop.every((r) => r.trip == 1), isTrue);
    expect(drop.expand((r) => r.stops).length, 5, reason: '足りなければ今までどおり超えて入れる');
    expect(TransportShortage.notes(drop), ['お送り：車が足りません。乗れない人数 1名']);
  });
}
