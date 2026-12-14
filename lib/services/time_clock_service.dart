import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/account_session.dart';
import '../data/audit.dart';
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/staff.dart';
import '../models/time_punch.dart';

/// 押した結果（取り消しに使う）
class PunchResult {
  final String punchId;
  final PunchKind kind;
  final DateTime at;
  final StaffPresence before;
  final StaffPresence after;

  /// 前回の勤務が退勤なしのまま（出勤を押したとき）
  final StaffPresence? staleBefore;

  const PunchResult({
    required this.punchId,
    required this.kind,
    required this.at,
    required this.before,
    required this.after,
    this.staleBefore,
  });
}

/// 出勤簿の読み書き（facilities/{f}/timePunches・timePunchEdits・staffPresence）。
///
/// - 画面が開いている間だけ購読する。
/// - 書き込みは「端末内へ反映 → 送信は待たない」（電波が無くても押せる。戻ったときに届く）。
///   押した記録と今日の状態は、まとめての書き込みで一緒に送る（ルールで確かめる）。
/// - 押した時刻は端末の時刻（[now]）。受け取った時刻は保存先の時刻。
/// - 押した記録・直しの記録を読めるのは、本人と管理者の個人アカウントだけ（ルール）。
///   共用の端末は今日の状態だけを読む。
class TimeClockService {
  TimeClockService._();
  static final TimeClockService instance = TimeClockService._();

  /// 押したときの時刻（テストで差し替える）
  DateTime Function() now = DateTime.now;

  CollectionReference<Map<String, dynamic>> get _punches =>
      FacilityContext.instance.col(FsPaths.timePunches);
  CollectionReference<Map<String, dynamic>> get _edits =>
      FacilityContext.instance.col(FsPaths.timePunchEdits);
  CollectionReference<Map<String, dynamic>> get _presence =>
      FacilityContext.instance.col(FsPaths.staffPresence);

  /// 押し間違いの取り消しを出しておく時間（ルールは 10 分まで受け付ける）
  static const Duration undoWindow = Duration(seconds: 8);

  // ── 読む ───────────────────────────────────────────────

  /// 全員の今日の状態（職員 ID → 状態）
  Stream<Map<String, StaffPresence>> watchPresence() => _presence
      .snapshots(includeMetadataChanges: true)
      .map((snap) => {
            for (final d in snap.docs)
              if (StaffPresence.fromFirestore(d.id, d.data(),
                      pending: d.metadata.hasPendingWrites)
                  case final p?)
                d.id: p
          });

  static ({String from, String to}) monthRange(int year, int month) => (
        from: dateKeyOf(DateTime(year, month, 1)),
        to: dateKeyOf(DateTime(year, month + 1, 0)),
      );

  /// その月の押した記録。[staffId] を付けると、その職員の分だけ（本人はこれで読む。
  /// 職員と勤務の日の索引を使う）。付けないのは管理者だけ（日付の範囲だけ）
  Stream<List<TimePunch>> watchPunches(int year, int month, {String? staffId}) {
    final r = monthRange(year, month);
    Query<Map<String, dynamic>> q = _punches;
    if (staffId != null) q = q.where(TimePunch.fStaffId, isEqualTo: staffId);
    q = q
        .where(TimePunch.fWorkDate, isGreaterThanOrEqualTo: r.from)
        .where(TimePunch.fWorkDate, isLessThanOrEqualTo: r.to);
    return q.snapshots(includeMetadataChanges: true).map((snap) => [
          for (final d in snap.docs)
            if (TimePunch.fromFirestore(d.id, d.data(),
                    pending: d.metadata.hasPendingWrites)
                case final p?)
              p
        ]);
  }

  /// その月の直しの記録（[watchPunches] と同じ読み方）
  Stream<List<TimePunchEdit>> watchEdits(int year, int month, {String? staffId}) {
    final r = monthRange(year, month);
    Query<Map<String, dynamic>> q = _edits;
    if (staffId != null) q = q.where(TimePunch.fStaffId, isEqualTo: staffId);
    q = q
        .where(TimePunch.fWorkDate, isGreaterThanOrEqualTo: r.from)
        .where(TimePunch.fWorkDate, isLessThanOrEqualTo: r.to);
    return q.snapshots(includeMetadataChanges: true).map((snap) => [
          for (final d in snap.docs)
            if (TimePunchEdit.fromFirestore(d.id, d.data(),
                    pending: d.metadata.hasPendingWrites)
                case final e?)
              e
        ]);
  }

  // ── 押す ───────────────────────────────────────────────

  /// 押した端末の種類
  static PunchSource get currentSource =>
      AccountSession.instance.isPersonal ? PunchSource.personal : PunchSource.shared;

  /// 記録に残す「誰が」: 個人アカウントは本人。共用の端末は押した職員
  static AuditStamp stampFor(Staff staff) {
    if (AccountSession.instance.isPersonal) {
      final s = StaffSession.instance.stamp;
      if (s != null) return s;
    }
    return AuditStamp(staffId: staff.id, staffName: staff.name);
  }

  /// 押す。[current] はその職員の今の状態（無ければ未出勤）。
  /// 個人アカウントは本人の分しか押せない（ルールでも断る）
  PunchResult punch(
    Staff staff,
    PunchKind kind, {
    StaffPresence? current,
    int? breakMinutes,
    required int noOutHours,
  }) {
    if (AccountSession.instance.isPersonal &&
        AccountSession.instance.staffId != staff.id) {
      throw StateError('自分の分だけ押せます');
    }
    final t = now();
    final today = dateKeyOf(t);
    final before = current ?? StaffPresence.offOf(staff.id, staff.name);
    final stale = before.isStale(t, noOutHours: noOutHours) ? before : null;
    // 退勤・休憩は、今の勤務の日（出勤を押した日）に入れる。出勤は今日
    final workDate = kind == PunchKind.clockIn
        ? today
        : (before.workDate ?? today);
    final ref = _punches.doc();
    final punch = TimePunch(
      id: ref.id,
      staffId: staff.id,
      staffName: staff.name,
      workDate: workDate,
      kind: kind,
      deviceAt: t,
      source: currentSource,
      breakMinutes: kind == PunchKind.clockOut ? breakMinutes : null,
    );
    final base = StaffPresence(
      staffId: staff.id,
      staffName: staff.name,
      state: before.state,
      workDate: before.workDate,
      inAt: before.inAt,
      breakStartAt: before.breakStartAt,
      outAt: before.outAt,
      sessionKey: before.sessionKey,
    );
    final after = base.after(kind, t, ref.id, today);
    _write(punch, after, stampFor(staff), what: '出勤簿（${kind.label}）');
    return PunchResult(
      punchId: ref.id,
      kind: kind,
      at: t,
      before: before,
      after: after,
      staleBefore: kind == PunchKind.clockIn ? stale : null,
    );
  }

  /// 押した直後の取り消し（取り消しの記録を足し、今日の状態を前に戻す）
  void undo(Staff staff, PunchResult r) {
    final t = now();
    final ref = _punches.doc();
    final cancel = TimePunch(
      id: ref.id,
      staffId: staff.id,
      staffName: staff.name,
      workDate: r.after.workDate ?? dateKeyOf(t),
      kind: PunchKind.cancel,
      deviceAt: t,
      source: currentSource,
      voidsPunchId: r.punchId,
    );
    final back = StaffPresence(
      staffId: staff.id,
      staffName: staff.name,
      state: r.before.state,
      workDate: r.before.workDate,
      inAt: r.before.inAt,
      breakStartAt: r.before.breakStartAt,
      outAt: r.before.outAt,
      sessionKey: r.before.sessionKey,
      lastRefKind: 'punch',
      lastRefId: ref.id,
    );
    _write(cancel, back, stampFor(staff), what: '出勤簿（取り消し）');
  }

  void _write(TimePunch p, StaffPresence presence, AuditStamp s, {required String what}) {
    final b = FacilityContext.instance.db.batch();
    b.set(_punches.doc(p.id), {
      ...p.toFirestoreData(),
      'serverAt': FieldValue.serverTimestamp(),
      ...s.toCreateFields(),
    });
    b.set(_presence.doc(p.staffId), {...presence.toFirestoreData(), ...s.toFields()});
    DataErrors.send(b.commit(), what: what);
  }

  // ── 直す ───────────────────────────────────────────────

  /// 直せるか（本人の分は本人、ほかの職員の分は管理者。どちらも個人アカウント）
  static bool canEdit(String staffId) {
    final a = AccountSession.instance;
    if (!a.isPersonal) return false;
    return a.staffId == staffId || a.isAdmin;
  }

  /// 直しの記録を作る。[presence] を渡すと、今日の状態も同じ書き込みで直す
  /// （今の勤務の退勤を足したとき）
  Future<TimePunchEdit> addEdit(TimePunchEdit draft, {StaffPresence? presence}) async {
    if (!canEdit(draft.staffId)) throw StateError('直せるのは本人と管理者です');
    final s = await StaffSession.instance.requireStamp();
    final ref = _edits.doc();
    final role = AccountSession.instance.staffId == draft.staffId
        ? TimePunchEdit.roleSelf
        : TimePunchEdit.roleAdmin;
    final e = TimePunchEdit(
      id: ref.id,
      staffId: draft.staffId,
      staffName: draft.staffName,
      workDate: draft.workDate,
      action: draft.action,
      punchKind: draft.punchKind,
      at: draft.at,
      targetId: draft.targetId,
      targetKind: draft.targetKind,
      breakMinutes: draft.breakMinutes,
      leaveKind: draft.leaveKind,
      before: draft.before,
      after: draft.after,
      reason: draft.reason,
      byRole: role,
      byStaffName: s.staffName,
    );
    final b = FacilityContext.instance.db.batch();
    b.set(ref, {...e.toFirestoreData(), ...s.toCreateFields()});
    if (presence != null) {
      b.set(_presence.doc(draft.staffId), {
        ...presence.copyWith(lastRefKind: 'edit', lastRefId: ref.id).toFirestoreData(),
        ...s.toFields(),
      });
    }
    DataErrors.send(b.commit(), what: '出勤簿の直し（${draft.action.label}）');
    return e;
  }
}
