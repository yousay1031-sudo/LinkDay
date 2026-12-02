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

/// 自動グループ分けの車への振り分け（2026-12-02）
///
/// - 同じお迎え先の児童は同じ車（組の人数が定員を超えるときだけ分ける）
/// - 方角の順に、連続したかたまりで車に区切る（人数は定員の比、定員は超えない）
/// - 位置の無い児童も、住所の文字が同じなら同じ車
/// - 同じ入力なら同じ結果
const _fLat = 42.92, _fLng = 143.19; // 事業所（架空の位置）

/// 事業所から [deg] 度（北 0、東回り）・[km] km の位置にいる架空の児童
Customer _at(String id, double deg, {double km = 3, String? addr}) {
  final r = deg * math.pi / 180;
  final lat = _fLat + km / 111 * math.cos(r);
  final lng = _fLng + km / (111 * math.cos(_fLat * math.pi / 180)) * math.sin(r);
  final c = Customer(
    id: id,
    name: '架空 $id',
    nameKana: 'カクウ $id',
    transportLocations: [addr ?? '架空の住所 $id'],
  );
  c.setTransportCoord(0, lat, lng, Customer.locResolved);
  return c;
}

/// 位置の無い架空の児童
Customer _noGeo(String id, String addr) => Customer(
    id: id, name: '架空 $id', nameKana: 'カクウ $id', transportLocations: [addr]);

Future<List<TransportVehicleRoute>> _group(List<Customer> cs,
        {TransportType type = TransportType.pickup}) =>
    TransportPlanService.instance.autoGroupCustomers(
      dateKey: '2026-12-02',
      customers: cs,
      type: type,
      pickupChoices: type == TransportType.pickup
          ? {for (final c in cs) c.id: PickupChoice.first}
          : null,
    );

/// 児童 ID → 車の番号
Map<String, int> _carOf(List<TransportVehicleRoute> routes) => {
      for (final r in routes)
        for (final s in r.stops) s.customerId: r.vehicleIndex,
    };

List<List<String>> _ids(List<TransportVehicleRoute> routes) =>
    [for (final r in routes) [for (final s in r.stops) s.customerId]];

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
    await SettingsService.instance.saveFacilityGeocode(_fLat, _fLng);
  });
  tearDown(FakeBackend.detach);

  Future<void> cars(List<int> caps) => SettingsService.instance.updateVehicles(
      caps.length, [for (var i = 0; i < caps.length; i++) '車両${i + 1}'], caps);

  test('同じお迎え先の児童 3 人は、車 3 台でも同じ車に入る', () async {
    await cars([5, 5, 5]);
    final cs = [
      _at('a1', 10, addr: '架空町1-1'),
      _at('a2', 10, addr: '架空町1-1'),
      _at('a3', 10, addr: '架空町1-1'),
      _at('b1', 120),
      _at('c1', 240),
    ];
    final car = _carOf(await _group(cs));
    expect(car.length, 5);
    expect({car['a1'], car['a2'], car['a3']}.length, 1, reason: '同じ車');
  });

  test('住所の書き方（空白・全角）が違っても、位置が同じなら同じ組', () async {
    await cars([5, 5, 5]);
    final cs = [
      _at('a1', 10, addr: '架空町１－１'),
      _at('a2', 10, addr: '架空町 1-1'),
      _at('b1', 120),
      _at('c1', 240),
    ];
    final car = _carOf(await _group(cs));
    expect(car['a1'], car['a2']);
  });

  test('方角の近い児童が同じ車にまとまり、車ごとの方角の範囲が重ならない', () async {
    await cars([5, 5, 5]);
    // 30 度おきに 12 人（方角の順に並べると、車が 3 つの連続したかたまりになる）
    final cs = [for (var k = 0; k < 12; k++) _at('k${k.toString().padLeft(2, '0')}', k * 30.0 + 5)];
    final routes = await _group(cs);
    final car = _carOf(routes);
    final seq = [for (var k = 0; k < 12; k++) car['k${k.toString().padLeft(2, '0')}']!];
    var changes = 0;
    for (var k = 0; k < 12; k++) {
      if (seq[k] != seq[(k + 1) % 12]) changes++;
    }
    expect(changes, 3, reason: '方角の順にたどると、車が 3 回だけ変わる（交互にならない）: $seq');
    expect([for (final r in routes) r.stops.length], [4, 4, 4], reason: '定員の比');

    // 離れた 3 つのかたまり → それぞれが 1 台
    await cars([5, 5, 5]);
    final cl = [
      for (final d in <double>[0, 8, 16]) _at('n$d', d),
      for (final d in <double>[120, 128, 136]) _at('e$d', d),
      for (final d in <double>[240, 248, 256]) _at('w$d', d),
    ];
    final got = _carOf(await _group(cl));
    for (final p in ['n', 'e', 'w']) {
      expect(cl.where((c) => c.id.startsWith(p)).map((c) => got[c.id]).toSet().length, 1,
          reason: p);
    }
  });

  test('定員の比に合わせる（定員 6・3 の車に 9 人 → 6 人と 3 人）', () async {
    await cars([6, 3]);
    final cs = [for (var k = 0; k < 9; k++) _at('p$k', k * 20.0)];
    final routes = await _group(cs);
    expect([for (final r in routes) r.stops.length], [6, 3]);
  });

  test('定員を超える組は分かれ、どの車も定員を超えない', () async {
    await cars([5, 5, 5]);
    final cs = [
      for (var k = 0; k < 7; k++) _at('s$k', 30, addr: '架空の学童'),
      _at('t1', 200),
    ];
    final routes = await _group(cs);
    for (final r in routes) {
      expect(r.stops.length, lessThanOrEqualTo(r.capacity), reason: r.vehicleName);
    }
    final car = _carOf(routes);
    expect({for (var k = 0; k < 7; k++) car['s$k']}.length, 2, reason: '7 人の組は 2 台に分かれる');
    expect(TransportShortage.notes(routes), isEmpty);
  });

  test('車が足りないときは超えて入れ、「車が足りません」の注意が出る', () async {
    await cars([4, 4]);
    final cs = [for (var k = 0; k < 13; k++) _at('q${k.toString().padLeft(2, '0')}', k * 25.0)];
    final routes = await _group(cs);
    expect(_carOf(routes).length, 13, reason: '全員が入る');
    expect(TransportShortage.notes(routes), ['お迎え：車が足りません。乗れない人数 5名']);
  });

  test('位置の無い児童だけでも、同じ住所の児童は同じ車に入る', () async {
    await cars([5, 5, 5]);
    final cs = [
      _noGeo('m1', '架空町2-2'),
      _noGeo('m2', '架空町 2-2'),
      _noGeo('m3', '架空町２－２'),
      _noGeo('m4', '架空町3-3'),
      _noGeo('m5', '架空町3-3'),
      _noGeo('m6', '架空町4-4'),
    ];
    final routes = await _group(cs);
    final car = _carOf(routes);
    expect({car['m1'], car['m2'], car['m3']}.length, 1);
    expect(car['m4'], car['m5']);
    for (final r in routes) {
      expect(r.stops.length, lessThanOrEqualTo(r.capacity));
    }
  });

  test('位置の無い組は、空きのある車に入れる', () async {
    await cars([3, 3]);
    final cs = [
      _at('g1', 10),
      _at('g2', 20),
      _at('g3', 200),
      _noGeo('h1', '架空町5-5'),
      _noGeo('h2', '架空町5-5'),
    ];
    final routes = await _group(cs);
    final car = _carOf(routes);
    expect(car['h1'], car['h2']);
    for (final r in routes) {
      expect(r.stops.length, lessThanOrEqualTo(3), reason: r.vehicleName);
    }
  });

  test('同じ入力なら結果は変わらない（並べ替えて渡しても同じ）', () async {
    await cars([4, 3, 5]);
    List<Customer> make() => [
          for (var k = 0; k < 10; k++) _at('r$k', (k * 37) % 360 + 0.5),
          _at('r10', 37.5, addr: '架空の住所 r1'),
          _noGeo('u1', '架空町6-6'),
          _noGeo('u2', '架空町6-6'),
        ];
    final first = _ids(await _group(make()));
    for (var i = 0; i < 3; i++) {
      expect(_ids(await _group(make())), first);
    }
    expect(_ids(await _group(make().reversed.toList())), first);
  });

  test('お送りにも同じ振り分けを使う。お迎えなしは今までどおり入れない', () async {
    await cars([5, 5, 5]);
    final cs = [
      _at('d1', 10, addr: '架空町7-7'),
      _at('d2', 10, addr: '架空町7-7'),
      _at('d3', 10, addr: '架空町7-7'),
      _at('d4', 150),
    ];
    final car = _carOf(await _group(cs, type: TransportType.dropoff));
    expect({car['d1'], car['d2'], car['d3']}.length, 1);

    final pick = _carOf(await TransportPlanService.instance.autoGroupCustomers(
      dateKey: '2026-12-02',
      customers: cs,
      type: TransportType.pickup,
      pickupChoices: {
        for (final c in cs) c.id: PickupChoice.first,
        'd4': const PickupChoice.none(),
      },
    ));
    expect(pick.keys.toSet(), {'d1', 'd2', 'd3'});
  });
}
