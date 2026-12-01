import 'dart:async';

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
import '../utils/geo_util.dart';
import 'google_maps_service.dart';
import 'maps_js_service.dart';
import 'settings_service.dart';

/// 送迎計画サービス
///
/// 保存先: Firestore `facilities/{facilityId}/transportRoutes/{date}_{pickup|dropoff}_{vehicleIndex}`
/// （日 × お迎え/お送り × 車両 = 1 ドキュメント。停留所の並びはルートの中に持つ）。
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

  static String docIdOf(String dateKey, int vehicleIndex, TransportType type) {
    final typeStr = type == TransportType.pickup ? 'pickup' : 'dropoff';
    return '${dateKey}_${typeStr}_$vehicleIndex';
  }

  /// 指定日の全ルートを取得（読み込み済みの日だけ。必要なら先に [ensureDate]）
  List<TransportVehicleRoute> getRoutesByDate(String dateKey) {
    return _cache.values
        .where((r) => r.dateKey == dateKey)
        .toList()
      ..sort((a, b) {
        final typeComp = a.transportType.index.compareTo(b.transportType.index);
        if (typeComp != 0) return typeComp;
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
    final id = docIdOf(route.dateKey, route.vehicleIndex, route.transportType);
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

  /// ルートを削除
  Future<void> deleteRoute(
      String dateKey, int vehicleIndex, TransportType type) async {
    await StaffSession.instance.requireStamp();
    final id = docIdOf(dateKey, vehicleIndex, type);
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
  Future<List<TransportVehicleRoute>> autoGroupCustomers({
    required String dateKey,
    required List<Customer> customers,
    required TransportType type,
    String? apiKey,
    Map<String, PickupChoice>? pickupChoices,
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

    // クラスタリング（Haversine 距離ベース）
    final clusters = _clusterCustomers(
      customers,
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

  // ── クラスタリング ────────────────────────────────────────────

  /// k-means 的な単純クラスタリング（Haversine距離）
  List<List<Customer>> _clusterCustomers(
    List<Customer> customers,
    List<({double lat, double lng})?> latLngs,
    double facilityLat,
    double facilityLng,
    int vehicleCount,
    List<int> capacities,
  ) {
    final clusters = List.generate(vehicleCount, (_) => <Customer>[]);

    // LatLng がある顧客とない顧客を分ける
    final withGeo = <int>[]; // インデックス
    final withoutGeo = <int>[];
    for (int i = 0; i < customers.length; i++) {
      if (i < latLngs.length && latLngs[i] != null) {
        withGeo.add(i);
      } else {
        withoutGeo.add(i);
      }
    }

    // 事業所を中心に最もバランスよく割り当て（角度ベースのセクター分割）
    if (withGeo.isNotEmpty) {
      // 各顧客の事業所からの角度を計算
      final angles = withGeo.map((i) {
        final ll = latLngs[i]!;
        return _mathAtan2(
          ll.lng - facilityLng,
          ll.lat - facilityLat,
        );
      }).toList();

      // 角度でソート
      final sortedIndices = List<int>.generate(withGeo.length, (i) => i)
        ..sort((a, b) => angles[a].compareTo(angles[b]));

      // 均等に車両に割り当て
      for (int si = 0; si < sortedIndices.length; si++) {
        final customerIdx = withGeo[sortedIndices[si]];
        final vehicleIdx = si % vehicleCount;
        // 定員チェック
        int targetVehicle = vehicleIdx;
        for (int v = 0; v < vehicleCount; v++) {
          final candidate = (vehicleIdx + v) % vehicleCount;
          final cap = candidate < capacities.length ? capacities[candidate] : 5;
          if (clusters[candidate].length < cap) {
            targetVehicle = candidate;
            break;
          }
        }
        clusters[targetVehicle].add(customers[customerIdx]);
      }
    }

    // LatLng なし顧客は余裕のある車両に均等配置
    for (final i in withoutGeo) {
      int targetVehicle = 0;
      int minCount = clusters[0].length;
      for (int v = 1; v < vehicleCount; v++) {
        if (clusters[v].length < minCount) {
          minCount = clusters[v].length;
          targetVehicle = v;
        }
      }
      clusters[targetVehicle].add(customers[i]);
    }

    return clusters;
  }

  static double _mathAtan2(double y, double x) {
    return _atan2(y, x);
  }

  static double _atan2(double y, double x) {
    const pi = 3.14159265358979;
    if (x > 0) return _atan(y / x);
    if (x < 0 && y >= 0) return _atan(y / x) + pi;
    if (x < 0 && y < 0) return _atan(y / x) - pi;
    if (x == 0 && y > 0) return pi / 2;
    if (x == 0 && y < 0) return -pi / 2;
    return 0;
  }

  static double _atan(double x) {
    // 近似 arctan
    const pi = 3.14159265358979;
    if (x.abs() > 1) {
      return (x > 0 ? 1 : -1) * pi / 2 - _atan(1 / x);
    }
    return x - x * x * x / 3 + x * x * x * x * x / 5;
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
