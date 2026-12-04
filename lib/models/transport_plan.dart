import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'package:uuid/uuid.dart';

import '../data/audit.dart' show readTimestamp;
import '../data/fs_values.dart';

// ── TransportType ────────────────────────────────────────────
/// 送迎区分
enum TransportType {
  pickup, // お迎え（利用者宅→事業所）

  dropoff, // お送り（事業所→利用者宅）
}

// ── TransportStop ────────────────────────────────────────────
/// ルート上の1停留所（利用者1名分）
class TransportStop {
  String customerId;

  String customerName; // スナップショット

  String address; // 送迎先住所

  double? lat;

  double? lng;

  int orderIndex; // ルート内の順番（0始まり）

  String? scheduledTime; // "HH:mm" 形式の予定時刻

  int? distanceFromPrevMeters; // 前停留所からの距離（m）

  int? durationFromPrevSeconds; // 前停留所からの所要時間（秒）

  String? note;

  /// お迎え先の番号（Customer.transportLocations の番号。2026-12-01 追加。古い停留所は null）
  int? locationIndex;

  /// お迎え先の呼び名の写し（ルートを作ったときの呼び名。無ければ null）
  String? locationLabel;

  /// お迎えの時刻の写し（"14:40"。ルートを作ったときの値。2026-12-02 追加。無ければ null）。
  /// 画面と PDF はその日の予定の時刻（いまの値）を出し、無ければこれを使う
  String? pickupTime;

  TransportStop({
    required this.customerId,
    required this.customerName,
    required this.address,
    this.lat,
    this.lng,
    this.orderIndex = 0,
    this.scheduledTime,
    this.distanceFromPrevMeters,
    this.durationFromPrevSeconds,
    this.note,
    this.locationIndex,
    this.locationLabel,
    this.pickupTime,
  });

  /// 所要時間の表示ラベル
  String get durationLabel {
    if (durationFromPrevSeconds == null) return '';
    final minutes = durationFromPrevSeconds! ~/ 60;
    return '約$minutes分';
  }

  /// 距離の表示ラベル
  String get distanceLabel {
    if (distanceFromPrevMeters == null) return '';
    if (distanceFromPrevMeters! < 1000) {
      return '${distanceFromPrevMeters}m';
    }
    return '${(distanceFromPrevMeters! / 1000).toStringAsFixed(1)}km';
  }

  Map<String, dynamic> toFirestoreData() => {
        'customerId': customerId,
        'customerName': customerName,
        'address': address,
        'lat': lat,
        'lng': lng,
        'orderIndex': orderIndex,
        'scheduledTime': scheduledTime,
        'distanceFromPrevMeters': distanceFromPrevMeters,
        'durationFromPrevSeconds': durationFromPrevSeconds,
        'note': note,
        'locationIndex': locationIndex,
        'locationLabel': locationLabel,
        'pickupTime': pickupTime,
      };

  factory TransportStop.fromFirestore(Map d) => TransportStop(
        customerId: readString(d['customerId']) ?? '',
        customerName: readString(d['customerName']) ?? '',
        address: readString(d['address']) ?? '',
        lat: readDouble(d['lat']),
        lng: readDouble(d['lng']),
        orderIndex: readInt(d['orderIndex'], 0),
        scheduledTime: readString(d['scheduledTime']),
        distanceFromPrevMeters:
            d['distanceFromPrevMeters'] is num ? (d['distanceFromPrevMeters'] as num).toInt() : null,
        durationFromPrevSeconds:
            d['durationFromPrevSeconds'] is num ? (d['durationFromPrevSeconds'] as num).toInt() : null,
        note: readString(d['note']),
        locationIndex:
            d['locationIndex'] is num ? (d['locationIndex'] as num).toInt() : null,
        locationLabel: readString(d['locationLabel']),
        pickupTime: readString(d['pickupTime']),
      );
}

// ── TransportVehicleRoute ─────────────────────────────────────
/// 1台の車のルート
class TransportVehicleRoute {
  final String id;

  String vehicleName; // "車両A"

  int vehicleIndex; // 0始まり

  /// 便の番号（1 便、2 便…。2026-12-02 追加）。項目の無い今までのルートは 1 便として読む。
  /// 1 便の保存先は今までと同じ名前（{date}_{type}_{車両番号}）、2 便からは末尾に _t{便}
  int trip;

  TransportType transportType;

  String dateKey; // "2026-06-16"

  List<TransportStop> stops; // 順番に並んだ停留所リスト

  int capacity; // 乗車定員

  String? googleMapsUrl; // ドライバー用のGoogleマップURL

  int? totalDistanceMeters; // 総走行距離

  int? totalDurationSeconds; // 総所要時間

  DateTime? optimizedAt; // 最適化実行日時

  String? note;

  /// お迎えで、この車が出られる時刻（"16:50"。2026-12-04 追加）。自動グループ分けが入れる。
  /// 前の便から戻って出られる時刻か、乗る児童のいちばん早い時刻。無ければ null（手で作ったルート・今までのルート）
  String? departureTime;

  TransportVehicleRoute({
    String? id,
    required this.vehicleName,
    required this.vehicleIndex,
    required this.transportType,
    required this.dateKey,
    this.trip = 1,
    List<TransportStop>? stops,
    this.capacity = 5,
    this.googleMapsUrl,
    this.totalDistanceMeters,
    this.totalDurationSeconds,
    this.optimizedAt,
    this.note,
    this.departureTime,
  })  : id = id ?? const Uuid().v4(),
        stops = stops ?? [];

  /// 総距離表示
  String get totalDistanceLabel {
    if (totalDistanceMeters == null) return '—';
    if (totalDistanceMeters! < 1000) return '${totalDistanceMeters}m';
    return '${(totalDistanceMeters! / 1000).toStringAsFixed(1)}km';
  }

  /// 総所要時間表示
  String get totalDurationLabel {
    if (totalDurationSeconds == null) return '—';
    final minutes = totalDurationSeconds! ~/ 60;
    if (minutes < 60) return '$minutes分';
    final h = minutes ~/ 60;
    final m = minutes % 60;
    return '$h時間$m分';
  }

  /// 乗車人数
  int get passengerCount => stops.length;

  /// 満員かどうか
  bool get isFull => passengerCount >= capacity;

  /// 区分ラベル
  String get typeLabel =>
      transportType == TransportType.pickup ? 'お迎え' : 'お送り';

  /// 「1便」
  String get tripLabel => '$trip便';

  // ── Firestore ─────────────────────────────────────────────────
  // facilities/{facilityId}/transportRoutes/{date}_{pickup|dropoff}_{vehicleIndex}
  // （2 便からは {date}_{pickup|dropoff}_{vehicleIndex}_t{trip}）

  /// 業務データの項目（記録欄・作成日時を除く）
  Map<String, dynamic> toFirestoreData() => {
        'routeId': id,
        'date': dateKey,
        'transportType': transportType.name,
        'vehicleIndex': vehicleIndex,
        'trip': trip,
        'vehicleName': vehicleName,
        'capacity': capacity,
        'stops': [for (final s in stops) s.toFirestoreData()],
        'googleMapsUrl': googleMapsUrl,
        'totalDistanceMeters': totalDistanceMeters,
        'totalDurationSeconds': totalDurationSeconds,
        'optimizedAt': optimizedAt == null ? null : Timestamp.fromDate(optimizedAt!),
        'note': note,
        'departureTime': departureTime,
      };

  factory TransportVehicleRoute.fromFirestore(Map<String, dynamic> d) =>
      TransportVehicleRoute(
        id: readString(d['routeId']),
        vehicleName: readString(d['vehicleName']) ?? '',
        vehicleIndex: readInt(d['vehicleIndex'], 0),
        // 項目の無い今までのルート（2026-12-02 より前）は 1 便
        trip: readInt(d['trip'], 1) < 1 ? 1 : readInt(d['trip'], 1),
        transportType: d['transportType'] == TransportType.dropoff.name
            ? TransportType.dropoff
            : TransportType.pickup,
        dateKey: readString(d['date']) ?? '',
        stops: d['stops'] is List
            ? [for (final s in d['stops'] as List) if (s is Map) TransportStop.fromFirestore(s)]
            : <TransportStop>[],
        capacity: readInt(d['capacity'], 5),
        googleMapsUrl: readString(d['googleMapsUrl']),
        totalDistanceMeters: d['totalDistanceMeters'] is num
            ? (d['totalDistanceMeters'] as num).toInt()
            : null,
        totalDurationSeconds: d['totalDurationSeconds'] is num
            ? (d['totalDurationSeconds'] as num).toInt()
            : null,
        optimizedAt: readTimestamp(d['optimizedAt']),
        note: readString(d['note']),
        departureTime: readString(d['departureTime']),
      );
}

// ── LatLng helper ────────────────────────────────────────────
/// Geocoding 結果の LatLng（Hive 非管理の軽量クラス）
class LatLngPoint {
  final double lat;
  final double lng;
  const LatLngPoint(this.lat, this.lng);

  @override
  String toString() => '($lat, $lng)';
}
