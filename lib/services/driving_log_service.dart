import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:uuid/uuid.dart';

import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/driving_log.dart';
import '../models/transport_plan.dart';
import 'transport_plan_service.dart';

/// 帰社のときに、計画の児童を外した理由
enum RiderOffReason {
  cancelled('お休み'),
  confirmCancelled('当日の中止'),
  absent('欠席'),
  noPickup('お迎えなし');

  const RiderOffReason(this.label);
  final String label;
}

/// 帰社の画面に並べる児童の 1 行（最初にチェックを付けるか・外した理由）
class RiderDraft {
  final LogRider rider;
  final bool checked;
  final RiderOffReason? off;

  const RiderDraft(this.rider, {required this.checked, this.off});
}

/// 運転日誌の読み書き（facilities/{facilityId}/drivingLogs・vehicleOdometers）。
///
/// - 画面が開いている日・月だけを購読する（月の一覧は日付の範囲で読むだけ。車で絞るのは画面の中）。
/// - 書き込みは「端末内へ反映 → 送信は待たない」（電波の悪い場所でも止まらない。戻ったときに届く）。
///   トランザクションは使わない（電波が無いと失敗するため）。複数の文書はまとめての書き込みで一緒に送る。
/// - 時刻は押したときの端末の時刻（[now]）。
class DrivingLogService {
  DrivingLogService._();
  static final DrivingLogService instance = DrivingLogService._();

  /// 押したときの時刻（テストで差し替える）
  DateTime Function() now = DateTime.now;

  CollectionReference<Map<String, dynamic>> get _col =>
      FacilityContext.instance.col(FsPaths.drivingLogs);

  CollectionReference<Map<String, dynamic>> get _odo =>
      FacilityContext.instance.col(FsPaths.vehicleOdometers);

  CollectionReference<Map<String, dynamic>> editsOf(String logId) =>
      _col.doc(logId).collection(FsPaths.drivingLogEdits);

  static String dateKeyOf(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static List<DrivingLog> _read(QuerySnapshot<Map<String, dynamic>> snap) => [
        for (final d in snap.docs)
          DrivingLog.fromFirestore(d.id, d.data(),
              pending: d.metadata.hasPendingWrites)
      ];

  /// その日の運行を購読する（まだ送れていない印のため、端末の中の変化も届ける）
  Stream<List<DrivingLog>> watchDay(String dateKey) => _col
      .where(DrivingLog.fDate, isEqualTo: dateKey)
      .snapshots(includeMetadataChanges: true)
      .map(_read);

  /// その月の運行を購読する（日付の範囲だけ。自動で作られる索引で足りる）
  Stream<List<DrivingLog>> watchMonth(int year, int month) {
    final first = dateKeyOf(DateTime(year, month, 1));
    final last = dateKeyOf(DateTime(year, month + 1, 0));
    return _col
        .where(DrivingLog.fDate, isGreaterThanOrEqualTo: first)
        .where(DrivingLog.fDate, isLessThanOrEqualTo: last)
        .snapshots(includeMetadataChanges: true)
        .map((s) => sortForMonth(_read(s)));
  }

  /// 車ごとの前回のメーターの数字を購読する
  Stream<Map<int, VehicleOdometer>> watchOdometers() =>
      _odo.snapshots().map((snap) => {
            for (final d in snap.docs)
              if (VehicleOdometer.fromFirestore(d.data()) case final o?)
                o.vehicleIndex: o
          });

  /// 月の一覧の並び: 日付 → 出発の時刻（出発の無い行は後ろ）→ 車
  static List<DrivingLog> sortForMonth(List<DrivingLog> logs) => logs
    ..sort((a, b) {
      final d = a.dateKey.compareTo(b.dateKey);
      if (d != 0) return d;
      final ta = a.departedAt, tb = b.departedAt;
      if (ta != null && tb != null && ta != tb) return ta.compareTo(tb);
      if (ta == null && tb != null) return 1;
      if (ta != null && tb == null) return -1;
      return a.vehicleIndex.compareTo(b.vehicleIndex);
    });

  /// 車ごとの月のキロ数の合計（取り消し・キロ数の無い行は入れない）。車の番号の順
  static List<({int vehicleIndex, String name, int km, int count})> monthTotals(
      Iterable<DrivingLog> logs) {
    final m = <int, ({String name, int km, int count})>{};
    for (final l in logs) {
      if (l.voided || l.km == null) continue;
      final cur = m[l.vehicleIndex];
      m[l.vehicleIndex] = (
        name: cur?.name ?? l.vehicleName,
        km: (cur?.km ?? 0) + l.km!,
        count: (cur?.count ?? 0) + 1,
      );
    }
    final keys = m.keys.toList()..sort();
    return [
      for (final k in keys)
        (vehicleIndex: k, name: m[k]!.name, km: m[k]!.km, count: m[k]!.count)
    ];
  }

  // ── 計画からの運行 ───────────────────────────────────────

  /// ルートの運行の、まだ保存していない形（出発を押すまでは保存先に作らない）
  static DrivingLog planLogOf(TransportVehicleRoute r, {String? vehicleName}) =>
      DrivingLog(
        id: TransportPlanService.docIdOf(r.dateKey, r.vehicleIndex, r.transportType,
            trip: r.trip),
        dateKey: r.dateKey,
        kind: r.transportType == TransportType.pickup
            ? DrivingKind.pickup
            : DrivingKind.dropoff,
        vehicleIndex: r.vehicleIndex,
        vehicleName: (vehicleName ?? '').trim().isNotEmpty
            ? vehicleName!.trim()
            : r.vehicleName,
        trip: r.trip,
        routeId: r.id,
        planned: plannedOf(r),
      );

  /// ルートの児童（停留所の順）
  static List<LogRider> plannedOf(TransportVehicleRoute r) {
    final stops = [...r.stops]..sort((a, b) => a.orderIndex.compareTo(b.orderIndex));
    final seen = <String>{};
    return [
      for (final s in stops)
        if (s.customerId.isNotEmpty && seen.add(s.customerId))
          LogRider(customerId: s.customerId, name: s.customerName)
    ];
  }

  /// 帰社の画面の下書き（案B）: 計画の児童から、お休み・当日の中止・欠席・お迎えなし（迎えだけ）を
  /// 外す。外した児童もチェックを外した形で並べる（帰社のときに付け直せる）
  static List<RiderDraft> draftRiders(
    List<LogRider> planned, {
    required DrivingKind kind,
    Set<String> cancelled = const {},
    Set<String> confirmCancelled = const {},
    Set<String> absent = const {},
    Set<String> noPickup = const {},
  }) {
    RiderOffReason? offOf(String id) {
      if (cancelled.contains(id)) return RiderOffReason.cancelled;
      if (confirmCancelled.contains(id)) return RiderOffReason.confirmCancelled;
      if (absent.contains(id)) return RiderOffReason.absent;
      if (kind == DrivingKind.pickup && noPickup.contains(id)) {
        return RiderOffReason.noPickup;
      }
      return null;
    }

    return [
      for (final r in planned)
        if (offOf(r.customerId) case final off)
          RiderDraft(r, checked: off == null, off: off)
    ];
  }

  // ── 書き込み ────────────────────────────────────────────

  Map<String, dynamic> _fields(DrivingLog log, AuditStamp s, {required bool create}) =>
      {...log.toFirestoreData(), ...(create ? s.toCreateFields() : s.toFields())};

  /// 出発（時刻と運転した人＝押した担当者）。[exists] は保存先に既にあるか
  Future<DrivingLog> depart(DrivingLog log, {required bool exists, AuditStamp? stamp}) async {
    final s = stamp ?? await StaffSession.instance.requireStamp();
    final next = log.copyWith(
      departedAt: now(),
      driverStaffId: s.staffId,
      driverName: s.staffName,
    );
    if (FacilityContext.instance.isAttached) {
      DataErrors.send(
        _col.doc(log.id).set(_fields(next, s, create: !exists), SetOptions(merge: true)),
        what: '運転日誌の出発（${log.title}）',
      );
    }
    return next;
  }

  /// 計画に無い運行を始める（作ると同時に出発）
  Future<DrivingLog> startManual({
    required String dateKey,
    required DrivingKind kind,
    required int vehicleIndex,
    required String vehicleName,
    required List<LogRider> riders,
    AuditStamp? stamp,
  }) async {
    final s = stamp ?? await StaffSession.instance.requireStamp();
    final rnd = const Uuid().v4().replaceAll('-', '').substring(0, 16);
    final log = DrivingLog(
      id: DrivingLog.manualIdOf(dateKey, rnd),
      dateKey: dateKey,
      kind: kind,
      vehicleIndex: vehicleIndex,
      vehicleName: vehicleName,
      source: DrivingLog.sourceManual,
      planned: riders,
    );
    return depart(log, exists: false, stamp: s);
  }

  /// 帰社（メーターの数字・乗った児童を確定）。その車の前回の数字も同じ書き込みで更新する
  Future<DrivingLog> finish(
    DrivingLog log, {
    required int odometer,
    required int? prevOdometer,
    required List<LogRider> riders,
    String? note,
    AuditStamp? stamp,
  }) async {
    final s = stamp ?? await StaffSession.instance.requireStamp();
    final t = now();
    final next = log.copyWith(
      returnedAt: t,
      odometer: odometer,
      prevOdometer: prevOdometer,
      riders: riders,
      note: note,
    );
    if (FacilityContext.instance.isAttached) {
      final b = FacilityContext.instance.db.batch();
      b.set(_col.doc(log.id), _fields(next, s, create: false), SetOptions(merge: true));
      b.set(
        _odo.doc(VehicleOdometer.docIdOf(log.vehicleIndex)),
        {
          ...VehicleOdometer(
                  vehicleIndex: log.vehicleIndex,
                  vehicleName: log.vehicleName,
                  odometer: odometer,
                  at: t,
                  logId: log.id)
              .toFirestoreData(),
          ...s.toFields(),
        },
        SetOptions(merge: true),
      );
      DataErrors.send(b.commit(), what: '運転日誌の帰社（${log.title}）');
    }
    return next;
  }

  /// 行を直す（取り消し・出発の取り消しも）。直しの記録と一緒に書く。
  /// その車の前回の数字がこの行のものなら、それも合わせる。違いが無ければ何もしない（null）
  Future<DrivingLog?> edit(
    DrivingLog before,
    DrivingLog after, {
    String reason = '',
    VehicleOdometer? currentOdometer,
    AuditStamp? stamp,
  }) async {
    final changes = before.changesTo(after);
    if (changes.isEmpty) return null;
    final s = stamp ?? await StaffSession.instance.requireStamp();
    final editRef = FacilityContext.instance.isAttached ? editsOf(before.id).doc() : null;
    final editId = editRef?.id ?? const Uuid().v4();
    final next = after.copyWith(editCount: before.editCount + 1, lastEditId: editId);
    if (editRef == null) return next;
    final b = FacilityContext.instance.db.batch();
    b.set(_col.doc(before.id), _fields(next, s, create: false), SetOptions(merge: true));
    b.set(editRef, {
      ...DrivingLogEdit(
        id: editId,
        logId: before.id,
        changes: changes.take(DrivingLogEdit.maxChanges).toList(),
        reason: reason.trim().length > DrivingLogEdit.maxReason
            ? reason.trim().substring(0, DrivingLogEdit.maxReason)
            : reason.trim(),
      ).toFirestoreData(),
      ...s.toCreateFields(),
    });
    final odo = odometerAfterEdit(next, currentOdometer);
    if (odo != null) {
      b.set(_odo.doc(VehicleOdometer.docIdOf(next.vehicleIndex)),
          {...odo.toFirestoreData(), ...s.toFields()}, SetOptions(merge: true));
    }
    DataErrors.send(b.commit(), what: '運転日誌の直し（${before.title}）');
    return next;
  }

  /// 直したあと、その車の前回の数字をどうするか（変えないなら null）。
  /// 前回の数字がこの行のものなら: 取り消し → この行の前回の数字に戻す。メーターを直した → 合わせる
  static VehicleOdometer? odometerAfterEdit(DrivingLog next, VehicleOdometer? cur) {
    if (cur == null || cur.logId != next.id) return null;
    if (next.voided || next.returnedAt == null) {
      final p = next.prevOdometer;
      if (p == null) return null;
      return VehicleOdometer(
          vehicleIndex: cur.vehicleIndex,
          vehicleName: cur.vehicleName,
          odometer: p,
          at: cur.at,
          logId: null);
    }
    final o = next.odometer;
    if (o == null || o == cur.odometer) return null;
    return VehicleOdometer(
        vehicleIndex: cur.vehicleIndex,
        vehicleName: cur.vehicleName,
        odometer: o,
        at: cur.at,
        logId: cur.logId);
  }

  /// 出発の押し間違いを取り消す（計画からの運行は出発前に戻す。手で始めた運行は取り消しの印）
  Future<DrivingLog?> undoDepart(DrivingLog log, {AuditStamp? stamp}) {
    final after = log.isManual
        ? log.copyWith(voided: true)
        : log.copyWith(departedAt: null, driverStaffId: null, driverName: '');
    return edit(log, after, reason: '出発の押し間違い', stamp: stamp);
  }

  /// 直しの記録（新しい順）
  Future<List<DrivingLogEdit>> loadEdits(String logId) async {
    final snap = await editsOf(logId).get();
    final list = [
      for (final d in snap.docs) DrivingLogEdit.fromFirestore(d.id, d.data())
    ];
    list.sort((a, b) {
      final ta = a.at, tb = b.at;
      if (ta == null || tb == null) return 0;
      return tb.compareTo(ta);
    });
    return list;
  }
}
