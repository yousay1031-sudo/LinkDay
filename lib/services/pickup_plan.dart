import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/transport_plan.dart';
import '../utils/clock_time.dart';

/// お迎えのルートの停留所が、いまのお迎え先と合っているか（2026-12-01）
enum PickupStopState {
  /// ルートを作ったときと同じお迎え先
  ok,

  /// ルートを作ったあとでお迎え先が変わった（住所が違う）
  changed,

  /// ルートを作ったあとで「お迎えなし」になった（乗る人数に入れない）
  noPickup,
}

/// 送迎計画（お迎え）とその日のお迎え先を突き合わせる。表示と印刷のための計算で、
/// ルートは自動では組み直さない（職員が自動グループ分け・最適化をやり直す）。
class PickupPlan {
  PickupPlan._();

  /// 停留所の住所と、いまのお迎え先の住所を比べる。
  /// 停留所はルートを作ったときのお迎え先の住所を写して持っている。
  static PickupStopState stateOf(
      TransportStop stop, Customer? customer, PickupChoice choice) {
    if (choice.isNone) return PickupStopState.noPickup;
    if (customer == null) return PickupStopState.ok;
    final i = choice.index!;
    final now = i >= 0 && i < customer.transportLocations.length
        ? customer.transportLocations[i]
        : '';
    return stop.address.trim() == now.trim()
        ? PickupStopState.ok
        : PickupStopState.changed;
  }

  /// お迎えのルートの、お迎え先が変わった・お迎えなしになった停留所（児童 ID → 状態）。
  /// お送りのルートは見ない（空）。
  static Map<String, PickupStopState> staleStops(
    TransportVehicleRoute route, {
    required Customer? Function(String customerId) customerOf,
    required PickupChoice Function(Customer c) pickupOf,
  }) {
    if (route.transportType != TransportType.pickup) return const {};
    final out = <String, PickupStopState>{};
    for (final s in route.stops) {
      final c = customerOf(s.customerId);
      if (c == null) continue;
      final st = stateOf(s, c, pickupOf(c));
      if (st != PickupStopState.ok) out[s.customerId] = st;
    }
    return out;
  }

  /// お迎えのルートの、時刻と停留所の順番の食い違い（2026-12-02）。食い違いが無ければ null。
  /// 自動では並べ替えない（表示だけ）。
  ///
  /// - 道のりの所要時間を使わないとき（[useTravel] が false。地図のキーが無い端末）:
  ///   順番があとの児童の時刻が、前の児童の時刻より [maxWaitMinutes] を超えて早い → 順番の食い違い。
  ///   最初の児童の時刻から最後の児童の時刻までが [maxWaitMinutes] を超える → 待ち時間の超過。
  /// - 使うとき（地図のキーがある端末で、停留所の所要時間がそろっている）:
  ///   最初の児童の時刻に出て、所要時間を足して着く時刻を見積もる（児童の時刻より前には
  ///   迎えない）。着く時刻が児童の時刻より [maxWaitMinutes] を超えて遅い → 順番の食い違い。
  ///   最初の児童から最後の児童を迎えるまでが [maxWaitMinutes] を超える → 待ち時間の超過。
  /// 時刻の無い停留所は数えない。
  static RouteTiming? timing(
    TransportVehicleRoute route, {
    required String? Function(TransportStop s) timeOf,
    required int maxWaitMinutes,
    bool useTravel = false,
  }) {
    if (route.transportType != TransportType.pickup) return null;
    final stops = [
      for (final s in route.stops)
        if (ClockTime.toMinutes(timeOf(s)) != null) s
    ];
    if (stops.length < 2) return null;
    int t(TransportStop s) => ClockTime.toMinutes(timeOf(s))!;
    final travel = useTravel &&
        route.stops.skip(1).every((s) => s.durationFromPrevSeconds != null);
    var order = false;
    int span;
    if (travel) {
      // 時刻の無い停留所も道のりには入る（所要時間は足す）
      var at = t(stops.first);
      final start = at;
      var started = false;
      var last = at;
      for (final s in route.stops) {
        final tm = ClockTime.toMinutes(timeOf(s));
        if (started) at += ((s.durationFromPrevSeconds ?? 0) / 60).round();
        if (tm != null) {
          if (!started) {
            started = true;
            at = tm;
          } else {
            if (at > tm + maxWaitMinutes) order = true;
            if (at < tm) at = tm;
          }
          last = at;
        }
      }
      span = last - start;
    } else {
      var latest = t(stops.first);
      for (final s in stops.skip(1)) {
        if (t(s) < latest - maxWaitMinutes) order = true;
        if (t(s) > latest) latest = t(s);
      }
      span = t(stops.last) - t(stops.first);
    }
    final wait = span > maxWaitMinutes;
    if (!order && !wait) return null;
    return RouteTiming(
        orderMismatch: order, waitTooLong: wait, spanMinutes: span, travel: travel);
  }

  /// 停留所の表示（「自宅　住所」。呼び名が無ければ住所だけ）
  static String stopPlaceText(TransportStop s) {
    final label = s.locationLabel?.trim() ?? '';
    if (s.address.isEmpty) return '住所未登録';
    return label.isEmpty ? s.address : '$label　${s.address}';
  }
}

/// お迎えのルートの、時刻と順番の食い違い（[PickupPlan.timing]）
class RouteTiming {
  /// 停留所の順番が時刻の順と大きく違う
  final bool orderMismatch;

  /// 最初の児童から最後の児童までが、待たせてよい時間を超える
  final bool waitTooLong;

  /// 最初の児童から最後の児童までの分
  final int spanMinutes;

  /// 道のりの所要時間を使って見積もった
  final bool travel;

  const RouteTiming({
    required this.orderMismatch,
    required this.waitTooLong,
    required this.spanMinutes,
    required this.travel,
  });

  /// 車の見出しの印
  String get badge => orderMismatch ? '時刻と順番が違う' : '待ち時間 $spanMinutes分';

  /// 説明の 1 行
  String note(int maxWaitMinutes) => [
        if (orderMismatch)
          '停留所の順番が、お迎えの時刻の順と大きく違います'
              '${travel ? '（道のりの所要時間で見積もり）' : ''}。',
        if (waitTooLong)
          '最初の児童から最後の児童まで$spanMinutes分あり、'
              '待たせてよい時間（$maxWaitMinutes分）を超えます。',
        '並べ替えか、便・車の移動で直してください（自動では並べ替えません）。',
      ].join();
}
