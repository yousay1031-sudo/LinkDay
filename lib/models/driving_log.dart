import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;

import '../data/audit.dart';
import '../data/fs_values.dart';

/// 運転日誌の運行の種類（迎え・送り）
enum DrivingKind {
  pickup,
  dropoff;

  String get label => this == DrivingKind.pickup ? '迎え' : '送り';

  static DrivingKind parse(Object? v) =>
      v == DrivingKind.dropoff.name ? DrivingKind.dropoff : DrivingKind.pickup;
}

/// 運行の今の状態
enum DrivingState { notStarted, running, returned, voided }

/// 乗った（乗る）児童の 1 人。名前を写して残す（あとで改名・在籍終了しても当時の名前が出る）
class LogRider {
  final String customerId;
  final String name;

  const LogRider({required this.customerId, required this.name});

  Map<String, dynamic> toMap() => {'customerId': customerId, 'name': name};

  static LogRider? fromMap(Object? v) {
    if (v is! Map) return null;
    final id = v['customerId'];
    final name = v['name'];
    if (id is! String || id.isEmpty || name is! String) return null;
    return LogRider(customerId: id, name: name);
  }

  static List<LogRider> listOf(Object? v) => v is List
      ? [
          for (final e in v)
            if (LogRider.fromMap(e) case final r?) r
        ]
      : const [];

  @override
  bool operator ==(Object other) =>
      other is LogRider && other.customerId == customerId && other.name == name;

  @override
  int get hashCode => Object.hash(customerId, name);
}

/// メーターの数字の気をつける点
enum OdometerIssue { none, smaller, tooLarge }

/// 運転日誌の 1 行（車の 1 回の運行）。
///
/// facilities/{facilityId}/drivingLogs/{ID}
/// - 送迎計画のルートからの運行: ID はルートと同じ（{日付}_{pickup|dropoff}_{車}、2 便からは _t{便}）。
///   ルートを組み直しても、日誌は別の保存先なので消えない。
/// - 計画に無い運行（手で始めた送り・ルートを組まずに出たお迎え）: {日付}_manual_{ランダム}
///
/// 時刻は押したときの端末の時刻（電波の悪い場所で押しても、送れた時刻にならないように）。
/// 削除はしない（間違えて作った行は取り消しの印）。帰社のあとの直しは、直しの記録
/// （drivingLogs/{ID}/edits）と一緒に書く（ルールで確かめる）。
class DrivingLog {
  final String id;
  final String dateKey;
  final DrivingKind kind;
  final int vehicleIndex;

  /// 設定の車の名前の写し
  final String vehicleName;
  final int trip;

  /// 'plan'（送迎計画のルートから）| 'manual'（計画に無い運行）
  final String source;

  /// 元のルートの routeId（組み直しを見分ける。手で始めた運行は null）
  final String? routeId;

  final String? driverStaffId;
  final String driverName;
  final DateTime? departedAt;
  final DateTime? returnedAt;

  /// 帰社のときのメーターの数字
  final int? odometer;

  /// 入れたときの前回の数字（その車の前の運行の数字。最初の 1 回は手で入れた数字）
  final int? prevOdometer;

  /// 乗った児童（帰社のときに確定）
  final List<LogRider> riders;

  /// 計画の児童（ルートの児童。手で始めた運行は出発のときに選んだ児童）
  final List<LogRider> planned;
  final String note;

  /// 取り消しの印（印刷・合計に入れない）
  final bool voided;

  /// 直しの記録の数と、最後の直しの記録
  final int editCount;
  final String? lastEditId;

  final DateTime? createdAt;
  final DateTime? updatedAt;
  final String? updatedByStaffName;

  /// まだ送れていない（端末の中だけにある）
  final bool pending;

  const DrivingLog({
    required this.id,
    required this.dateKey,
    required this.kind,
    required this.vehicleIndex,
    required this.vehicleName,
    this.trip = 1,
    this.source = sourcePlan,
    this.routeId,
    this.driverStaffId,
    this.driverName = '',
    this.departedAt,
    this.returnedAt,
    this.odometer,
    this.prevOdometer,
    this.riders = const [],
    this.planned = const [],
    this.note = '',
    this.voided = false,
    this.editCount = 0,
    this.lastEditId,
    this.createdAt,
    this.updatedAt,
    this.updatedByStaffName,
    this.pending = false,
  });

  static const String sourcePlan = 'plan';
  static const String sourceManual = 'manual';

  /// ルールと同じ上限
  static const int maxRiders = 30;
  static const int maxNote = 500;
  static const int maxOdometer = 9999999;

  bool get isManual => source == sourceManual;

  DrivingState get state {
    if (voided) return DrivingState.voided;
    if (departedAt == null) return DrivingState.notStarted;
    if (returnedAt == null) return DrivingState.running;
    return DrivingState.returned;
  }

  /// 走ったキロ数（今回 − 前回。どちらかが無ければ null）
  int? get km {
    final o = odometer, p = prevOdometer;
    if (o == null || p == null) return null;
    return o - p;
  }

  /// 乗った児童が計画と違うか（帰社したあとだけ）
  bool get differsFromPlan {
    if (returnedAt == null) return false;
    final a = {for (final r in riders) r.customerId};
    final b = {for (final r in planned) r.customerId};
    return a.length != b.length || !a.containsAll(b);
  }

  DateTime get date => dateOnlyFromString(dateKey)!;

  /// 「車両A　迎え」「車両A　迎え 2便」
  String get title =>
      '$vehicleName　${kind.label}${trip > 1 ? ' $trip便' : ''}';

  static String hm(DateTime? t) => t == null
      ? ''
      : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// 12345 → 「12,345」
  static String num3(int? v) {
    if (v == null) return '';
    final s = v.abs().toString();
    final b = StringBuffer(v < 0 ? '-' : '');
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
      b.write(s[i]);
    }
    return b.toString();
  }

  /// メーターの数字を確かめる（前回より小さい・差が [jumpKm] を超える）
  static OdometerIssue check(int? prev, int value, int jumpKm) {
    if (prev == null) return OdometerIssue.none;
    if (value < prev) return OdometerIssue.smaller;
    if (value - prev > jumpKm) return OdometerIssue.tooLarge;
    return OdometerIssue.none;
  }

  /// 手で始めた運行の文書 ID
  static String manualIdOf(String dateKey, String random) =>
      '${dateKey}_manual_$random';

  // ── 保存の項目 ────────────────────────────────────────────
  static const String fDate = 'date';

  Map<String, dynamic> toFirestoreData() => {
        fDate: dateKey,
        'kind': kind.name,
        'vehicleIndex': vehicleIndex,
        'vehicleName': vehicleName,
        'trip': trip,
        'source': source,
        'routeId': routeId,
        'driverStaffId': driverStaffId,
        'driverName': driverName,
        'departedAt': departedAt == null ? null : Timestamp.fromDate(departedAt!),
        'returnedAt': returnedAt == null ? null : Timestamp.fromDate(returnedAt!),
        'odometer': odometer,
        'prevOdometer': prevOdometer,
        'riders': [for (final r in riders) r.toMap()],
        'planned': [for (final r in planned) r.toMap()],
        'note': note,
        'voided': voided,
        'editCount': editCount,
        'lastEditId': lastEditId,
      };

  factory DrivingLog.fromFirestore(String id, Map<String, dynamic> d,
          {bool pending = false}) =>
      DrivingLog(
        id: id,
        dateKey: readString(d[fDate]) ?? '',
        kind: DrivingKind.parse(d['kind']),
        vehicleIndex: readInt(d['vehicleIndex'], 0),
        vehicleName: readString(d['vehicleName']) ?? '',
        trip: readInt(d['trip'], 1) < 1 ? 1 : readInt(d['trip'], 1),
        source: d['source'] == sourceManual ? sourceManual : sourcePlan,
        routeId: readString(d['routeId']),
        driverStaffId: readString(d['driverStaffId']),
        driverName: readString(d['driverName']) ?? '',
        departedAt: readTimestamp(d['departedAt']),
        returnedAt: readTimestamp(d['returnedAt']),
        odometer: d['odometer'] is num ? (d['odometer'] as num).toInt() : null,
        prevOdometer:
            d['prevOdometer'] is num ? (d['prevOdometer'] as num).toInt() : null,
        riders: LogRider.listOf(d['riders']),
        planned: LogRider.listOf(d['planned']),
        note: readString(d['note']) ?? '',
        voided: d['voided'] == true,
        editCount: readInt(d['editCount'], 0),
        lastEditId: readString(d['lastEditId']),
        createdAt: readTimestamp(d[AuditStamp.fCreatedAt]),
        updatedAt: readTimestamp(d[AuditStamp.fUpdatedAt]),
        updatedByStaffName: readString(d[AuditStamp.fUpdatedByStaffName]),
        pending: pending,
      );

  static const Object _keep = Object();

  /// 値を変えた写し（null にしたい項目も渡せるよう、省略は [_keep]）
  DrivingLog copyWith({
    Object? driverStaffId = _keep,
    String? driverName,
    Object? departedAt = _keep,
    Object? returnedAt = _keep,
    Object? odometer = _keep,
    Object? prevOdometer = _keep,
    List<LogRider>? riders,
    List<LogRider>? planned,
    String? note,
    bool? voided,
    int? editCount,
    Object? lastEditId = _keep,
    String? vehicleName,
  }) =>
      DrivingLog(
        id: id,
        dateKey: dateKey,
        kind: kind,
        vehicleIndex: vehicleIndex,
        vehicleName: vehicleName ?? this.vehicleName,
        trip: trip,
        source: source,
        routeId: routeId,
        driverStaffId: identical(driverStaffId, _keep)
            ? this.driverStaffId
            : driverStaffId as String?,
        driverName: driverName ?? this.driverName,
        departedAt: identical(departedAt, _keep)
            ? this.departedAt
            : departedAt as DateTime?,
        returnedAt: identical(returnedAt, _keep)
            ? this.returnedAt
            : returnedAt as DateTime?,
        odometer: identical(odometer, _keep) ? this.odometer : odometer as int?,
        prevOdometer: identical(prevOdometer, _keep)
            ? this.prevOdometer
            : prevOdometer as int?,
        riders: riders ?? this.riders,
        planned: planned ?? this.planned,
        note: note ?? this.note,
        voided: voided ?? this.voided,
        editCount: editCount ?? this.editCount,
        lastEditId:
            identical(lastEditId, _keep) ? this.lastEditId : lastEditId as String?,
        createdAt: createdAt,
        updatedAt: updatedAt,
        updatedByStaffName: updatedByStaffName,
        pending: pending,
      );

  // ── 直しの記録に残す項目 ──────────────────────────────────

  /// 直せる項目と、直しの記録に出す名前
  static const Map<String, String> editableLabels = {
    'driverName': '運転した人',
    'departedAt': '出発',
    'returnedAt': '帰社',
    'odometer': 'メーター',
    'prevOdometer': '前回の数字',
    'riders': '乗った児童',
    'note': '備考',
    'voided': '取り消し',
  };

  /// 直しの記録に出す値（文字）
  String displayOf(String field) => switch (field) {
        'driverName' => driverName,
        'departedAt' => hm(departedAt),
        'returnedAt' => hm(returnedAt),
        'odometer' => num3(odometer),
        'prevOdometer' => num3(prevOdometer),
        'riders' => riders.map((r) => r.name).join('、'),
        'note' => note,
        'voided' => voided ? '取り消し' : '取り消しなし',
        _ => '',
      };

  /// [after] との違い（直しの記録の中身）
  List<LogChange> changesTo(DrivingLog after) {
    final out = <LogChange>[];
    for (final f in editableLabels.keys) {
      final same = switch (f) {
        'driverName' =>
          driverName == after.driverName && driverStaffId == after.driverStaffId,
        'departedAt' => departedAt == after.departedAt,
        'returnedAt' => returnedAt == after.returnedAt,
        'odometer' => odometer == after.odometer,
        'prevOdometer' => prevOdometer == after.prevOdometer,
        'riders' => _sameRiders(riders, after.riders),
        'note' => note == after.note,
        'voided' => voided == after.voided,
        _ => true,
      };
      if (!same) {
        out.add(LogChange(
            field: f, before: displayOf(f), after: after.displayOf(f)));
      }
    }
    return out;
  }

  static bool _sameRiders(List<LogRider> a, List<LogRider> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 直しの記録の 1 項目（前の値 → 後の値。どちらも表示用の文字）
class LogChange {
  final String field;
  final String before;
  final String after;

  const LogChange(
      {required this.field, required this.before, required this.after});

  String get label => DrivingLog.editableLabels[field] ?? field;

  Map<String, dynamic> toMap() =>
      {'field': field, 'before': before, 'after': after};

  static LogChange? fromMap(Object? v) {
    if (v is! Map) return null;
    final f = v['field'];
    if (f is! String) return null;
    return LogChange(
      field: f,
      before: v['before'] is String ? v['before'] as String : '',
      after: v['after'] is String ? v['after'] as String : '',
    );
  }
}

/// 直しの記録（drivingLogs/{ID}/edits/{ランダム}）。作るだけで、書き換え・削除はできない
class DrivingLogEdit {
  final String id;
  final String logId;
  final List<LogChange> changes;
  final String reason;
  final DateTime? at;
  final String staffName;

  const DrivingLogEdit({
    required this.id,
    required this.logId,
    required this.changes,
    this.reason = '',
    this.at,
    this.staffName = '',
  });

  static const int maxChanges = 40;
  static const int maxReason = 200;

  Map<String, dynamic> toFirestoreData() => {
        'logId': logId,
        'changes': [for (final c in changes) c.toMap()],
        'reason': reason,
      };

  factory DrivingLogEdit.fromFirestore(String id, Map<String, dynamic> d) =>
      DrivingLogEdit(
        id: id,
        logId: readString(d['logId']) ?? '',
        changes: d['changes'] is List
            ? [
                for (final c in d['changes'] as List)
                  if (LogChange.fromMap(c) case final x?) x
              ]
            : const [],
        reason: readString(d['reason']) ?? '',
        at: readTimestamp(d[AuditStamp.fUpdatedAt]),
        staffName: readString(d[AuditStamp.fUpdatedByStaffName]) ?? '',
      );
}

/// 車ごとの前回のメーターの数字（facilities/{facilityId}/vehicleOdometers/{車の番号}）。
/// 帰社を保存するのと同じ書き込みで更新する（電波が無くても書けるよう、トランザクションは使わない）
class VehicleOdometer {
  final int vehicleIndex;
  final String vehicleName;
  final int odometer;
  final DateTime? at;
  final String? logId;

  const VehicleOdometer({
    required this.vehicleIndex,
    required this.vehicleName,
    required this.odometer,
    this.at,
    this.logId,
  });

  static String docIdOf(int vehicleIndex) => '$vehicleIndex';

  Map<String, dynamic> toFirestoreData() => {
        'vehicleIndex': vehicleIndex,
        'vehicleName': vehicleName,
        'odometer': odometer,
        'at': at == null ? null : Timestamp.fromDate(at!),
        'logId': logId,
      };

  static VehicleOdometer? fromFirestore(Map<String, dynamic> d) {
    final o = d['odometer'];
    if (o is! num) return null;
    return VehicleOdometer(
      vehicleIndex: readInt(d['vehicleIndex'], 0),
      vehicleName: readString(d['vehicleName']) ?? '',
      odometer: o.toInt(),
      at: readTimestamp(d['at']),
      logId: readString(d['logId']),
    );
  }
}
