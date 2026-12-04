import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/fs_values.dart';
import '../data/pending_echoes.dart';
import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/transport_plan.dart';
import '../utils/clock_time.dart';
import '../utils/geo_util.dart';
import 'google_maps_service.dart';
import 'maps_js_service.dart';
import 'settings_service.dart';

/// 送迎計画サービス
///
/// 保存先: Firestore `facilities/{facilityId}/transportRoutes/{date}_{pickup|dropoff}_{vehicleIndex}`
/// （日 × お迎え/お送り × 車両 × 便 = 1 ドキュメント。停留所の並びはルートの中に持つ）。
/// 2026-12-02: 便を足した。1 便は今までと同じ名前、2 便からは末尾に `_t{便}`。
/// - 日付ごとに購読し、端末内に持つ。読み取りは従来どおり同期（先に [ensureDate]）。
///   他の端末の変更は購読で届き、[ChangeNotifier] で画面へ知らせる。
/// - 保存はルート 1 件をまとめて書く（同じルートへの書き込みは後勝ち）。担当者が必要。
///   送信は待たずに戻る（失敗は DataErrors で知らせる）。
/// - グループ分け・最適化・時刻計算の中身は変えていない（このステップの範囲外）。
class TransportPlanService extends ChangeNotifier {
  TransportPlanService._();
  static final TransportPlanService instance = TransportPlanService._();

  final Map<String, TransportVehicleRoute> _cache = {};

  /// 最後に保存先と一致していた内容（担当者が選ばれず保存しなかったときに戻す）
  final Map<String, Map<String, dynamic>> _base = {};

  /// 自分の書き込みの遅れて届いた折り返し（古い内容）を見分ける
  final PendingEchoesByDoc _echoes = PendingEchoesByDoc();
  final Map<String, _DateState> _dates = {};
  bool _attached = false;

  bool get isAttached => _attached;

  CollectionReference<Map<String, dynamic>> get _col =>
      FacilityContext.instance.col(FsPaths.transportRoutes);

  // ── 接続 ────────────────────────────────────────────────────

  /// ログイン後に呼ぶ。今日の分を読み込む。
  Future<void> attach({DateTime? today}) async {
    await detach();
    _attached = true;
    final t = today ?? DateTime.now();
    await ensureDate(_dateKeyOf(t));
    debugPrint('[TransportPlanService] attached: routes=${_cache.length}');
  }

  Future<void> detach() async {
    for (final d in _dates.values) {
      await d.cancel();
    }
    _dates.clear();
    _cache.clear();
    _base.clear();
    _echoes.clear();
    _attached = false;
  }

  static String _dateKeyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// [dateKey]（"YYYY-MM-DD"）のルートを購読し、最初の読み込みを待つ
  Future<void> ensureDate(String dateKey) {
    if (!FacilityContext.instance.isAttached) return Future.value();
    final existing = _dates[dateKey];
    if (existing != null) {
      return existing.isReady ? Future<void>.value() : existing.ready;
    }
    final st = _DateState();
    _dates[dateKey] = st;
    st.sub = _col.where('date', isEqualTo: dateKey).snapshots().listen((snap) {
      var changed = false;
      for (final ch in snap.docChanges) {
        final id = ch.doc.id;
        if (ch.type == DocumentChangeType.removed) {
          changed |= _cache.remove(id) != null;
          _base.remove(id);
          continue;
        }
        final data = ch.doc.data();
        if (data == null) continue;
        final r = TransportVehicleRoute.fromFirestore(data);
        final normalized = r.toFirestoreData();
        // 自分の古い書き込みの折り返し（この後の書き込みが控えている）: 戻さない
        if (_echoes.isStaleEcho(id, normalized)) continue;
        final known = _base[id];
        _base[id] = normalized;
        if (known != null &&
            _cache.containsKey(id) &&
            fsChangedFields(known, normalized).isEmpty) {
          continue; // 自分の書き込みの折り返し
        }
        _cache[id] = r;
        changed = true;
      }
      st.complete();
      if (changed) notifyListeners();
    }, onError: (Object e) {
      DataErrors.report('送迎計画を読み込めませんでした（${DataErrors.describe(e)}）');
      st.complete();
    });
    return st.ready.timeout(const Duration(seconds: 10), onTimeout: () {
      debugPrint('[TransportPlanService] $dateKey first snapshot timeout');
    });
  }

  // ── 基本 CRUD ────────────────────────────────────────────────

  static String docIdOf(String dateKey, int vehicleIndex, TransportType type,
      {int trip = 1}) {
    final typeStr = type == TransportType.pickup ? 'pickup' : 'dropoff';
    final base = '${dateKey}_${typeStr}_$vehicleIndex';
    return trip <= 1 ? base : '${base}_t$trip';
  }

  static String _idOf(TransportVehicleRoute r) =>
      docIdOf(r.dateKey, r.vehicleIndex, r.transportType, trip: r.trip);

  /// 指定日の全ルートを取得（読み込み済みの日だけ。必要なら先に [ensureDate]）
  List<TransportVehicleRoute> getRoutesByDate(String dateKey) {
    return _cache.values
        .where((r) => r.dateKey == dateKey)
        .toList()
      ..sort((a, b) {
        final typeComp = a.transportType.index.compareTo(b.transportType.index);
        if (typeComp != 0) return typeComp;
        final tripComp = a.trip.compareTo(b.trip);
        if (tripComp != 0) return tripComp;
        return a.vehicleIndex.compareTo(b.vehicleIndex);
      });
  }

  /// お迎えルート一覧
  List<TransportVehicleRoute> getPickupRoutes(String dateKey) =>
      getRoutesByDate(dateKey)
          .where((r) => r.transportType == TransportType.pickup)
          .toList();

  /// お送りルート一覧
  List<TransportVehicleRoute> getDropoffRoutes(String dateKey) =>
      getRoutesByDate(dateKey)
          .where((r) => r.transportType == TransportType.dropoff)
          .toList();

  /// ルートを保存（ルート 1 件をまとめて書く）
  ///
  /// [stamp] を省略すると担当者を求める。選ばれなければ、画面が持っている
  /// ルートを保存先の内容に戻して [StaffNotSelectedException] を投げる。
  Future<void> saveRoute(TransportVehicleRoute route, {AuditStamp? stamp}) async {
    final id = _idOf(route);
    AuditStamp s;
    try {
      s = stamp ?? await StaffSession.instance.requireStamp();
    } on StaffNotSelectedException {
      _restoreFromBase(id, route);
      notifyListeners();
      rethrow;
    }
    final data = route.toFirestoreData();
    final isNew = !_base.containsKey(id);
    _cache[id] = route;
    _base[id] = data;
    _echoes.add(id, data);
    notifyListeners();
    DataErrors.send(
      // 作成日時を残すため merge（停留所の配列はまとめて置き換わる）
      _col.doc(id).set({...data, ...(isNew ? s.toCreateFields() : s.toFields())},
          SetOptions(merge: true)),
      what: '送迎計画（${route.vehicleName} ${route.typeLabel}）',
    );
    debugPrint('[TransportPlanService] saved: $id by $s');
  }

  /// 保存しなかった変更を取り消す（画面が持っているオブジェクトの中身を戻す）
  void _restoreFromBase(String id, TransportVehicleRoute route) {
    final base = _base[id];
    if (base == null) {
      _cache.remove(id);
      return;
    }
    final r = TransportVehicleRoute.fromFirestore(base);
    route
      ..vehicleName = r.vehicleName
      ..capacity = r.capacity
      ..googleMapsUrl = r.googleMapsUrl
      ..totalDistanceMeters = r.totalDistanceMeters
      ..totalDurationSeconds = r.totalDurationSeconds
      ..optimizedAt = r.optimizedAt
      ..note = r.note;
    route.stops
      ..clear()
      ..addAll(r.stops);
    _cache[id] = route;
  }

  /// 何件かのルートを一度に書き、[remove] のルートを消す（便の間の移動・便の作り直し。
  /// 担当者が必要。選ばれなければ、画面が持っているルートを保存先の内容に戻す）
  Future<void> saveRoutes(List<TransportVehicleRoute> routes,
      {List<TransportVehicleRoute> remove = const [], AuditStamp? stamp}) async {
    AuditStamp s;
    try {
      s = stamp ?? await StaffSession.instance.requireStamp();
    } on StaffNotSelectedException {
      for (final r in routes) {
        _restoreFromBase(_idOf(r), r);
      }
      notifyListeners();
      rethrow;
    }
    final batch = FacilityContext.instance.db.batch();
    final keep = {for (final r in routes) _idOf(r)};
    for (final r in remove) {
      final id = _idOf(r);
      if (keep.contains(id)) continue;
      _cache.remove(id);
      _base.remove(id);
      batch.delete(_col.doc(id));
    }
    for (final r in routes) {
      final id = _idOf(r);
      final data = r.toFirestoreData();
      final isNew = !_base.containsKey(id);
      _cache[id] = r;
      _base[id] = data;
      _echoes.add(id, data);
      batch.set(_col.doc(id), {...data, ...(isNew ? s.toCreateFields() : s.toFields())},
          SetOptions(merge: true));
    }
    notifyListeners();
    DataErrors.send(batch.commit(), what: '送迎計画');
    debugPrint('[TransportPlanService] saved ${routes.length} / removed ${remove.length} by $s');
  }

  /// その日・その区分の便の番号（小さい順。ルートが無ければ空）
  List<int> tripsOf(String dateKey, TransportType type) => {
        for (final r in getRoutesByDate(dateKey))
          if (r.transportType == type) r.trip
      }.toList()
        ..sort();

  /// 便を足す（いちばん大きい便の次の番号で、車ごとに空のルートを作る。担当者が必要）
  Future<int> addTrip(String dateKey, TransportType type) async {
    final trips = tripsOf(dateKey, type);
    final next = trips.isEmpty ? 1 : trips.last + 1;
    final settings = SettingsService.instance.getSettings();
    await saveRoutes([
      for (var i = 0; i < settings.vehicleCount; i++)
        TransportVehicleRoute(
          vehicleName: i < settings.vehicleNames.length
              ? settings.vehicleNames[i]
              : '車両${i + 1}',
          vehicleIndex: i,
          transportType: type,
          dateKey: dateKey,
          trip: next,
          capacity: i < settings.vehicleCapacities.length
              ? settings.vehicleCapacities[i]
              : 5,
        ),
    ]);
    return next;
  }

  /// 停留所を別の便・車へ移す（移した先の最後に足す。担当者が必要）
  Future<void> moveStop(
      TransportVehicleRoute from, int stopIndex, TransportVehicleRoute to) async {
    if (identical(from, to) || stopIndex < 0 || stopIndex >= from.stops.length) return;
    final stop = from.stops.removeAt(stopIndex);
    to.stops.add(stop);
    for (final r in [from, to]) {
      for (var i = 0; i < r.stops.length; i++) {
        r.stops[i].orderIndex = i;
      }
      // 並びが変わったので、最適化の結果は使わない
      r
        ..optimizedAt = null
        ..totalDistanceMeters = null
        ..totalDurationSeconds = null
        ..googleMapsUrl = null;
    }
    await saveRoutes([from, to]);
  }

  /// ルートを削除
  Future<void> deleteRoute(
      String dateKey, int vehicleIndex, TransportType type, {int trip = 1}) async {
    await StaffSession.instance.requireStamp();
    final id = docIdOf(dateKey, vehicleIndex, type, trip: trip);
    _cache.remove(id);
    _base.remove(id);
    notifyListeners();
    DataErrors.send(_col.doc(id).delete(), what: '送迎計画の削除');
  }

  /// 指定日のルートを全削除
  Future<void> clearDate(String dateKey) async {
    await ensureDate(dateKey);
    await StaffSession.instance.requireStamp();
    final ids = _cache.entries
        .where((e) => e.value.dateKey == dateKey)
        .map((e) => e.key)
        .toList();
    if (ids.isEmpty) return;
    final batch = FacilityContext.instance.db.batch();
    for (final id in ids) {
      batch.delete(_col.doc(id));
      _cache.remove(id);
      _base.remove(id);
    }
    notifyListeners();
    DataErrors.send(batch.commit(), what: '送迎計画（$dateKey）の削除');
  }

  // ── AI グループ分け ──────────────────────────────────────────

  /// 利用者を車両に自動グループ分けする
  ///
  /// アルゴリズム:
  /// 1. 利用者の住所を Geocoding して LatLng を取得
  /// 2. 事業所を中心に、k-means 的クラスタリング（Haversine 距離）
  /// 3. 定員超過の場合は近隣クラスタに移動
  ///
  /// APIキーがない場合 → 均等分割（フォールバック）
  ///
  /// お迎え（2026-12-01）: [pickupChoices]（児童 ID → その日のお迎え先）を渡すと、
  /// 「お迎えなし」の児童は入れず、その日のお迎え先の住所・座標で停留所を作る。
  /// 渡さない児童・お送りは今までどおり送迎場所1。
  ///
  /// 便（2026-12-02）: お迎えで [pickupTimes]（児童 ID → その日のお迎えの時刻 "14:40"。
  /// 未設定は null）を渡すと、時刻で便に分けてから振り分ける（[planPickupTrips]）。
  /// 定員を超えて詰め込まず、乗れない児童はどのルートにも入れない（画面で「乗れていない児童」）。
  /// 渡さないとき・お送りは今までどおり 1 便で、場所だけで振り分ける（足りなければ超えて入れる）。
  Future<List<TransportVehicleRoute>> autoGroupCustomers({
    required String dateKey,
    required List<Customer> customers,
    required TransportType type,
    String? apiKey,
    Map<String, PickupChoice>? pickupChoices,
    Map<String, String?>? pickupTimes,
  }) async {
    if (type == TransportType.pickup && pickupChoices != null) {
      customers = [
        for (final c in customers)
          if (!(pickupChoices[c.id]?.isNone ?? false)) c
      ];
    }
    // 停留所に使う送迎場所の番号（お迎えはその日のお迎え先、ほかは送迎場所1）
    int locOf(Customer c) {
      if (type != TransportType.pickup) return 0;
      final i = pickupChoices?[c.id]?.index ?? 0;
      return i >= 0 && i < c.transportLocations.length ? i : 0;
    }

    final settings = SettingsService.instance.getSettings();
    final vehicleCount = settings.vehicleCount;
    final vehicleNames = settings.vehicleNames;
    final vehicleCapacities = settings.vehicleCapacities;

    if (customers.isEmpty) {
      return List.generate(vehicleCount, (i) => TransportVehicleRoute(
        vehicleName: vehicleNames[i],
        vehicleIndex: i,
        transportType: type,
        dateKey: dateKey,
        capacity: i < vehicleCapacities.length ? vehicleCapacities[i] : 5,
      ));
    }

    // 住所リストを収集（お迎えはその日のお迎え先、お送りは送迎場所1）
    final addresses = customers.map((c) {
      if (c.transportLocations.isNotEmpty) {
        return c.transportLocations[locOf(c)];
      }
      return '';
    }).toList();

    // ── Day 8: 採用済み座標を優先し、未解決分のみ geocode する ──
    // coords[0] が resolved/manual → API を呼ばず採用済み座標を使用
    // 未解決 → 従来通り geocodeAddress(transportLocations[0])
    final latLngs = List<({double lat, double lng})?>.filled(customers.length, null);
    final toGeocodeIdx = <int>[];
    int resolvedCount = 0;
    for (int i = 0; i < customers.length; i++) {
      final c = customers[i];
      final coord = c.transportCoord(locOf(c));
      if (c.isTransportResolved(locOf(c)) && coord != null) {
        latLngs[i] = coord;
        resolvedCount++;
      } else if (addresses[i].isNotEmpty) {
        toGeocodeIdx.add(i);
      }
    }
    debugPrint('[TransportPlanService] stop coord source: '
        'resolved($resolvedCount) / geocode(${toGeocodeIdx.length}) / '
        'none(${customers.length - resolvedCount - toGeocodeIdx.length})');

    if (apiKey != null && apiKey.isNotEmpty && toGeocodeIdx.isNotEmpty) {
      try {
        final jsResults = await MapsJsService.instance.geocodeBatch(
          toGeocodeIdx.map((i) => addresses[i]).toList(),
        );
        for (int k = 0; k < toGeocodeIdx.length; k++) {
          final r = k < jsResults.length ? jsResults[k] : null;
          if (r != null) latLngs[toGeocodeIdx[k]] = (lat: r.lat, lng: r.lng);
        }
      } catch (e) {
        debugPrint('[TransportPlanService] geocode batch (JS) failed: $e');
      }
    }

    // 事業所座標
    final facilityLat = settings.facilityLat ?? 42.924;
    final facilityLng = settings.facilityLng ?? 143.196;

    TransportStop stopOf(Customer customer, int j) {
      final ci = customers.indexOf(customer);
      final ll = ci < latLngs.length ? latLngs[ci] : null;
      final addr = ci < addresses.length ? addresses[ci] : '';
      final loc = customer.transportLocations.isEmpty ? null : locOf(customer);
      return TransportStop(
        customerId: customer.id,
        customerName: customer.name,
        address: addr,
        lat: ll?.lat,
        lng: ll?.lng,
        orderIndex: j,
        locationIndex: loc,
        locationLabel: loc == null ? null : customer.transportLabel(loc),
        pickupTime: pickupTimes == null ? null : ClockTime.normalize(pickupTimes[customer.id]),
      );
    }

    TransportVehicleRoute routeOf(int i, int trip, List<TransportStop> stops) =>
        TransportVehicleRoute(
          vehicleName: i < vehicleNames.length ? vehicleNames[i] : '車両${i + 1}',
          vehicleIndex: i,
          transportType: type,
          dateKey: dateKey,
          trip: trip,
          stops: stops,
          capacity: i < vehicleCapacities.length ? vehicleCapacities[i] : 5,
        );

    // お迎えの便（時刻で便の候補に分け、候補ごとに場所で振り分ける）
    if (type == TransportType.pickup && pickupTimes != null) {
      final times = [for (final c in customers) ClockTime.toMinutes(pickupTimes[c.id])];
      final plan = planPickupTrips(
        ids: [for (final c in customers) c.id],
        addresses: addresses,
        latLngs: latLngs,
        times: times,
        facilityLat: facilityLat,
        facilityLng: facilityLng,
        capacities: [
          for (var v = 0; v < vehicleCount; v++)
            v < vehicleCapacities.length ? vehicleCapacities[v] : 5,
        ],
        windowMinutes: settings.tripWindowMinutes,
        turnaroundMinutes: settings.vehicleTurnaroundMinutes,
        maxTrips: settings.maxTripsPerVehicle,
        maxWaitMinutes: settings.maxWaitMinutes,
        dropLongWait: settings.dropLongWaitTrips,
      );
      final out = <TransportVehicleRoute>[];
      for (final pr in plan.routes) {
        // 停留所は時刻の順（同じ時刻は振り分けの順＝方角の順）。時刻の無い児童は後ろ
        final members = [...pr.members];
        final pos = {for (var k = 0; k < members.length; k++) members[k]: k};
        members.sort((a, b) {
          final x = times[a], y = times[b];
          if (x != null && y != null && x != y) return x.compareTo(y);
          if ((x == null) != (y == null)) return x == null ? 1 : -1;
          return pos[a]!.compareTo(pos[b]!);
        });
        out.add(routeOf(pr.vehicle, pr.trip,
            [for (var j = 0; j < members.length; j++) stopOf(customers[members[j]], j)])
          // 車が出られる時刻（画面で「出られるのは16:50ごろ」と待ち時間を出す）
          ..departureTime = pr.departure == null ? null : ClockTime.format(pr.departure!));
      }
      // どの車にも 1 便のルートを置く（空でも）
      for (var v = 0; v < vehicleCount; v++) {
        if (!out.any((r) => r.vehicleIndex == v && r.trip == 1)) out.add(routeOf(v, 1, []));
      }
      out.sort((a, b) {
        final c = a.trip.compareTo(b.trip);
        return c != 0 ? c : a.vehicleIndex.compareTo(b.vehicleIndex);
      });
      debugPrint('[TransportPlanService] trips: routes=${out.length}, '
          'notRiding=${plan.notRiding.length}, untimed=${plan.untimed.length}');
      return out;
    }

    // 車への振り分け（同じお迎え先は同じ車。方角の順に連続したかたまりで、定員の比）
    final clusters = _clusterCustomers(
      customers,
      addresses,
      latLngs,
      facilityLat,
      facilityLng,
      vehicleCount,
      vehicleCapacities,
    );

    // ルートを生成
    final routes = <TransportVehicleRoute>[];
    for (int i = 0; i < vehicleCount; i++) {
      final clusterCustomers = clusters[i];
      final stops = <TransportStop>[];

      for (int j = 0; j < clusterCustomers.length; j++) {
        final customer = clusterCustomers[j];
        final customerIndex = customers.indexOf(customer);
        final ll = customerIndex < latLngs.length ? latLngs[customerIndex] : null;
        final addr = customerIndex < addresses.length ? addresses[customerIndex] : '';

        final loc = customer.transportLocations.isEmpty ? null : locOf(customer);
        stops.add(TransportStop(
          customerId: customer.id,
          customerName: customer.name,
          address: addr,
          lat: ll?.lat,
          lng: ll?.lng,
          orderIndex: j,
          locationIndex: loc,
          locationLabel: loc == null ? null : customer.transportLabel(loc),
        ));
      }

      final route = TransportVehicleRoute(
        vehicleName: i < vehicleNames.length ? vehicleNames[i] : '車両${i + 1}',
        vehicleIndex: i,
        transportType: type,
        dateKey: dateKey,
        stops: stops,
        capacity: i < vehicleCapacities.length ? vehicleCapacities[i] : 5,
      );
      routes.add(route);
    }

    return routes;
  }

  /// ルート最適化（Nearest Neighbor TSP + Directions API）
  ///
  /// 構成: 事業所 → 停留所1 → ... → 停留所N → 事業所 （ラウンドトリップ）
  /// お迎え・お送り両方とも同じ構成
  ///
  /// 時刻算出ロジック:
  ///   お迎え: 事業所帰着時刻(利用開始) から逆算で各停留所のお迎え時刻を算出
  ///   お送り: 事業所出発時刻(利用終了) から順算で各停留所の到着時刻を算出
  Future<TransportVehicleRoute> optimizeRoute(
    TransportVehicleRoute route,
    String facilityAddress, [
    String? apiKey, // deprecated: 互換性維持のため残す。内部では MapsJsService を使用
  ]) async {
    // 毎回最新の設定を取得（キャッシュを使わない）
    final settings = SettingsService.instance.getSettings();
    final facilityLat = settings.facilityLat;
    final facilityLng = settings.facilityLng;

    debugPrint('[TransportPlanService] optimizeRoute: '
        '${route.vehicleName} ${route.typeLabel}, '
        'stops=${route.stops.length}, optimize=true');
    debugPrint('[TransportPlanService] using latest facilityLatLng='
        '${facilityLat != null ? "${facilityLat.toStringAsFixed(7)},${facilityLng!.toStringAsFixed(7)}" : "null (未設定)"}');

    if (route.stops.isEmpty) {
      route.optimizedAt = DateTime.now();
      await saveRoute(route);
      return route;
    }

    if (route.stops.length == 1) {
      // 停留所が1件なら並び替え不要、時刻・距離計算のみ
      route.stops[0].orderIndex = 0;
      if (facilityLat != null && facilityLng != null) {
        try {
          await _attachDirectionsDataRoundTrip(
            route: route,
            reorderedStops: route.stops,
            facilityLat: facilityLat,
            facilityLng: facilityLng,
            facilityAddress: facilityAddress,
            optimize: false, // 1停留所は並び替え不要
          );
        } catch (e) {
          debugPrint('[TransportPlanService] directions (1 stop) failed: $e');
        }
      }
      route.optimizedAt = DateTime.now();
      route.googleMapsUrl = GoogleMapsService.buildGoogleMapsUrlRoundTrip(
        facilityLatLng: facilityLat != null ? '$facilityLat,$facilityLng' : null,
        facilityAddress: facilityAddress,
        stops: route.stops,
      );
      await saveRoute(route);
      return route;
    }

    // すべての停留所が LatLng を持っているか確認
    final allHaveGeocode = route.stops.every(
      (s) => s.lat != null && s.lng != null,
    );

    List<int> optimizedOrder;

    if (allHaveGeocode && facilityLat != null && facilityLng != null) {
      // Haversine 距離行列を構築（事業所 + 停留所全員）
      // index 0 = 事業所、1〜n = 停留所
      final n = route.stops.length + 1;
      final allLats = [facilityLat, ...route.stops.map((s) => s.lat!)];
      final allLngs = [facilityLng, ...route.stops.map((s) => s.lng!)];

      final matrix = List.generate(n, (i) {
        return List.generate(n, (j) {
          if (i == j) return 0;
          return GoogleMapsService.haversineDistance(
            allLats[i], allLngs[i],
            allLats[j], allLngs[j],
          ).round();
        });
      });

      // TSP 最近傍法（事業所=index0 から出発）
      final rawOrder = GoogleMapsService.optimizeRouteNearestNeighbor(
        matrix,
        0, // 事業所から出発
      );
      // index 0（事業所）を除いた停留所インデックス（0始まり）
      optimizedOrder = rawOrder
          .where((i) => i > 0)
          .map((i) => i - 1)
          .toList();
    } else {
      // LatLng なし → 順番そのまま
      optimizedOrder = List.generate(route.stops.length, (i) => i);
    }

    // 停留所を暫定順（Haversine NN）に並び替え
    // ※ この順序は Routes API への入力順。optimize=true で呼ぶため、
    //   Routes API が optimizedIntermediateWaypointIndices を返した場合は
    //   _attachDirectionsDataRoundTrip 内でさらに並び替えられる。
    //   Routes API 失敗時（Haversine fallback）はこの NN 順がそのまま使われる。
    final reordered = optimizedOrder.map((i) => route.stops[i]).toList();
    for (int i = 0; i < reordered.length; i++) {
      reordered[i].orderIndex = i;
    }
    debugPrint('[TransportPlanService] pre-order (Haversine NN): '
        '${reordered.map((s) => s.customerName).toList()}');

    // Routes API（optimizeWaypointOrder=true）で順序最適化 + 距離・時間取得
    if (allHaveGeocode && facilityLat != null && facilityLng != null) {
      try {
        await _attachDirectionsDataRoundTrip(
          route: route,
          reorderedStops: reordered,
          facilityLat: facilityLat,
          facilityLng: facilityLng,
          facilityAddress: facilityAddress,
          optimize: true,
        );
      } catch (e) {
        debugPrint('[TransportPlanService] directions failed: $e');
        // ── Haversine 直線距離フォールバック ──
        // Directions API が失敗してもアプリを落とさず、
        // 直線距離（Haversine）+ 30km/h 概算で時間を補完する。
        _attachHaversineFallback(
          route: route,
          reorderedStops: reordered,
          facilityLat: facilityLat,
          facilityLng: facilityLng,
        );
        // 呼び出し元（TransportScreen）へ通知するため例外を再スロー
        // → UI 側で SnackBar を表示できる
        throw DirectionsFallbackException(
          '経路計算に失敗しました。直線距離で概算を表示しています。',
          cause: e,
        );
      }
    }

    route.stops
      ..clear()
      ..addAll(reordered);
    route.optimizedAt = DateTime.now();

    // 事業所往復 Google Maps URL を生成
    route.googleMapsUrl = GoogleMapsService.buildGoogleMapsUrlRoundTrip(
      facilityLatLng: facilityLat != null ? '$facilityLat,$facilityLng' : null,
      facilityAddress: facilityAddress,
      stops: reordered,
    );

    await saveRoute(route);
    debugPrint('[TransportPlanService] optimized: ${route.vehicleName}, '
        'stops=${reordered.length}, '
        'totalDist=${route.totalDistanceLabel}, '
        'totalDur=${route.totalDurationLabel}');
    return route;
  }

  /// Routes API（ラウンドトリップ、JS Interop版）でセグメント距離・時間を設定し、時刻も算出
  ///
  /// 【使用API】
  ///   google.maps.routes.Route.computeRoutes()（Routes API）
  ///   旧 DirectionsService は 2026-02 に deprecated のため廃止済み。
  ///
  /// legs 構成（origin=事業所、destination=事業所）:
  ///   legs[0]: 事業所 → stops[0]
  ///   legs[1]: stops[0] → stops[1]
  ///   ...
  ///   legs[n]: stops[n-1] → 事業所
  ///
  /// 時刻計算:
  ///   お迎え: 事業所帰着時刻(利用開始)から逆算
  ///   お送り: 事業所出発時刻(利用終了)から順算
  ///
  /// [optimize] true のとき Routes API に optimizeWaypointOrder=true を渡し、
  ///   返却された optimizedIntermediateWaypointIndices で [reorderedStops] を
  ///   **その場で並び替える**（呼び出し元のリストが更新される）。
  ///   false のとき順序は固定（距離・時間取得のみ）。
  Future<void> _attachDirectionsDataRoundTrip({
    required TransportVehicleRoute route,
    required List<TransportStop> reorderedStops,
    required double facilityLat,
    required double facilityLng,
    required String facilityAddress,
    bool optimize = false,
  }) async {
    if (reorderedStops.isEmpty) return;

    // LatLng を持つ停留所のみ intermediate waypoint として使用
    final validStops = reorderedStops
        .where((s) => s.lat != null && s.lng != null)
        .toList();
    if (validStops.isEmpty) return;

    final facilityLatLng = LatLng(facilityLat, facilityLng);
    final waypointLatLngs = validStops
        .map((s) => LatLng(s.lat!, s.lng!))
        .toList();

    debugPrint('[TransportPlanService] _attachDirectionsDataRoundTrip (Routes API): '
        'facility=$facilityLat,$facilityLng, '
        'waypoints=${waypointLatLngs.length}件, optimize=$optimize');

    // JS Interop 経由で Routes API を呼ぶ
    final result = await MapsJsService.instance.getDirectionsRoundTrip(
      facilityLatLng: facilityLatLng,
      waypointLatLngs: waypointLatLngs,
      optimize: optimize,
    );

    // ── optimizedIntermediateWaypointIndices の反映 ──
    // optimize=true かつ有効な順列が返った場合のみ、停留所をその順に並び替える。
    // legs は最適化後の順序で返るため、並び替えてから leg データを割り当てる。
    if (optimize) {
      final order = result.optimizedOrder;
      final n = validStops.length;
      final isValidPermutation = order.length == n &&
          order.toSet().length == n &&
          order.every((i) => i >= 0 && i < n);

      if (isValidPermutation && n == reorderedStops.length) {
        final before = reorderedStops.map((s) => s.customerName).toList();
        final applied = order.map((i) => validStops[i]).toList();
        final isSameOrder = List.generate(n, (i) => i)
            .every((i) => order[i] == i);
        reorderedStops
          ..clear()
          ..addAll(applied);
        for (int i = 0; i < reorderedStops.length; i++) {
          reorderedStops[i].orderIndex = i;
        }
        final after = reorderedStops.map((s) => s.customerName).toList();
        debugPrint('[TransportPlanService] optimized stop order applied'
            '${isSameOrder ? " (順序変更なし)" : ""}: '
            'indices=$order, before=$before, after=$after');
      } else if (order.isEmpty) {
        debugPrint('[TransportPlanService] optimizedOrder is empty → '
            '入力順（Haversine NN）を維持');
      } else {
        debugPrint('[TransportPlanService] optimizedOrder invalid '
            '(order=$order, stops=$n) → 入力順を維持');
      }
    }

    // 合計距離・時間を route に設定
    route.totalDistanceMeters  = result.totalDistanceMeters;
    route.totalDurationSeconds = result.totalDurationSeconds;

    // 各区間の距離・時間を停留所に設定
    // result.legDistances / result.legDurations は JsDirectionsResult の互換ゲッター
    // （legs[i].distanceMeters / legs[i].durationSeconds の派生）
    // legs[0] = 事業所→stops[0]、legs[i] = stops[i-1]→stops[i]、legs[n] = stops[n-1]→事業所
    for (int i = 0; i < reorderedStops.length; i++) {
      if (i < result.legDistances.length) {
        reorderedStops[i].distanceFromPrevMeters  = result.legDistances[i];
        reorderedStops[i].durationFromPrevSeconds = result.legDurations[i];
      }
    }

    // 時刻算出（Routes API の durationSeconds を使用）
    _assignScheduledTimes(
      route: route,
      reorderedStops: reorderedStops,
      legDurationSeconds: result.legDurations,
    );
  }

  /// Haversine 直線距離フォールバック
  ///
  /// Directions API が失敗した場合に呼ばれる。
  /// 直線距離（Haversine 公式）と 30km/h 概算速度で
  /// route および各停留所の距離・時間を設定する。
  ///
  /// 注意:
  ///   - 実際の道路距離より短い場合がある（直線距離のため）
  ///   - 迂回係数 1.4 を GeoUtil.estimateDurationSeconds 内で補正済み
  ///   - 設定された値は「概算」であることをUIで明示すること
  void _attachHaversineFallback({
    required TransportVehicleRoute route,
    required List<TransportStop> reorderedStops,
    required double facilityLat,
    required double facilityLng,
  }) {
    final validStops = reorderedStops
        .where((s) => s.lat != null && s.lng != null)
        .toList();
    if (validStops.isEmpty) return;

    final stopPoints = validStops
        .map((s) => (lat: s.lat!, lng: s.lng!))
        .toList();

    final fallback = GeoUtil.roundTripFallback(
      facilityLat: facilityLat,
      facilityLng: facilityLng,
      stops: stopPoints,
    );

    // 停留所に距離・時間を設定（legs[0]〜legs[n-1]、帰路 legs[n] は除く）
    for (int i = 0; i < reorderedStops.length; i++) {
      if (i < fallback.distances.length) {
        reorderedStops[i].distanceFromPrevMeters  = fallback.distances[i];
        reorderedStops[i].durationFromPrevSeconds = fallback.durations[i];
      }
    }

    // 合計距離・時間（帰路を含む全 legs の合算）
    final totalDist = fallback.distances.fold(0, (a, b) => a + b);
    final totalDur  = fallback.durations.fold(0,  (a, b) => a + b);
    route.totalDistanceMeters  = totalDist;
    route.totalDurationSeconds = totalDur;

    // 時刻算出（フォールバック値で概算）
    _assignScheduledTimes(
      route: route,
      reorderedStops: reorderedStops,
      legDurationSeconds: fallback.durations,
    );

    debugPrint('[TransportPlanService] Haversine fallback applied: '
        'totalDist=${totalDist}m (概算), totalDur=${totalDur}s (概算), '
        'stops=${reorderedStops.length}件');
  }

  /// 時刻計算ロジック
  ///
  /// お迎え: 事業所帰着時刻(利用開始) から逆算して各停留所のお迎え時刻を算出
  ///   時刻[stops[k]] = 時刻[stops[k+1]] − legs[k+1].duration
  ///
  /// お送り: 事業所出発時刻(利用終了) から順算して各停留所の到着時刻を算出
  ///   時刻[stops[0]] = 事業所出発 + legs[0].duration
  ///   時刻[stops[k]] = 時刻[stops[k-1]] + legs[k].duration
  void _assignScheduledTimes({
    required TransportVehicleRoute route,
    required List<TransportStop> reorderedStops,
    required List<int> legDurationSeconds,
  }) {
    if (reorderedStops.isEmpty || legDurationSeconds.isEmpty) return;

    final settings = SettingsService.instance.getSettings();
    final isPickup = route.transportType == TransportType.pickup;

    // ベース時刻を HH:mm 文字列から DateTime に変換
    final baseTimeStr = isPickup
        ? settings.defaultPickupStart // お迎え: 帰着時刻 = 利用開始
        : settings.defaultDropoffEnd; // お送り: 出発時刻 = 利用終了

    DateTime? baseTime;
    try {
      final parts = baseTimeStr.split(':');
      if (parts.length == 2) {
        final now = DateTime.now();
        baseTime = DateTime(
          now.year, now.month, now.day,
          int.parse(parts[0]),
          int.parse(parts[1]),
        );
      }
    } catch (_) {
      return; // 時刻取得失敗: 計算スキップ
    }
    if (baseTime == null) return;

    if (isPickup) {
      // お迎え: 逆算
      // legs: [F→s0, s0→s1, ..., sN-1→F]
      // 帰着時刻 = baseTime
      // sN の時刻 = baseTime - legs[N]  (最後の leg = sN-1→F)
      // s(N-1) の時刻 = sN の時刻 - legs[N-1]
      // ...
      var current = baseTime;
      // 最後の leg (停留所→事業所) の時間を引いた地点が最終停留所の時刻
      if (legDurationSeconds.length > reorderedStops.length) {
        current = current.subtract(
          Duration(seconds: legDurationSeconds.last),
        );
      }
      // 後ろから逆算
      for (int i = reorderedStops.length - 1; i >= 0; i--) {
        reorderedStops[i].scheduledTime =
            '${current.hour.toString().padLeft(2, '0')}:'
            '${current.minute.toString().padLeft(2, '0')}';
        if (i > 0 && i < legDurationSeconds.length) {
          current = current.subtract(
            Duration(seconds: legDurationSeconds[i]),
          );
        }
      }
    } else {
      // お送り: 順算
      // legs: [F→s0, s0→s1, ..., sN-1→F]
      // 出発時刻 = baseTime
      // s0 の時刻 = baseTime + legs[0]
      // s1 の時刻 = s0 の時刻 + legs[1]
      var current = baseTime;
      for (int i = 0; i < reorderedStops.length; i++) {
        if (i < legDurationSeconds.length) {
          current = current.add(Duration(seconds: legDurationSeconds[i]));
        }
        reorderedStops[i].scheduledTime =
            '${current.hour.toString().padLeft(2, '0')}:'
            '${current.minute.toString().padLeft(2, '0')}';
      }
    }

    debugPrint('[TransportPlanService] _assignScheduledTimes: '
        'type=${route.typeLabel}, '
        'stops=${reorderedStops.map((s) => '「${s.customerName}=${s.scheduledTime}」').join(", ")}');
  }

  // ── 車への振り分け ────────────────────────────────────────────

  /// 車への振り分け（2026-12-02）
  ///
  /// 1. 同じお迎え先（住所が同じ、または位置が同じ）の児童を 1 つの組にする
  /// 2. 位置のある組を事業所から見た方角の順に並べ、連続したかたまりで車に区切る。
  ///    車ごとの人数は定員の比。定員を超えないように区切る（組の人数が定員を
  ///    超えるときだけ組を分ける）。全部の定員でも足りないときは超えて入れる
  /// 3. 位置の無い組（住所の文字が同じなら同じ組）は、空きの多い車に入れる
  /// 4. どこから数え始めるかは、車をまたぐ組が少ない所 → 方角の空きが大きい所
  ///    → 方角の小さい所の順で決める（同じ入力なら同じ結果）
  List<List<Customer>> _clusterCustomers(
    List<Customer> customers,
    List<String> addresses,
    List<({double lat, double lng})?> latLngs,
    double facilityLat,
    double facilityLng,
    int vehicleCount,
    List<int> capacities,
  ) {
    final idx = assignVehicles(
      ids: [for (final c in customers) c.id],
      addresses: addresses,
      latLngs: latLngs,
      facilityLat: facilityLat,
      facilityLng: facilityLng,
      capacities: [
        for (var v = 0; v < vehicleCount; v++)
          v < capacities.length ? capacities[v] : 5,
      ],
    );
    return [
      for (final list in idx) [for (final i in list) customers[i]],
    ];
  }

  /// 住所の文字の比べ方（空白を除き、全角の英数字・記号を半角に、ハイフンの類いを揃える）
  @visibleForTesting
  static String normalizeAddress(String a) {
    final b = StringBuffer();
    for (final r in a.runes) {
      if (r == 0x20 || r == 0x3000 || r == 0x09 || r == 0x0A || r == 0x0D) {
        continue;
      }
      if (r == 0xFF0D || r == 0x2010 || r == 0x2212 || r == 0x2013 || r == 0x2014) {
        b.write('-');
      } else if (r >= 0xFF01 && r <= 0xFF5E) {
        b.writeCharCode(r - 0xFEE0);
      } else {
        b.writeCharCode(r);
      }
    }
    return b.toString();
  }

  /// 同じお迎え先（住所の文字が同じ、または位置が同じ）の児童の組（児童の番号。ID の順）。
  /// 住所も位置も無い児童は 1 人ずつ
  static List<List<int>> placeGroups({
    required List<String> ids,
    required List<String> addresses,
    required List<({double lat, double lng})?> latLngs,
    Iterable<int>? only,
  }) {
    final n = ids.length;
    final pick = only?.toSet();
    // 並べる順を入力の順によらないものにする（ID の順）
    final order = [for (var i = 0; i < n; i++) if (pick == null || pick.contains(i)) i]
      ..sort((a, b) {
        final c = ids[a].compareTo(ids[b]);
        return c != 0 ? c : a.compareTo(b);
      });
    ({double lat, double lng})? llOf(int i) => i < latLngs.length ? latLngs[i] : null;
    String addrOf(int i) => normalizeAddress(i < addresses.length ? addresses[i] : '');

    // ── 1. 同じお迎え先の組（住所が同じ、または位置が同じ）──
    final parent = List<int>.generate(n, (i) => i);
    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    }

    void union(int a, int b) {
      final ra = find(a), rb = find(b);
      if (ra == rb) return;
      // ID の順で先の児童を代表にする
      if (order.indexOf(ra) < order.indexOf(rb)) {
        parent[rb] = ra;
      } else {
        parent[ra] = rb;
      }
    }

    final byAddr = <String, int>{};
    final byPos = <String, int>{};
    for (final i in order) {
      final a = addrOf(i);
      if (a.isNotEmpty) {
        final f = byAddr[a];
        if (f == null) {
          byAddr[a] = i;
        } else {
          union(f, i);
        }
      }
      final ll = llOf(i);
      if (ll != null) {
        // 約 1m の違いは同じ位置とみなす
        final k = '${(ll.lat * 1e5).round()},${(ll.lng * 1e5).round()}';
        final f = byPos[k];
        if (f == null) {
          byPos[k] = i;
        } else {
          union(f, i);
        }
      }
    }
    final groupsByRoot = <int, List<int>>{};
    for (final i in order) {
      groupsByRoot.putIfAbsent(find(i), () => []).add(i);
    }
    final groups = groupsByRoot.values.toList();
    return groups;
  }

  /// 車への振り分け（児童の番号の一覧を車ごとに返す）。[_clusterCustomers] の中身
  @visibleForTesting
  static List<List<int>> assignVehicles({
    required List<String> ids,
    required List<String> addresses,
    required List<({double lat, double lng})?> latLngs,
    required double facilityLat,
    required double facilityLng,
    required List<int> capacities,
  }) {
    final n = ids.length;
    final vc = capacities.length;
    final out = List.generate(vc, (_) => <int>[]);
    if (vc == 0 || n == 0) return out;
    final caps = [for (final c in capacities) c < 0 ? 0 : c];

    ({double lat, double lng})? llOf(int i) => i < latLngs.length ? latLngs[i] : null;

    // ── 1. 同じお迎え先の組（住所が同じ、または位置が同じ）──
    final groups = placeGroups(ids: ids, addresses: addresses, latLngs: latLngs);

    // ── 2. 位置のある組を方角の順に並べる ──
    final geo = <_Unit>[];
    final noGeo = <List<int>>[];
    final cosLat = math.cos(facilityLat * math.pi / 180);
    for (final g in groups) {
      final withLl = g.where((i) => llOf(i) != null);
      if (withLl.isEmpty) {
        noGeo.add(g);
        continue;
      }
      final ll = llOf(withLl.first)!; // ID の順で先の児童の位置
      final dx = (ll.lng - facilityLng) * cosLat;
      final dy = ll.lat - facilityLat;
      var ang = math.atan2(dx, dy); // 北が 0、東回り
      if (ang < 0) ang += 2 * math.pi;
      geo.add(_Unit(g, ang, dx * dx + dy * dy, ids[g.first]));
    }
    geo.sort((a, b) {
      var c = a.angle.compareTo(b.angle);
      if (c != 0) return c;
      c = a.dist.compareTo(b.dist);
      return c != 0 ? c : a.key.compareTo(b.key);
    });

    final load = List<int>.filled(vc, 0);
    if (geo.isNotEmpty) {
      final total = geo.fold(0, (s, u) => s + u.members.length);
      final sizes = _proportional(total, caps);
      _Cut? best;
      for (var r = 0; r < geo.length; r++) {
        final seq = [...geo.sublist(r), ...geo.sublist(0, r)];
        final cut = _cut(seq, sizes, caps);
        // 数え始める前の方角の空き
        final prev = geo[(r - 1 + geo.length) % geo.length].angle;
        var gap = geo[r].angle - prev;
        if (gap <= 0) gap += 2 * math.pi;
        if (geo.length == 1) gap = 2 * math.pi;
        final cand = _Cut(cut.bounds, cut.splits, gap, r, seq);
        if (best == null ||
            cand.splits < best.splits ||
            (cand.splits == best.splits && cand.gap > best.gap + 1e-12)) {
          best = cand;
        }
      }
      final flat = [for (final u in best!.seq) ...u.members];
      var from = 0;
      for (var v = 0; v < vc; v++) {
        final to = best.bounds[v];
        out[v].addAll(flat.sublist(from, to));
        load[v] = to - from;
        from = to;
      }
    }

    // ── 3. 位置の無い組は、空きの多い車へ（大きい組から）──
    noGeo.sort((a, b) {
      final c = b.length.compareTo(a.length);
      return c != 0 ? c : ids[a.first].compareTo(ids[b.first]);
    });
    int mostFree() {
      var best = 0;
      for (var v = 1; v < vc; v++) {
        if (caps[v] - load[v] > caps[best] - load[best]) best = v;
      }
      return best;
    }

    for (final g in noGeo) {
      final v = mostFree();
      final freeAll = [for (var x = 0; x < vc; x++) caps[x] - load[x]]
          .fold(0, (s, f) => s + (f > 0 ? f : 0));
      if (caps[v] - load[v] >= g.length || freeAll < g.length) {
        // 1 台に入る、または全部の空きでも足りない → 組のまま 1 台へ
        out[v].addAll(g);
        load[v] += g.length;
        continue;
      }
      // どの車にも組のままでは入らないが、空きは足りる → 空きの多い車から分ける
      var rest = [...g];
      while (rest.isNotEmpty) {
        final w = mostFree();
        final take = math.min(caps[w] - load[w], rest.length);
        out[w].addAll(rest.take(take));
        load[w] += take;
        rest = rest.sublist(take);
      }
    }
    return out;
  }

  // ── 時刻で便に分ける（2026-12-02）────────────────────────────────

  /// お迎えの便の振り分け（児童の番号で返す。[autoGroupCustomers] の中身）
  ///
  /// 1. 時刻のある児童を時刻の早い順に並べ、いちばん早い児童の時刻から [windowMinutes]
  ///    に収まる児童までを 1 つの便の候補にする。残りで繰り返す
  /// 2. 候補ごとに、その時刻に出られる車だけで [assignVehicles] の振り分けをする
  ///    （同じお迎え先は同じ車、方角の順に連続したかたまり、定員は超えない）。
  ///    乗る人数に足りるだけの車を使い（定員の大きい車から）、残りの車はあとの便に残す。
  ///    車が出る時刻は、便の候補の時刻と、その車に乗る児童のいちばん早い時刻の遅いほう
  ///    （[PlannedTrip.departure]）。その時刻から [turnaroundMinutes] たてば次の便に使える
  ///    （2026-12-04。以前は便の候補の時刻から数えていて、児童の遅い車が早く戻る扱いになっていた）。
  ///    [maxTrips] を超えては使わない。便の番号は出発の順（どの車も同じ便には 1 回だけ）
  /// 3. 席が足りなければ、時刻の遅い児童から（同じお迎え先の組はなるべく分けずに）
  ///    次に車が出られる便に回す。どの便にも乗れない児童は [TripPlan.notRiding]。
  ///    [dropLongWait] のときは、回した先で [maxWaitMinutes] を超えて待たせる児童も乗せない
  ///    （[TripPlan.notRiding] と [TripPlan.longWait]）。既定は乗せる（画面で印を出す）
  /// 4. 時刻の無い児童は便の候補に入れず、空きのある便の車に [assignVehicles] の
  ///    決め方で入れる（[TripPlan.untimed]）。空きが無ければ [TripPlan.notRiding]
  /// 同じ入力なら同じ結果（入力の並びにもよらない）。
  static TripPlan planPickupTrips({
    required List<String> ids,
    required List<String> addresses,
    required List<({double lat, double lng})?> latLngs,
    required List<int?> times,
    required double facilityLat,
    required double facilityLng,
    required List<int> capacities,
    required int windowMinutes,
    required int turnaroundMinutes,
    required int maxTrips,
    int? maxWaitMinutes,
    bool dropLongWait = false,
  }) {
    final n = ids.length;
    final vc = capacities.length;
    final caps = [for (final c in capacities) c < 0 ? 0 : c];
    final routes = <PlannedTrip>[];
    final notRiding = <int>[];
    final longWait = <int>[];
    final untimed = <int>[for (var i = 0; i < n; i++) if (i >= times.length || times[i] == null) i];
    if (vc == 0) {
      return TripPlan(routes, [for (var i = 0; i < n; i++) i]..sort((a, b) => ids[a].compareTo(ids[b])), untimed);
    }
    int timeOf(int i) => times[i]!;
    int byTime(int a, int b) {
      final c = timeOf(a).compareTo(timeOf(b));
      if (c != 0) return c;
      final d = ids[a].compareTo(ids[b]);
      return d != 0 ? d : a.compareTo(b);
    }

    // ── 1. 便の候補 ──
    final timed = [for (var i = 0; i < n; i++) if (i < times.length && times[i] != null) i]..sort(byTime);
    final queue = <_TripCand>[];
    for (var k = 0; k < timed.length;) {
      final start = timeOf(timed[k]);
      final members = <int>[];
      while (k < timed.length && timeOf(timed[k]) <= start + windowMinutes) {
        members.add(timed[k++]);
      }
      queue.add(_TripCand(start, members));
    }

    final tripsUsed = List<int>.filled(vc, 0);
    final nextFree = List<int?>.filled(vc, null);
    // 便ごとの出発（時刻と、その便のルートの番号）
    final departures = <(int, List<int>)>[];

    void pushTo(int time, List<int> members) {
      // 出られる時刻までに始まる候補があれば、そこへ（そこでも乗れなければ、さらに次へ）
      if (queue.isNotEmpty && queue.first.start <= time) {
        queue.first.members.addAll(members);
        return;
      }
      var at = 0;
      while (at < queue.length && queue[at].start < time) {
        at++;
      }
      queue.insert(at, _TripCand(time, members));
    }

    while (queue.isNotEmpty) {
      final c = queue.removeAt(0);
      final members = [...c.members]..sort(byTime);
      final t = c.start;
      // 回した先で待ち時間が長すぎる児童は、選んでいれば乗せない（「乗れていない児童」）
      if (dropLongWait && maxWaitMinutes != null) {
        final tooLong = [for (final i in members) if (t - timeOf(i) > maxWaitMinutes) i];
        if (tooLong.isNotEmpty) {
          longWait.addAll(tooLong);
          notRiding.addAll(tooLong);
          members.removeWhere(tooLong.contains);
          if (members.isEmpty) continue;
        }
      }
      final avail = [
        for (var v = 0; v < vc; v++)
          if (tripsUsed[v] < maxTrips && (nextFree[v] == null || nextFree[v]! <= t)) v
      ];
      int? nextDeparture() {
        int? best;
        for (var v = 0; v < vc; v++) {
          final f = nextFree[v];
          if (tripsUsed[v] >= maxTrips || f == null || f <= t) continue;
          if (best == null || f < best) best = f;
        }
        return best;
      }

      if (avail.isEmpty) {
        final nf = nextDeparture();
        if (nf == null) {
          notRiding.addAll(members);
        } else {
          pushTo(nf, members);
        }
        continue;
      }
      final seats = avail.fold(0, (s, v) => s + caps[v]);
      // 乗る児童: 時刻の早い組から、組のまま席に入るだけ（入らない組からあとは次の便へ）
      final groups = placeGroups(ids: ids, addresses: addresses, latLngs: latLngs, only: members)
        ..sort((a, b) {
          final x = a.map(timeOf).reduce(math.min), y = b.map(timeOf).reduce(math.min);
          if (x != y) return x.compareTo(y);
          return ids[a.first].compareTo(ids[b.first]);
        });
      final riders = <int>[], rest = <int>[];
      for (final g in groups) {
        if (rest.isEmpty && riders.length + g.length <= seats) {
          riders.addAll(g);
        } else {
          rest.addAll(g);
        }
      }
      if (riders.isEmpty && seats > 0) {
        // いちばん早い組が席より多い: その組だけは分ける
        final first = [...groups.first]..sort(byTime);
        riders.addAll(first.take(seats));
        rest
          ..removeWhere(first.take(seats).contains)
          ..sort(byTime);
      }
      if (riders.isEmpty) {
        notRiding.addAll(members);
        continue;
      }
      // 乗る人数に足りるだけの車を使う（定員の大きい車から。同じなら車の番号の順）。
      // 使わない車は、あとの便のために残す
      final byCap = [...avail]
        ..sort((a, b) {
          final c = caps[b].compareTo(caps[a]);
          return c != 0 ? c : a.compareTo(b);
        });
      final use = <int>[];
      var got = 0;
      for (final v in byCap) {
        if (got >= riders.length) break;
        use.add(v);
        got += caps[v];
      }
      use.sort();
      final idx = assignVehicles(
        ids: [for (final i in riders) ids[i]],
        addresses: [for (final i in riders) i < addresses.length ? addresses[i] : ''],
        latLngs: [for (final i in riders) i < latLngs.length ? latLngs[i] : null],
        facilityLat: facilityLat,
        facilityLng: facilityLng,
        capacities: [for (final v in use) caps[v]],
      );
      // 便の番号は出発の順（1 便、2 便…）。同じ便に同じ車は 1 回だけ
      final tripNo = departures.length + 1;
      final dep = <int>[];
      for (var k = 0; k < use.length; k++) {
        if (idx[k].isEmpty) continue;
        final v = use[k];
        final kids = [for (final j in idx[k]) riders[j]];
        // 車が出る時刻: 便の候補の時刻と、乗る児童のいちばん早い時刻の遅いほう。
        // 次の便に出られるのは、そこから戻るまでの時間がたってから
        final out = math.max(t, kids.map(timeOf).reduce(math.min));
        tripsUsed[v]++;
        nextFree[v] = out + turnaroundMinutes;
        dep.add(routes.length);
        routes.add(PlannedTrip(v, tripNo, out, kids));
      }
      departures.add((t, dep));
      if (rest.isNotEmpty) {
        final nf = nextDeparture();
        if (nf == null) {
          notRiding.addAll(rest);
        } else {
          pushTo(nf, rest);
        }
      }
    }

    // ── 4. 時刻の無い児童: 空きのある便の車へ ──
    if (untimed.isNotEmpty) {
      // 一度も出ない車は、最初の便（便が無ければ時刻なしの 1 便）に空の車として足す
      final firstDep = departures.isEmpty ? null : departures.first;
      final idle = [for (var v = 0; v < vc; v++) if (tripsUsed[v] == 0) v];
      final idleRoutes = <int>[];
      for (final v in idle) {
        idleRoutes.add(routes.length);
        routes.add(PlannedTrip(v, 1, firstDep?.$1, []));
      }
      final deps = [
        if (firstDep != null) (firstDep.$1, [...firstDep.$2, ...idleRoutes]) else (null, idleRoutes),
        ...departures.skip(1),
      ];
      var waiting = placeGroups(ids: ids, addresses: addresses, latLngs: latLngs, only: untimed)
        ..sort((a, b) {
          final c = b.length.compareTo(a.length);
          return c != 0 ? c : ids[a.first].compareTo(ids[b.first]);
        });
      for (final (_, rs) in deps) {
        if (waiting.isEmpty) break;
        final free = [for (final r in rs) caps[routes[r].vehicle] - routes[r].members.length];
        var room = free.fold(0, (s, f) => s + (f > 0 ? f : 0));
        final take = <int>[], later = <List<int>>[];
        for (final g in waiting) {
          if (g.length <= room) {
            take.addAll(g);
            room -= g.length;
          } else {
            later.add(g);
          }
        }
        waiting = later;
        if (take.isEmpty) continue;
        final idx = assignVehicles(
          ids: [for (final i in take) ids[i]],
          addresses: [for (final i in take) i < addresses.length ? addresses[i] : ''],
          latLngs: [for (final i in take) i < latLngs.length ? latLngs[i] : null],
          facilityLat: facilityLat,
          facilityLng: facilityLng,
          capacities: [for (final f in free) f < 0 ? 0 : f],
        );
        for (var k = 0; k < rs.length; k++) {
          routes[rs[k]].members.addAll([for (final j in idx[k]) take[j]]);
        }
      }
      for (final g in waiting) {
        notRiding.addAll(g);
      }
    }
    notRiding.sort((a, b) => ids[a].compareTo(ids[b]));
    untimed.sort((a, b) => ids[a].compareTo(ids[b]));
    longWait.sort((a, b) => ids[a].compareTo(ids[b]));
    return TripPlan(routes, notRiding, untimed, longWait);
  }

  /// 人数を定員の比で分ける（端数は大きい順。合計は [total]）
  static List<int> _proportional(int total, List<int> caps) {
    final sum = caps.fold(0, (s, c) => s + c);
    final vc = caps.length;
    if (sum == 0) {
      return [for (var v = 0; v < vc; v++) total ~/ vc + (v < total % vc ? 1 : 0)];
    }
    final exact = [for (final c in caps) total * c / sum];
    final sizes = [for (final e in exact) e.floor()];
    var rest = total - sizes.fold(0, (s, x) => s + x);
    final byRem = List<int>.generate(vc, (v) => v)
      ..sort((a, b) {
        final c = (exact[b] - sizes[b]).compareTo(exact[a] - sizes[a]);
        return c != 0 ? c : a.compareTo(b);
      });
    for (final v in byRem) {
      if (rest == 0) break;
      sizes[v]++;
      rest--;
    }
    return sizes;
  }

  /// 方角の順に並べた組を、車ごとの区切り（人数の累計）に分ける。
  /// 区切りは組の切れ目に寄せる（定員を超えない範囲で、近いほう）。
  /// 寄せられないときだけ組の中で区切る
  static ({List<int> bounds, int splits}) _cut(
      List<_Unit> seq, List<int> sizes, List<int> caps) {
    final vc = caps.length;
    final total = seq.fold(0, (s, u) => s + u.members.length);
    final edges = <int>[0];
    for (final u in seq) {
      edges.add(edges.last + u.members.length);
    }
    final sumCap = caps.fold(0, (s, c) => s + c);
    final short = total > sumCap; // 車が足りない（定員は見ない）
    final bounds = <int>[];
    var prev = 0;
    var target = 0;
    for (var v = 0; v < vc; v++) {
      target += sizes[v];
      if (v == vc - 1) {
        bounds.add(total);
        break;
      }
      var capRest = 0;
      for (var w = v + 1; w < vc; w++) {
        capRest += caps[w];
      }
      final lo = short ? prev : math.max(prev, total - capRest);
      final hi = short ? total : math.min(total, prev + caps[v]);
      bool ok(int p) => p >= prev && p >= lo && p <= hi;
      // target をはさむ組の切れ目
      var below = 0, above = total;
      for (final e in edges) {
        if (e <= target) below = e;
        if (e >= target) {
          above = e;
          break;
        }
      }
      final cands = [below, above].where(ok).toList()
        ..sort((a, b) {
          final c = (a - target).abs().compareTo((b - target).abs());
          return c != 0 ? c : b.compareTo(a);
        });
      int pos;
      if (cands.isNotEmpty) {
        pos = cands.first;
      } else {
        // 近くの切れ目では定員を超える → 定員の範囲で組の中で区切る
        // （ほかの切れ目に入るものがあれば、そちらを使う）
        final anyEdge = edges.where(ok).toList()
          ..sort((a, b) {
            final c = (a - target).abs().compareTo((b - target).abs());
            return c != 0 ? c : b.compareTo(a);
          });
        pos = anyEdge.isNotEmpty
            ? anyEdge.first
            : (lo <= hi ? target.clamp(lo, hi) : math.max(prev, target));
      }
      bounds.add(pos);
      prev = pos;
    }
    // 車をまたいだ組の数
    var splits = 0;
    for (var k = 0; k < seq.length; k++) {
      final a = edges[k], b = edges[k + 1];
      if (bounds.any((p) => p > a && p < b)) splits++;
    }
    return (bounds: bounds, splits: splits);
  }
}

// ── 例外クラス ────────────────────────────────────────────────────

/// Directions API 失敗時に Haversine フォールバックを適用したことを
/// 呼び出し元（TransportScreen）に通知するための例外。
///
/// catch して SnackBar で「概算表示中」を案内する用途に使う。
/// アプリはクラッシュしない（フォールバック値は設定済み）。
class DirectionsFallbackException implements Exception {
  final String message;
  final Object? cause;

  const DirectionsFallbackException(this.message, {this.cause});

  @override
  String toString() =>
      'DirectionsFallbackException: $message'
      '${cause != null ? '\n  cause: $cause' : ''}';
}

/// 購読中の 1 日分
class _DateState {
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? sub;
  final Completer<void> _ready = Completer<void>();
  Future<void> get ready => _ready.future;
  bool get isReady => _ready.isCompleted;

  void complete() {
    if (!_ready.isCompleted) _ready.complete();
  }

  Future<void> cancel() async {
    await sub?.cancel();
    complete();
  }
}

/// 振り分けの組（同じお迎え先の児童）
class _Unit {
  final List<int> members;
  final double angle;
  final double dist;
  final String key;
  _Unit(this.members, this.angle, this.dist, this.key);
}

class _Cut {
  final List<int> bounds;
  final int splits;
  final double gap;
  final int start;
  final List<_Unit> seq;
  _Cut(this.bounds, this.splits, this.gap, this.start, this.seq);
}

class _TripCand {
  final int start;
  final List<int> members;
  _TripCand(this.start, this.members);
}

/// 便の振り分けの 1 台分（車の番号・便の番号・車が出る時刻（分。時刻の無い便は null）・児童の番号）
class PlannedTrip {
  final int vehicle;
  final int trip;
  final int? departure;
  final List<int> members;
  PlannedTrip(this.vehicle, this.trip, this.departure, this.members);
}

/// 便の振り分けの結果
class TripPlan {
  /// 車 × 便（便の番号は出発の順。時刻の無い児童のために、出ない車を 1 便に足すことがある）
  final List<PlannedTrip> routes;

  /// どの便にも乗れなかった児童
  final List<int> notRiding;

  /// 時刻の無い児童（便の候補に入れず、空きのある便の車に入れた。乗れなければ [notRiding] にも入る）
  final List<int> untimed;

  /// 回した先で待ち時間が長すぎるので乗せなかった児童（[notRiding] にも入る。2026-12-04）
  final List<int> longWait;

  TripPlan(this.routes, this.notRiding, this.untimed, [this.longWait = const []]);
}
