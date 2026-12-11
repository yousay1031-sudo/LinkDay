import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/day_ticker.dart';
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/attendance_record.dart';
import '../models/customer.dart';
import '../models/pickup_confirmation.dart';
import '../models/weekly_schedule.dart';
import 'attendance_service.dart';
import 'customer_service.dart';
import 'line_service.dart';
import 'weekly_schedule_service.dart';

/// 利用当日の確認（段3-C。2026-12-10）
///
///  - facilities/{f}/pickupConfirmations の今日の分を購読する（Functions が書く）。
///  - 一覧: 今日の予定のある児童と、記録のある児童（LINE で中止になった児童など）を合わせて、
///    送る前／送った／再送した／はい／中止／電話待ち／LINE 未連携 を出す。
///  - 職員は「電話で確認した」「電話で中止」を付けられる（担当者の記録付き）。
///    電話で中止は、LINE の中止と同じ形（予定をお休み・出席があれば欠席）にする。
///  - 保護者が 2 人いる児童の、当日の確認を送る保護者（lineConfirmTargets）を選ぶ。
class PickupConfirmService extends ChangeNotifier {
  PickupConfirmService._();
  static final PickupConfirmService instance = PickupConfirmService._();

  /// 時計（テストで差し替える）
  static DateTime Function() now = DateTime.now;

  static const String colTargets = 'lineConfirmTargets';

  /// 電話で中止にしたときの欠席の理由
  static const String phoneCancelReason = '保護者から電話で中止（当日）';

  final Map<String, PickupConfirmation> _records = {};
  final Map<String, String?> _targets = {};
  final List<StreamSubscription<Object?>> _subs = [];
  StreamSubscription<Object?>? _daySub;
  String? _dateKey;
  bool _attached = false;
  bool get isAttached => _attached;

  static String dateKeyOf(DateTime d) => AttendanceRecord.makeDateKey(d);

  DateTime get today {
    final n = now();
    return DateTime(n.year, n.month, n.day);
  }

  String get todayKey => dateKeyOf(today);

  CollectionReference<Map<String, dynamic>> get _col =>
      FacilityContext.instance.col(PickupConfirmation.collection);

  Future<void> attach({Duration timeout = const Duration(seconds: 10)}) async {
    await detach();
    _attached = true;
    final ctx = FacilityContext.instance;
    final first = Completer<void>();
    _subs.add(ctx.col(colTargets).snapshots().listen((snap) {
      for (final ch in snap.docChanges) {
        if (ch.type == DocumentChangeType.removed) {
          _targets.remove(ch.doc.id);
        } else {
          final v = ch.doc.data()?['contactId'];
          _targets[ch.doc.id] = v is String ? v : null;
        }
      }
      notifyListeners();
    }, onError: (Object e) {}));
    _subscribeDay(first);
    // 日付の変わり目を聞く（DayTicker を動かすのは画面の側。画面の無いテストでも attach できるように）
    DayTicker.instance.addListener(_onDayChanged);
    await first.future.timeout(timeout, onTimeout: () {});
  }

  void _onDayChanged() {
    if (_attached && _dateKey != todayKey) _subscribeDay(Completer<void>());
  }

  void _subscribeDay(Completer<void> first) {
    _daySub?.cancel();
    _records.clear();
    final key = todayKey;
    _dateKey = key;
    _daySub = _col.where('date', isEqualTo: key).snapshots().listen((snap) {
      for (final ch in snap.docChanges) {
        if (ch.type == DocumentChangeType.removed) {
          _records.remove(ch.doc.data()?['customerId'] ?? ch.doc.id);
          continue;
        }
        final d = ch.doc.data();
        if (d == null) continue;
        final r = PickupConfirmation.fromFirestore(ch.doc.id, d, readTime: readTimestamp);
        if (r != null) _records[r.customerId] = r;
      }
      if (!first.isCompleted) first.complete();
      notifyListeners();
    }, onError: (Object e) {
      if (!first.isCompleted) first.complete();
      DataErrors.report('当日の確認を読み込めませんでした（${DataErrors.describe(e)}）');
    });
  }

  Future<void> detach() async {
    DayTicker.instance.removeListener(_onDayChanged);
    await _daySub?.cancel();
    _daySub = null;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _records.clear();
    _targets.clear();
    _dateKey = null;
    _attached = false;
  }

  // ── 読み取り ────────────────────────────────────────────────

  PickupConfirmation? recordOf(String customerId) => _records[customerId];

  /// 当日の確認を送る保護者（職員が選んだ連絡先の印。選んでいなければ null）
  String? confirmTargetOf(String customerId) => _targets[customerId];

  /// 今日の電話待ちの人数
  int get phoneWaitCount =>
      _records.values.where((r) => r.state == PickupConfirmState.phoneWait).length;

  /// 今日の当日の中止の人数（LINE・電話）
  int get cancelledCount =>
      _records.values.where((r) => r.state == PickupConfirmState.cancelled).length;

  /// 今日、当日の中止になった児童（送迎計画の知らせ用）
  List<PickupConfirmation> get cancelledToday => _records.values
      .where((r) => r.state == PickupConfirmState.cancelled)
      .toList()
    ..sort((a, b) => a.customerName.compareTo(b.customerName));

  /// 当日の確認を使う設定か（自動送信と当日の確認の両方）
  bool get enabled {
    final a = LineService.instance.automation;
    return a.enabled && a.dayConfirmEnabled;
  }

  static const _order = [
    PickupConfirmState.phoneWait,
    PickupConfirmState.confirmingNo,
    PickupConfirmState.cancelled,
    PickupConfirmState.resent,
    PickupConfirmState.sent,
    PickupConfirmState.beforeSend,
    PickupConfirmState.notLinked,
    PickupConfirmState.yes,
    PickupConfirmState.phoneOk,
  ];

  /// 今日の一覧（今日の予定のある児童 + 記録のある児童）。注意の要る順
  List<PickupConfirmRow> rows() {
    final day = today;
    // 0 時をまたいだのに知らせが来ていなければ、今日の分を読み直す
    if (_attached && _dateKey != todayKey) scheduleMicrotask(_onDayChanged);
    final ws = WeeklyScheduleService.instance;
    final cs = CustomerService.instance;
    final planned = <String, ScheduleEntry?>{};
    if (ws.hasWeekFor(day)) {
      for (final e in ws.getEntriesForDate(day)) {
        planned[e.customerId] = e;
      }
    } else {
      for (final c in cs.getAllCustomers()) {
        if (c.regularDays.contains(day.weekday)) planned[c.id] = null;
      }
    }
    final ids = <String>{...planned.keys, ..._records.keys};
    final out = <PickupConfirmRow>[];
    for (final id in ids) {
      final rec = _records[id];
      final c = cs.getCustomerById(id);
      if (rec == null) {
        if (c == null || !c.isActive) continue;
        final att = AttendanceService.instance.getRecord(id, day);
        if (att != null && att.status != AttendanceStatus.scheduled) continue;
      }
      final linked = LineService.instance.statusOf(id)?.linked ?? false;
      final state = rec?.state ??
          (linked ? PickupConfirmState.beforeSend : PickupConfirmState.notLinked);
      String? plannedTime;
      if (rec == null) {
        final entry = planned[id];
        if (entry != null && !entry.noPickup) plannedTime = ws.pickupTimeFor(id, entry, day).time;
      } else if (rec.state == PickupConfirmState.cancelled && rec.pickupTime == null && !rec.noPickup) {
        // 送る前に中止した（電話で中止など）: 中止の前の予定の時刻を見せる（予定はお休みになっているが時刻は残る）
        final entry = ws.getAllEntriesForDate(day).where((e) => e.customerId == id).firstOrNull;
        if (entry != null && !entry.noPickup) plannedTime = ws.pickupTimeFor(id, entry, day).time;
      }
      out.add(PickupConfirmRow(
        customerId: id,
        name: c?.name ?? rec?.customerName ?? '',
        state: state,
        record: rec,
        plannedPickupTime: plannedTime,
        legacyOnly: state == PickupConfirmState.notLinked &&
            c != null &&
            LineService.hasLegacyLink(c),
      ));
    }
    out.sort((a, b) {
      final o = _order.indexOf(a.state).compareTo(_order.indexOf(b.state));
      return o != 0 ? o : a.name.compareTo(b.name);
    });
    return out;
  }

  // ── 職員の操作 ──────────────────────────────────────────────

  Map<String, dynamic> _action(String kind, AuditStamp s) => {
        'kind': kind,
        'at': FieldValue.serverTimestamp(),
        'staffId': s.staffId,
        'staffName': s.staffName,
      };

  /// 電話の結果を記録に書く（記録が無ければ作る。担当者の記録付き）
  void _writeStaff(PickupConfirmRow row, String status, String kind, AuditStamp s) {
    final id = PickupConfirmation.docId(todayKey, row.customerId);
    final rec = _records[row.customerId];
    final data = <String, dynamic>{
      'status': status,
      'staffAction': _action(kind, s),
    };
    // 画面をすぐ変える（保存先の折り返しで正しい値に置き換わる）
    _records[row.customerId] = PickupConfirmation(
      id: id,
      date: todayKey,
      customerId: row.customerId,
      customerName: row.name,
      state: PickupConfirmState.fromStored(status)!,
      pickupTime: rec?.pickupTime,
      noPickup: rec?.noPickup ?? false,
      sendCount: rec?.sendCount ?? 0,
      firstSentAt: rec?.firstSentAt,
      lastSentAt: rec?.lastSentAt,
      answeredAt: rec?.answeredAt,
      cutoffAt: rec?.cutoffAt,
      cancelSource: kind == 'phone_cancel' ? 'phone' : rec?.cancelSource,
      staffAction: PickupStaffAction(kind: kind, at: now(), staffName: s.staffName),
    );
    notifyListeners();
    if (!FacilityContext.instance.isAttached) return;
    final ref = _col.doc(id);
    DataErrors.send(
      rec == null
          ? ref.set({
              'date': todayKey,
              'customerId': row.customerId,
              'customerName': row.name,
              ...data,
              ...s.toCreateFields(),
            })
          : ref.update({...data, ...s.toFields()}),
      what: '${row.name}さんの当日の確認',
    );
  }

  /// 「電話で確認した」（担当者が必要）
  Future<void> markPhoneOk(PickupConfirmRow row) async {
    if (!row.state.canMarkPhoneOk) return;
    final s = await StaffSession.instance.requireStamp();
    _writeStaff(row, 'phone_ok', 'phone_ok', s);
  }

  /// 「電話で中止」（担当者が必要）。LINE の中止と同じ形: 予定をお休みに、出席の記録があれば欠席に
  Future<void> cancelByPhone(PickupConfirmRow row) async {
    if (!row.state.canCancelByPhone) return;
    final s = await StaffSession.instance.requireStamp();
    final day = today;
    final c = CustomerService.instance.getCustomerById(row.customerId);
    if (c != null) {
      await _cancelSchedule(day, c);
      final att = AttendanceService.instance.getRecord(c.id, day);
      if (att != null && att.status == AttendanceStatus.scheduled) {
        try {
          await AttendanceService.instance.markAbsent(
              customerId: c.id, date: day, reason: phoneCancelReason);
        } on AttendanceConflictException {
          // ほかの端末が先に欠席・入室にしていた（出席はそのまま）
        }
      }
    }
    _writeStaff(row, 'cancelled', 'phone_cancel', s);
  }

  Future<void> _cancelSchedule(DateTime day, Customer c) async {
    final ws = WeeklyScheduleService.instance;
    if (!ws.hasWeekFor(day)) {
      // 週がまだ無い: 利用曜日から作ってから（アプリの週の自動作成と同じ）
      final monday = DateTime(day.year, day.month, day.day - (day.weekday - 1));
      await ws.getOrCreateSchedule(monday, CustomerService.instance.getAllCustomers());
    }
    await ws.setUse(day, c, use: false);
  }

  /// 当日の確認を送る保護者を選ぶ（null で「最初に連携した保護者」に戻す。担当者が必要）
  Future<void> setConfirmTarget(String customerId, String? contactId) async {
    final s = await StaffSession.instance.requireStamp();
    final exists = _targets.containsKey(customerId);
    _targets[customerId] = contactId;
    notifyListeners();
    if (!FacilityContext.instance.isAttached) return;
    DataErrors.send(
      FacilityContext.instance.col(colTargets).doc(customerId).set({
        'customerId': customerId,
        'contactId': contactId,
        ...(exists ? s.toFields() : s.toCreateFields()),
      }),
      what: '当日の確認を送る保護者',
    );
  }

  /// テスト用: 保存先を使わずに状態を入れる
  @visibleForTesting
  void debugSet({List<PickupConfirmation>? records, Map<String, String?>? targets}) {
    if (records != null) {
      _records
        ..clear()
        ..addEntries(records.map((r) => MapEntry(r.customerId, r)));
    }
    if (targets != null) {
      _targets
        ..clear()
        ..addAll(targets);
    }
    notifyListeners();
  }
}
