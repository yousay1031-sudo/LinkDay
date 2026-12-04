import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/services/transport_plan_service.dart';

/// 同じ車が、戻る前に次の便に出ない（2026-12-04）
///
/// 車が出る時刻 = 便の候補の時刻と、その車に乗る児童のいちばん早い時刻の、遅いほう。
/// 次の便に出られるのは、出る時刻 +「戻ってから出られるまで」から後。
const _fLat = 42.9236, _fLng = 143.1946;

/// 検証環境のダミーデータの 12/4（金）のお迎え（ID・住所・座標・時刻。名前も住所も架空）。
/// 小学生 14:40 ごろ、中学生・高校生 16:00 ごろ、時刻未設定 2 名
const _dec4 = <(String, String, double?, double?, String?)>[
        ('dummy-c002', '帯広市稲田町西2線（検証用） 2番', 42.919999999999995, 143.208, '16:10'),
        ('dummy-c003', '帯広市大空町3丁目（検証用） 3番', null, null, '16:15'),
        ('dummy-c004', '帯広市（検証用・祖父母宅）104番', 42.938, 143.21200000000002, '14:40'),
        ('dummy-c005', '音更町木野大通西（検証用） 5番', 42.940000000000005, 143.215, '14:45'),
        ('dummy-c006', '帯広市柏林台西町（検証用） 6番', 42.944, 143.22, '16:10'),
        ('dummy-c008', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c010', '帯広市稲田町西2線（検証用） 10番', 42.924, 143.20499999999998, '16:10'),
        ('dummy-c011', '帯広市大空町3丁目（検証用） 11番', 42.928000000000004, 143.21, '16:15'),
        ('dummy-c012', '帯広市西19条南4丁目（検証用） 12番', 42.91, 143.208, '14:40'),
        ('dummy-c014', '帯広市柏林台西町（検証用） 14番', null, null, '16:10'),
        ('dummy-c016', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c018', '帯広市稲田町西2線（検証用） 18番', null, null, '16:10'),
        ('dummy-c020', '帯広市西19条南4丁目（検証用） 20番', 42.928000000000004, 143.22, '14:40'),
        ('dummy-c022', '帯広市柏林台西町（検証用） 22番', 42.93, 143.208, '16:10'),
        ('dummy-c023', '帯広市自由が丘（検証用） 23番', null, null, '16:15'),
        ('dummy-c024', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c026', '帯広市稲田町西2線（検証用） 26番', 42.952, 143.215, null),
        ('dummy-c028', '帯広市（検証用・祖父母宅）128番', null, null, '14:40'),
        ('dummy-c029', '音更町木野大通西（検証用） 29番', null, null, '14:45'),
        ('dummy-c030', '帯広市柏林台西町（検証用） 30番', 42.932, 143.2, '16:10'),
        ('dummy-c032', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c034', '帯広市稲田町西2線（検証用） 34番', null, null, '16:10'),
        ('dummy-c035', '帯広市大空町3丁目（検証用） 35番', 42.952, 143.19, '16:15'),
        ('dummy-c036', '帯広市西19条南4丁目（検証用） 36番', 42.92, 143.195, '14:40'),
        ('dummy-c038', '帯広市柏林台西町（検証用） 38番', null, null, '16:10'),
        ('dummy-c040', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c041', '帯広市東3条南5丁目（検証用） 41番', 42.940000000000005, 143.22, '14:45'),
        ('dummy-c042', '帯広市稲田町西2線（検証用） 42番', 42.91, 143.208, '16:10'),
        ('dummy-c044', '帯広市西19条南4丁目（検証用） 44番', null, null, '14:40'),
        ('dummy-c046', '帯広市柏林台西町（検証用） 46番', 42.924, 143.21, '16:10'),
        ('dummy-c048', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c050', '帯広市稲田町西2線（検証用） 50番', 42.940000000000005, 143.195, '16:10'),
        ('dummy-c052', '帯広市（検証用・祖父母宅）152番', null, null, null),
        ('dummy-c053', '音更町木野大通西（検証用） 53番', null, null, '14:45'),
        ('dummy-c054', '帯広市柏林台西町（検証用） 54番', null, null, '16:10'),
        ('dummy-c056', '帯広市（検証用・第五中学校）', 42.935, 143.215, '16:00'),
        ('dummy-c058', '帯広市稲田町西2線（検証用） 58番', null, null, '16:10'),
        ('dummy-c059', '帯広市大空町3丁目（検証用） 59番', null, null, '16:15'),
        ('dummy-c060', '帯広市西19条南4丁目（検証用） 60番', 42.944, 143.21, '14:40'),
];

typedef _Kid = (String, String, double?, double?, int?);

int _m(String hm) => int.parse(hm.split(':')[0]) * 60 + int.parse(hm.split(':')[1]);
String _hm(int m) => '${m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}';

List<_Kid> _dec4Kids() => [
      for (final k in _dec4) (k.$1, k.$2, k.$3, k.$4, k.$5 == null ? null : _m(k.$5!)),
    ];

TripPlan _plan(List<_Kid> kids, List<int> caps,
        {int window = 20,
        int turnaround = 40,
        int maxTrips = 2,
        int maxWait = 15,
        bool dropLongWait = false}) =>
    TransportPlanService.planPickupTrips(
      ids: [for (final k in kids) k.$1],
      addresses: [for (final k in kids) k.$2],
      latLngs: [
        for (final k in kids) k.$3 == null || k.$4 == null ? null : (lat: k.$3!, lng: k.$4!)
      ],
      times: [for (final k in kids) k.$5],
      facilityLat: _fLat,
      facilityLng: _fLng,
      capacities: caps,
      windowMinutes: window,
      turnaroundMinutes: turnaround,
      maxTrips: maxTrips,
      maxWaitMinutes: maxWait,
      dropLongWait: dropLongWait,
    );

/// その便で車が実際に出る時刻（児童の時刻より前には迎えない）
int _outOf(PlannedTrip r, List<int?> times) {
  final kids = [for (final m in r.members) if (times[m] != null) times[m]!];
  return kids.isEmpty ? r.departure! : math.max(r.departure!, kids.reduce(math.min));
}

/// 同じ車の便が、前の便で出た時刻 + 戻るまでの時間より前に出ていないか（重なりの一覧）
List<String> _overlaps(TripPlan p, List<int?> times, int turnaround) {
  final out = <String>[];
  final byCar = <int, List<PlannedTrip>>{};
  for (final r in p.routes) {
    if (r.departure == null || r.members.isEmpty) continue;
    (byCar[r.vehicle] ??= []).add(r);
  }
  for (final e in byCar.entries) {
    final rs = e.value..sort((a, b) => a.departure!.compareTo(b.departure!));
    for (var k = 1; k < rs.length; k++) {
      final out0 = _outOf(rs[k - 1], times);
      if (rs[k].departure! < out0 + turnaround) {
        out.add('車${e.key}: ${rs[k - 1].trip}便 ${_hm(out0)} に出て、'
            '${rs[k].trip}便 ${_hm(rs[k].departure!)} に出ている');
      }
    }
  }
  return out;
}

void main() {
  test('12/4 のダミーデータ: 2 便で出た車は、出た時刻から 40 分たつまで次の便に出ない', () {
    final kids = _dec4Kids();
    final times = [for (final k in kids) k.$5];
    final p = _plan(kids, [8, 8, 6]);
    expect(_overlaps(p, times, 40), isEmpty);
    expect(p.notRiding, isEmpty);
    // 2 便に入りきらなかった児童の車は、2 便で出た時刻 + 40 分に出る
    final late = p.routes.singleWhere((r) => r.trip == 3);
    final prev = p.routes.singleWhere((r) => r.trip == 2 && r.vehicle == late.vehicle);
    expect(late.departure, _outOf(prev, times) + 40);
    expect(late.departure, greaterThan(_m('16:15')));
  });

  test('いろいろな時刻と人数で、同じ車の便が重ならない（300 通り）', () {
    var seed = 12345;
    int rnd(int n) {
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      return seed % n;
    }

    for (var round = 0; round < 300; round++) {
      final caps = [for (var v = 0; v < 1 + rnd(3); v++) 3 + rnd(6)];
      final n = 5 + rnd(35);
      final kids = <_Kid>[
        for (var i = 0; i < n; i++)
          () {
            final deg = rnd(360) * math.pi / 180, km = 1 + rnd(8).toDouble();
            return (
              'k$i',
              '架空の住所 $i',
              _fLat + km / 111 * math.cos(deg),
              _fLng + km / 81 * math.sin(deg),
              rnd(10) == 0 ? null : _m('14:00') + rnd(25) * 5,
            );
          }(),
      ];
      final turnaround = [20, 40, 60][rnd(3)];
      final p = _plan(kids, caps,
          window: [10, 20, 30][rnd(3)], turnaround: turnaround, maxTrips: 1 + rnd(3));
      expect(_overlaps(p, [for (final k in kids) k.$5], turnaround), isEmpty,
          reason: 'round $round');
      for (final r in p.routes) {
        expect(r.members.length, lessThanOrEqualTo(caps[r.vehicle]), reason: 'round $round');
      }
    }
  });

  test('回した先の待ち時間が長い児童は、選べば「乗れていない児童」に入る（最初は入れない）', () {
    final kids = _dec4Kids();
    final keep = _plan(kids, [8, 8, 6]);
    expect(keep.notRiding, isEmpty);
    expect(keep.longWait, isEmpty);
    final late = keep.routes.singleWhere((r) => r.trip == 3);
    final waits = [for (final m in late.members) late.departure! - kids[m].$5!];
    expect(waits.reduce(math.max), greaterThan(15));

    final drop = _plan(kids, [8, 8, 6], dropLongWait: true);
    final dropped = {for (final i in drop.notRiding) kids[i].$1};
    expect(dropped, isNotEmpty);
    expect({for (final i in drop.longWait) kids[i].$1}, dropped);
    // 残った児童の待ち時間は「待たせてよい時間」以内
    for (final r in drop.routes) {
      for (final m in r.members) {
        if (kids[m].$5 == null || r.departure == null) continue;
        expect(r.departure! - kids[m].$5!, lessThanOrEqualTo(15));
      }
    }
    expect(_overlaps(drop, [for (final k in kids) k.$5], 40), isEmpty);
  });
}
