import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;

import '../data/audit.dart';
import '../data/fs_values.dart';

/// 出勤簿（2026-12-14 段A1・A2）。
///
/// - 押した記録 facilities/{f}/timePunches/{自動ID}: 作るだけ（直す・消すはできない）。
///   押し間違いは「取り消し」の記録を足す（押してから少しの間だけ）。それより後は直しの記録。
/// - 直しの記録 facilities/{f}/timePunchEdits/{自動ID}: 作るだけ。本人と管理者（個人アカウント）。
/// - 今日の状態 facilities/{f}/staffPresence/{職員ID}: 事業所の全員が読める（共用の端末の札）。
///
/// 月の出勤簿は、押した記録と直しの記録から画面で組み立てる（保存しない）。
/// 時刻は 2 つ残す: 押した時刻（端末の時刻。画面と集計に使う）と受け取った時刻（保存先の時刻）。

/// 押した内容
enum PunchKind {
  clockIn('in', '出勤'),
  breakStart('breakStart', '休憩に入る'),
  breakEnd('breakEnd', '休憩から戻る'),
  clockOut('out', '退勤'),

  /// 押し間違いの取り消し（[TimePunch.voidsPunchId] の記録を無効にする）
  cancel('void', '取り消し');

  const PunchKind(this.code, this.label);
  final String code;
  final String label;

  /// 同じ時刻のときの並び
  int get order => index;

  static PunchKind? parse(Object? v) {
    for (final k in values) {
      if (k.code == v) return k;
    }
    return null;
  }

  /// 直しで足せる種類
  static const List<PunchKind> addable = [clockIn, breakStart, breakEnd, clockOut];
}

/// どこで押したか
enum PunchSource {
  shared('shared', '共用の端末'),
  personal('personal', '個人のスマホ');

  const PunchSource(this.code, this.label);
  final String code;
  final String label;

  static PunchSource parse(Object? v) =>
      v == personal.code ? personal : shared;
}

/// 押した記録 1 件
class TimePunch {
  final String id;
  final String staffId;
  final String staffName;

  /// 勤務の日（出勤を押した日。日をまたいだ退勤もこの日）
  final String workDate;
  final PunchKind kind;

  /// 押した時刻（端末の時刻）
  final DateTime deviceAt;

  /// 受け取った時刻（保存先の時刻。まだ届いていない間は null）
  final DateTime? serverAt;
  final PunchSource source;

  /// 退勤のときに入れた休憩の分（分で入れる形のとき）
  final int? breakMinutes;

  /// 取り消しのとき、取り消した記録
  final String? voidsPunchId;
  final String? byStaffName;

  /// まだ送れていない（端末の中だけにある）
  final bool pending;

  const TimePunch({
    required this.id,
    required this.staffId,
    required this.staffName,
    required this.workDate,
    required this.kind,
    required this.deviceAt,
    this.serverAt,
    this.source = PunchSource.shared,
    this.breakMinutes,
    this.voidsPunchId,
    this.byStaffName,
    this.pending = false,
  });

  static const String fStaffId = 'staffId';
  static const String fWorkDate = 'workDate';

  /// 休憩の分の上限（10 時間）
  static const int maxBreakMinutes = 600;

  /// 業務データの項目（受け取った時刻・記録欄は保存の処理で足す）
  Map<String, dynamic> toFirestoreData() => {
        'staffId': staffId,
        'staffName': staffName,
        'workDate': workDate,
        'kind': kind.code,
        'deviceAt': Timestamp.fromDate(deviceAt),
        'source': source.code,
        'breakMinutes': breakMinutes,
        'voidsPunchId': voidsPunchId,
      };

  static TimePunch? fromFirestore(String id, Map<String, dynamic> d,
      {bool pending = false}) {
    final kind = PunchKind.parse(d['kind']);
    final staffId = readString(d['staffId']);
    final workDate = readString(d['workDate']);
    final at = readTimestamp(d['deviceAt']);
    if (kind == null || staffId == null || workDate == null || at == null) {
      return null;
    }
    final bm = d['breakMinutes'];
    return TimePunch(
      id: id,
      staffId: staffId,
      staffName: readString(d['staffName']) ?? '',
      workDate: workDate,
      kind: kind,
      deviceAt: at,
      serverAt: readTimestamp(d['serverAt']),
      source: PunchSource.parse(d['source']),
      breakMinutes: bm is num ? bm.toInt() : null,
      voidsPunchId: readString(d['voidsPunchId']),
      byStaffName: readString(d[AuditStamp.fUpdatedByStaffName]),
      pending: pending,
    );
  }
}

/// 直しの種類
enum EditAction {
  addPunch('addPunch', '押し忘れを足す'),
  voidPunch('voidPunch', '押し間違いを無効にする'),
  setBreak('setBreak', '休憩の分を直す'),
  setLeave('setLeave', '休み・有休');

  const EditAction(this.code, this.label);
  final String code;
  final String label;

  static EditAction? parse(Object? v) {
    for (final a in values) {
      if (a.code == v) return a;
    }
    return null;
  }
}

/// 休みの種類（none = 付けた休みを外す）
enum LeaveKind {
  off('off', '休み'),
  paid('paid', '有休'),
  none('none', 'なし');

  const LeaveKind(this.code, this.label);
  final String code;
  final String label;

  static LeaveKind? parse(Object? v) {
    for (final k in values) {
      if (k.code == v) return k;
    }
    return null;
  }
}

/// 直しの記録 1 件（作るだけ）
class TimePunchEdit {
  final String id;
  final String staffId;
  final String staffName;
  final String workDate;
  final EditAction action;

  /// 押し忘れを足す: 種類と時刻
  final PunchKind? punchKind;
  final DateTime? at;

  /// 無効にする記録・休憩を直す勤務（押した記録か、直しで足した記録の ID）
  final String? targetId;

  /// 'punch' | 'edit'
  final String? targetKind;
  final int? breakMinutes;
  final LeaveKind? leaveKind;

  /// 画面と印刷に出す「前」「後」の言葉
  final String before;
  final String after;
  final String reason;

  /// 'self'（本人が直した）| 'admin'（管理者が直した）
  final String byRole;
  final String byStaffName;
  final DateTime? createdAt;
  final bool pending;

  const TimePunchEdit({
    required this.id,
    required this.staffId,
    required this.staffName,
    required this.workDate,
    required this.action,
    this.punchKind,
    this.at,
    this.targetId,
    this.targetKind,
    this.breakMinutes,
    this.leaveKind,
    this.before = '',
    this.after = '',
    this.reason = '',
    this.byRole = roleSelf,
    this.byStaffName = '',
    this.createdAt,
    this.pending = false,
  });

  static const String roleSelf = 'self';
  static const String roleAdmin = 'admin';
  static const int maxReason = 200;
  static const int maxText = 200;

  bool get bySelf => byRole == roleSelf;

  Map<String, dynamic> toFirestoreData() => {
        'staffId': staffId,
        'staffName': staffName,
        'workDate': workDate,
        'action': action.code,
        'punchKind': punchKind?.code,
        'at': at == null ? null : Timestamp.fromDate(at!),
        'targetId': targetId,
        'targetKind': targetKind,
        'breakMinutes': breakMinutes,
        'leaveKind': leaveKind?.code,
        'before': _cut(before, maxText),
        'after': _cut(after, maxText),
        'reason': _cut(reason.trim(), maxReason),
        'byRole': byRole,
      };

  static String _cut(String s, int n) => s.length > n ? s.substring(0, n) : s;

  static TimePunchEdit? fromFirestore(String id, Map<String, dynamic> d,
      {bool pending = false}) {
    final action = EditAction.parse(d['action']);
    final staffId = readString(d['staffId']);
    final workDate = readString(d['workDate']);
    if (action == null || staffId == null || workDate == null) return null;
    final bm = d['breakMinutes'];
    return TimePunchEdit(
      id: id,
      staffId: staffId,
      staffName: readString(d['staffName']) ?? '',
      workDate: workDate,
      action: action,
      punchKind: PunchKind.parse(d['punchKind']),
      at: readTimestamp(d['at']),
      targetId: readString(d['targetId']),
      targetKind: readString(d['targetKind']),
      breakMinutes: bm is num ? bm.toInt() : null,
      leaveKind: LeaveKind.parse(d['leaveKind']),
      before: readString(d['before']) ?? '',
      after: readString(d['after']) ?? '',
      reason: readString(d['reason']) ?? '',
      byRole: readString(d['byRole']) == roleAdmin ? roleAdmin : roleSelf,
      byStaffName: readString(d[AuditStamp.fUpdatedByStaffName]) ?? '',
      createdAt: readTimestamp(d[AuditStamp.fCreatedAt]),
      pending: pending,
    );
  }
}

/// 今の状態
enum PresenceState {
  off('off', '未出勤'),
  working('working', '出勤中'),
  onBreak('onBreak', '休憩中'),
  done('done', '退勤済み');

  const PresenceState(this.code, this.label);
  final String code;
  final String label;

  static PresenceState parse(Object? v) {
    for (final s in values) {
      if (s.code == v) return s;
    }
    return off;
  }
}

/// 職員ごとの今日の状態（全員が読める。押した記録と同じ書き込みで書く）
class StaffPresence {
  final String staffId;
  final String staffName;
  final PresenceState state;
  final String? workDate;
  final DateTime? inAt;
  final DateTime? breakStartAt;
  final DateTime? outAt;

  /// 今の勤務の出勤の記録の ID
  final String? sessionKey;

  /// 'punch' | 'edit'
  final String lastRefKind;
  final String lastRefId;
  final bool pending;

  const StaffPresence({
    required this.staffId,
    required this.staffName,
    required this.state,
    this.workDate,
    this.inAt,
    this.breakStartAt,
    this.outAt,
    this.sessionKey,
    this.lastRefKind = 'punch',
    this.lastRefId = '',
    this.pending = false,
  });

  static StaffPresence offOf(String staffId, String name) =>
      StaffPresence(staffId: staffId, staffName: name, state: PresenceState.off);

  Map<String, dynamic> toFirestoreData() => {
        'staffId': staffId,
        'staffName': staffName,
        'state': state.code,
        'workDate': workDate,
        'inAt': inAt == null ? null : Timestamp.fromDate(inAt!),
        'breakStartAt': breakStartAt == null ? null : Timestamp.fromDate(breakStartAt!),
        'outAt': outAt == null ? null : Timestamp.fromDate(outAt!),
        'sessionKey': sessionKey,
        'lastRefKind': lastRefKind,
        'lastRefId': lastRefId,
      };

  static StaffPresence? fromFirestore(String id, Map<String, dynamic> d,
      {bool pending = false}) =>
      StaffPresence(
        staffId: id,
        staffName: readString(d['staffName']) ?? '',
        state: PresenceState.parse(d['state']),
        workDate: readString(d['workDate']),
        inAt: readTimestamp(d['inAt']),
        breakStartAt: readTimestamp(d['breakStartAt']),
        outAt: readTimestamp(d['outAt']),
        sessionKey: readString(d['sessionKey']),
        lastRefKind: readString(d['lastRefKind']) ?? 'punch',
        lastRefId: readString(d['lastRefId']) ?? '',
        pending: pending,
      );

  StaffPresence copyWith({
    PresenceState? state,
    String? workDate,
    DateTime? inAt,
    DateTime? breakStartAt,
    DateTime? outAt,
    String? sessionKey,
    String? lastRefKind,
    String? lastRefId,
    bool clearBreak = false,
    bool clearOut = false,
  }) =>
      StaffPresence(
        staffId: staffId,
        staffName: staffName,
        state: state ?? this.state,
        workDate: workDate ?? this.workDate,
        inAt: inAt ?? this.inAt,
        breakStartAt: clearBreak ? null : (breakStartAt ?? this.breakStartAt),
        outAt: clearOut ? null : (outAt ?? this.outAt),
        sessionKey: sessionKey ?? this.sessionKey,
        lastRefKind: lastRefKind ?? this.lastRefKind,
        lastRefId: lastRefId ?? this.lastRefId,
      );

  /// 今の時刻での見え方。
  /// - 前の日に退勤した人は「未出勤」
  /// - 出勤から [noOutHours] 時間たっても退勤の無い人は「未出勤」（前回は退勤なし）
  PresenceState effectiveState(DateTime now, {required int noOutHours}) {
    switch (state) {
      case PresenceState.done:
        return workDate == dateKeyOf(now) ? PresenceState.done : PresenceState.off;
      case PresenceState.working:
      case PresenceState.onBreak:
        return isStale(now, noOutHours: noOutHours) ? PresenceState.off : state;
      case PresenceState.off:
        return PresenceState.off;
    }
  }

  /// 出勤のまま退勤が押されずに [noOutHours] 時間たった
  bool isStale(DateTime now, {required int noOutHours}) {
    if (state != PresenceState.working && state != PresenceState.onBreak) return false;
    final t = inAt;
    if (t == null) return true;
    return now.difference(t) >= Duration(hours: noOutHours);
  }

  /// 押せる内容（[pressBreaks] = 休憩を押して記録する形）
  List<PunchKind> actions(DateTime now,
      {required int noOutHours, required bool pressBreaks}) {
    switch (effectiveState(now, noOutHours: noOutHours)) {
      case PresenceState.off:
      case PresenceState.done:
        return const [PunchKind.clockIn];
      case PresenceState.working:
        return pressBreaks
            ? const [PunchKind.clockOut, PunchKind.breakStart]
            : const [PunchKind.clockOut];
      case PresenceState.onBreak:
        return const [PunchKind.breakEnd];
    }
  }

  /// 押したあとの状態
  StaffPresence after(PunchKind kind, DateTime at, String punchId, String today) {
    switch (kind) {
      case PunchKind.clockIn:
        return StaffPresence(
          staffId: staffId,
          staffName: staffName,
          state: PresenceState.working,
          workDate: today,
          inAt: at,
          sessionKey: punchId,
          lastRefKind: 'punch',
          lastRefId: punchId,
        );
      case PunchKind.breakStart:
        return copyWith(
            state: PresenceState.onBreak, breakStartAt: at, lastRefKind: 'punch', lastRefId: punchId);
      case PunchKind.breakEnd:
        return copyWith(
            state: PresenceState.working, clearBreak: true, lastRefKind: 'punch', lastRefId: punchId);
      case PunchKind.clockOut:
        return copyWith(
            state: PresenceState.done,
            outAt: at,
            clearBreak: true,
            lastRefKind: 'punch',
            lastRefId: punchId);
      case PunchKind.cancel:
        return this;
    }
  }
}

/// "YYYY-MM-DD"（端末の日付）
String dateKeyOf(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// "H:mm"
String hmOf(DateTime? t) =>
    t == null ? '' : '${t.hour}:${t.minute.toString().padLeft(2, '0')}';

/// 分 → "H:mm"（集計の表示）
String minutesLabel(int m) {
  final sign = m < 0 ? '-' : '';
  final a = m.abs();
  return '$sign${a ~/ 60}:${(a % 60).toString().padLeft(2, '0')}';
}

// ── 月の出勤簿の組み立て ─────────────────────────────────────────

/// 1 回の勤務（出勤から退勤まで）
class WorkSession {
  /// 出勤の記録の ID（押した記録か、直しで足した記録）。出勤の無い退勤だけの勤務は退勤の ID
  final String key;
  final String keyKind;
  final String workDate;
  final DateTime? inAt;
  final DateTime? outAt;
  final int breakMinutes;

  /// 休憩の分を直した
  final bool breakEdited;

  /// 退勤なし（出勤から決めた時間がたった、または前の日）
  final bool noOut;

  /// 勤務中（退勤なしになる前）
  final bool ongoing;

  /// あとで送った（受け取った時刻が押した時刻より目安以上あと）
  final bool lateSent;

  /// 時計がずれている（押した時刻が受け取った時刻より目安以上先）
  final bool clockSkew;

  /// まだ送れていない記録がある
  final bool pending;

  /// 直しで足した時刻がある
  final bool hasAdded;

  /// 押した端末（出勤の記録）
  final PunchSource? source;

  const WorkSession({
    required this.key,
    required this.keyKind,
    required this.workDate,
    this.inAt,
    this.outAt,
    this.breakMinutes = 0,
    this.breakEdited = false,
    this.noOut = false,
    this.ongoing = false,
    this.lateSent = false,
    this.clockSkew = false,
    this.pending = false,
    this.hasAdded = false,
    this.source,
  });

  /// 働いた時間（分）。出勤と退勤がそろっているときだけ
  int? get workedMinutes {
    final a = inAt, b = outAt;
    if (a == null || b == null) return null;
    final m = b.difference(a).inMinutes - breakMinutes;
    return m < 0 ? 0 : m;
  }
}

/// その日の、有効な記録 1 件（直しで無効にする候補）
class DayEvent {
  final String id;

  /// 'punch'（押した記録）| 'edit'（直しで足した記録）
  final String idKind;
  final PunchKind kind;
  final DateTime at;
  final PunchSource? source;

  const DayEvent({
    required this.id,
    required this.idKind,
    required this.kind,
    required this.at,
    this.source,
  });

  bool get added => idKind == 'edit';
}

/// 月の 1 日
class TimeSheetDay {
  final DateTime date;
  final String? holidayName;
  final LeaveKind? leave;
  final List<WorkSession> sessions;

  /// その日の直しの記録の数・本人が直したものがあるか
  final int editCount;
  final bool selfEdited;

  /// その日の有効な記録（時刻の順）
  final List<DayEvent> events;

  const TimeSheetDay({
    this.events = const [],
    required this.date,
    this.holidayName,
    this.leave,
    this.sessions = const [],
    this.editCount = 0,
    this.selfEdited = false,
  });

  String get key => dateKeyOf(date);
  bool get isSunday => date.weekday == DateTime.sunday;
  bool get isSaturday => date.weekday == DateTime.saturday;
  bool get worked => sessions.any((s) => s.inAt != null);
}

/// 月の合計
class TimeSheetTotals {
  final int workDays;
  final int workedMinutes;
  final int breakMinutes;
  final int offDays;
  final int paidDays;
  final int noOutCount;
  final int editCount;
  final int selfEditCount;

  const TimeSheetTotals({
    this.workDays = 0,
    this.workedMinutes = 0,
    this.breakMinutes = 0,
    this.offDays = 0,
    this.paidDays = 0,
    this.noOutCount = 0,
    this.editCount = 0,
    this.selfEditCount = 0,
  });
}

/// 職員 1 人の月の出勤簿
class TimeSheetMonth {
  final String staffId;
  final String staffName;
  final int year;
  final int month;
  final List<TimeSheetDay> days;
  final TimeSheetTotals totals;

  /// その月の直しの記録（古い順）
  final List<TimePunchEdit> edits;

  const TimeSheetMonth({
    required this.staffId,
    required this.staffName,
    required this.year,
    required this.month,
    required this.days,
    required this.totals,
    required this.edits,
  });

  static const List<String> weekdays = ['月', '火', '水', '木', '金', '土', '日'];

  /// 押した記録・直しの記録から組み立てる（ほかの職員の記録が混ざっていても除く）
  static TimeSheetMonth build({
    required String staffId,
    required String staffName,
    required int year,
    required int month,
    required Iterable<TimePunch> punches,
    required Iterable<TimePunchEdit> edits,
    required Map<String, String> holidays,
    required DateTime now,
    required int noOutHours,
    required int skewMinutes,
  }) {
    final first = DateTime(year, month, 1);
    final last = DateTime(year, month + 1, 0);
    final from = dateKeyOf(first), to = dateKeyOf(last);
    bool inMonth(String k) => k.compareTo(from) >= 0 && k.compareTo(to) <= 0;
    final ps = [for (final p in punches) if (p.staffId == staffId && inMonth(p.workDate)) p];
    final es = [for (final e in edits) if (e.staffId == staffId && inMonth(e.workDate)) e]
      ..sort(_editOrder);

    // 無効にした記録
    final voided = <String>{
      for (final p in ps)
        if (p.kind == PunchKind.cancel && p.voidsPunchId != null) p.voidsPunchId!,
      for (final e in es)
        if (e.action == EditAction.voidPunch && e.targetId != null) e.targetId!,
    };

    // 日ごとの出来事
    final byDay = <String, List<_Ev>>{};
    for (final p in ps) {
      if (p.kind == PunchKind.cancel || voided.contains(p.id)) continue;
      final skew = p.serverAt?.difference(p.deviceAt).inMinutes;
      byDay.putIfAbsent(p.workDate, () => []).add(_Ev(
            id: p.id,
            idKind: 'punch',
            kind: p.kind,
            at: p.deviceAt,
            breakMinutes: p.breakMinutes,
            lateSent: skew != null && skew >= skewMinutes,
            clockSkew: skew != null && skew <= -skewMinutes,
            pending: p.pending || p.serverAt == null,
            source: p.source,
          ));
    }
    for (final e in es) {
      if (e.action != EditAction.addPunch || voided.contains(e.id)) continue;
      final k = e.punchKind, at = e.at;
      if (k == null || at == null || k == PunchKind.cancel) continue;
      byDay.putIfAbsent(e.workDate, () => []).add(_Ev(
            id: e.id,
            idKind: 'edit',
            kind: k,
            at: at,
            added: true,
            pending: e.pending,
          ));
    }

    // 休憩の分の直し（勤務ごとに最後のもの）・休み（日ごとに最後のもの）
    final breakFix = <String, int>{};
    final leave = <String, LeaveKind>{};
    final editCount = <String, int>{};
    final selfEdited = <String>{};
    for (final e in es) {
      editCount[e.workDate] = (editCount[e.workDate] ?? 0) + 1;
      if (e.bySelf) selfEdited.add(e.workDate);
      if (e.action == EditAction.setBreak && e.targetId != null && e.breakMinutes != null) {
        breakFix[e.targetId!] = e.breakMinutes!;
      }
      if (e.action == EditAction.setLeave && e.leaveKind != null) {
        leave[e.workDate] = e.leaveKind!;
      }
    }

    final days = <TimeSheetDay>[];
    var workDays = 0, worked = 0, breaks = 0, offDays = 0, paidDays = 0, noOut = 0;
    for (var d = first; !d.isAfter(last); d = DateTime(d.year, d.month, d.day + 1)) {
      final k = dateKeyOf(d);
      final sessions = _sessions(k, byDay[k] ?? const [], breakFix, now, noOutHours);
      final lv = leave[k];
      final day = TimeSheetDay(
        date: d,
        holidayName: holidays[k],
        leave: lv == LeaveKind.none ? null : lv,
        sessions: sessions,
        editCount: editCount[k] ?? 0,
        selfEdited: selfEdited.contains(k),
        events: [
          for (final e in (byDay[k] ?? const <_Ev>[]).toList()
            ..sort((a, b) => a.at.compareTo(b.at)))
            DayEvent(id: e.id, idKind: e.idKind, kind: e.kind, at: e.at, source: e.source)
        ],
      );
      days.add(day);
      if (day.worked) workDays++;
      for (final s in sessions) {
        worked += s.workedMinutes ?? 0;
        if (s.outAt != null) breaks += s.breakMinutes;
        if (s.noOut) noOut++;
      }
      if (day.leave == LeaveKind.off) offDays++;
      if (day.leave == LeaveKind.paid) paidDays++;
    }
    return TimeSheetMonth(
      staffId: staffId,
      staffName: staffName,
      year: year,
      month: month,
      days: days,
      edits: es,
      totals: TimeSheetTotals(
        workDays: workDays,
        workedMinutes: worked,
        breakMinutes: breaks,
        offDays: offDays,
        paidDays: paidDays,
        noOutCount: noOut,
        editCount: es.length,
        selfEditCount: es.where((e) => e.bySelf).length,
      ),
    );
  }

  static int _editOrder(TimePunchEdit a, TimePunchEdit b) {
    // まだ届いていない直しは最後（いちばん新しい）
    final ta = a.createdAt, tb = b.createdAt;
    if (ta == null && tb == null) return 0;
    if (ta == null) return 1;
    if (tb == null) return -1;
    return ta.compareTo(tb);
  }

  static List<WorkSession> _sessions(String workDate, List<_Ev> evs,
      Map<String, int> breakFix, DateTime now, int noOutHours) {
    if (evs.isEmpty) return const [];
    final list = [...evs]..sort((a, b) {
        final c = a.at.compareTo(b.at);
        return c != 0 ? c : a.kind.order.compareTo(b.kind.order);
      });
    final out = <WorkSession>[];
    _Open? cur;

    WorkSession close(_Open o, {DateTime? outAt, _Ev? outEv}) {
      var br = o.breakMins;
      if (o.breakFrom != null && outAt != null) {
        br += outAt.difference(o.breakFrom!).inMinutes;
      }
      if (outEv?.breakMinutes != null) br += outEv!.breakMinutes!;
      final fixed = breakFix[o.key];
      final inAt = o.inAt;
      final stale = outAt == null &&
          (inAt == null || now.difference(inAt) >= Duration(hours: noOutHours));
      final evsAll = [...o.evs, if (outEv != null) outEv];
      return WorkSession(
        key: o.key,
        keyKind: o.keyKind,
        workDate: workDate,
        inAt: inAt,
        outAt: outAt,
        breakMinutes: fixed ?? br,
        breakEdited: fixed != null,
        noOut: outAt == null && stale,
        ongoing: outAt == null && !stale,
        lateSent: evsAll.any((e) => e.lateSent),
        clockSkew: evsAll.any((e) => e.clockSkew),
        pending: evsAll.any((e) => e.pending),
        hasAdded: evsAll.any((e) => e.added),
        source: o.source,
      );
    }

    for (final e in list) {
      switch (e.kind) {
        case PunchKind.clockIn:
          if (cur != null) out.add(close(cur));
          cur = _Open(e.id, e.idKind, e.at, e.source)..evs.add(e);
        case PunchKind.breakStart:
          if (cur == null) continue;
          cur.evs.add(e);
          cur.breakFrom ??= e.at;
        case PunchKind.breakEnd:
          if (cur == null) continue;
          cur.evs.add(e);
          final f = cur.breakFrom;
          if (f != null) {
            cur.breakMins += e.at.difference(f).inMinutes;
            cur.breakFrom = null;
          }
        case PunchKind.clockOut:
          if (cur == null) {
            // 出勤の無い退勤（出勤の押し忘れ）
            out.add(close(_Open(e.id, e.idKind, null, e.source), outAt: e.at, outEv: e));
          } else {
            out.add(close(cur, outAt: e.at, outEv: e));
            cur = null;
          }
        case PunchKind.cancel:
          break;
      }
    }
    if (cur != null) out.add(close(cur));
    return out;
  }
}

class _Ev {
  final String id;
  final String idKind;
  final PunchKind kind;
  final DateTime at;
  final int? breakMinutes;
  final bool lateSent;
  final bool clockSkew;
  final bool pending;
  final bool added;
  final PunchSource? source;

  const _Ev({
    required this.id,
    required this.idKind,
    required this.kind,
    required this.at,
    this.breakMinutes,
    this.lateSent = false,
    this.clockSkew = false,
    this.pending = false,
    this.added = false,
    this.source,
  });
}

class _Open {
  final String key;
  final String keyKind;
  final DateTime? inAt;
  final PunchSource? source;
  final List<_Ev> evs = [];
  int breakMins = 0;
  DateTime? breakFrom;

  _Open(this.key, this.keyKind, this.inAt, this.source);
}
