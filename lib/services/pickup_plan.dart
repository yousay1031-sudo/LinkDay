import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/transport_plan.dart';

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

  /// 停留所の表示（「自宅　住所」。呼び名が無ければ住所だけ）
  static String stopPlaceText(TransportStop s) {
    final label = s.locationLabel?.trim() ?? '';
    if (s.address.isEmpty) return '住所未登録';
    return label.isEmpty ? s.address : '$label　${s.address}';
  }
}
