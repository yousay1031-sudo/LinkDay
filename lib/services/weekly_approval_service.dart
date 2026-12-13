import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';

import '../data/audit.dart' show AuditStamp, readTimestamp;
import '../data/facility_context.dart';
import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/weekly_schedule.dart';
import '../models/weekly_submission.dart';
import '../data/fs_values.dart';
import '../utils/clock_time.dart';
import '../utils/week_util.dart';
import 'customer_service.dart';
import 'school_service.dart';
import 'settings_service.dart';
import 'weekly_schedule_service.dart';
import 'weekly_submission_service.dart';

/// その日の申請で、予定がどう変わるか
enum ApprovalChange {
  /// 予定が無い・お休み → 利用（足す）
  add('足す'),

  /// 利用 → お休み（休む）
  rest('休む'),

  /// 利用のまま、お迎えの時刻が変わる
  time('時刻が変わる'),

  /// 利用のまま、お迎え先だけが変わる（2026-12-13）
  place('お迎え先が変わる'),

  /// 変わらない
  none('変わらない');

  const ApprovalChange(this.label);
  final String label;
}

/// 日ごとの注意（段3-B）
enum ApprovalWarning {
  /// 承認すると定員を超える（赤）
  overCapacity('定員を超える'),

  /// 契約していない曜日（児童の定期利用曜日に無い）
  notContracted('契約していない曜日'),

  /// 職員が手で変えた予定と違う
  staffChanged('職員が変更済み');

  const ApprovalWarning(this.label);
  final String label;
}

/// 承認の画面の 1 日
@immutable
class ApprovalDayView {
  final DateTime date;
  final String dateKey;

  /// 保護者の申請（無ければ null）
  final WeeklySubmissionDay? request;

  /// 今の予定（無ければ null）
  final ScheduleEntry? entry;

  /// 今の予定の文（「予定なし」「お休み」「利用（お迎え 14:40）」）
  final String currentText;

  /// 今の予定のお迎え先（予定に無ければ、その日に使われるお迎え先。児童が見つからなければ null）
  final PickupChoice? currentPickup;

  /// 申請どおりに承認すると、お迎え先が変わる（申請に場所があり、今の予定と違う）
  final bool placeChanged;

  /// 申請どおりに承認したときに入れる内容
  final WeeklyDayDecision? proposed;
  final ApprovalChange change;
  final Set<ApprovalWarning> warnings;

  /// 今の申請で決めた内容（まだなら null）
  final WeeklyDayDecision? decided;

  /// 出し直しの前に承認した内容（無ければ null）
  final WeeklyDayDecision? previous;

  /// その日の利用の人数（承認したあと）と定員
  final int countAfter;
  final int capacity;

  const ApprovalDayView({
    required this.date,
    required this.dateKey,
    required this.request,
    required this.entry,
    required this.currentText,
    this.currentPickup,
    this.placeChanged = false,
    required this.proposed,
    required this.change,
    required this.warnings,
    required this.decided,
    required this.previous,
    required this.countAfter,
    required this.capacity,
  });

  /// まとめての承認に入れる（まだ決めていない・申請がある・注意が無い）
  bool get bulkOk => decided == null && proposed != null && warnings.isEmpty;

  /// 出し直しで、前の承認と申請が違う
  bool get changedSincePrevious {
    final p = previous, r = request;
    if (p == null || r == null) return false;
    if (p.skipped) return true;
    return p.use != r.use ||
        p.typeId != r.typeId ||
        p.time != r.time ||
        (r.use && r.pickup != null && p.pickup != r.pickup);
  }
}

/// 承認の画面の 1 人分
@immutable
class ApprovalChildView {
  final WeeklySubmission submission;
  final Customer? customer;
  final String name;
  final List<ApprovalDayView> days;
  const ApprovalChildView(this.submission, this.customer, this.name, this.days);

  WeeklySubmissionState get state => submission.approvalState;
  int get undecided => days.where((d) => d.decided == null && d.request != null).length;
  int get warningCount => days.where((d) => d.decided == null && d.warnings.isNotEmpty).length;
  int get bulkCount => days.where((d) => d.bulkOk).length;
}

/// 承認の結果
@immutable
class ApprovalOutcome {
  /// 決めた日の数（すでに同じ内容で決まっていた日は数えない）
  final int decidedDays;

  /// ほかの職員が先に違う内容で決めた・出し直された（決めなかった）児童の名前
  final List<String> conflicts;

  /// 知らせの結果（送らなかったときは null）
  final WeeklyNoticeResult? notice;

  const ApprovalOutcome(this.decidedDays, this.conflicts, this.notice);
}

/// 保護者への知らせの結果
@immutable
class WeeklyNoticeResult {
  final int sent;
  final int stopped;
  final bool disabled;
  final String? error;
  const WeeklyNoticeResult({this.sent = 0, this.stopped = 0, this.disabled = false, this.error});

  /// 画面に出す文（知らせの要らないときは null）
  String? get message {
    if (error != null) return '保護者への知らせを送れませんでした（$error）。承認は済んでいます';
    if (stopped > 0) {
      return 'LINE の月の上限のため、保護者への知らせを $stopped通 送れませんでした。承認は済んでいます';
    }
    if (disabled) return null;
    if (sent > 0) return '見送り・直しを保護者に知らせました（$sent通）';
    return null;
  }
}

/// ほかの職員が先に決めた・出し直された
class WeeklyApprovalConflict implements Exception {
  final String message;
  const WeeklyApprovalConflict(this.message);
  @override
  String toString() => message;
}

/// 週の申請の承認（段3-B。2026-12-10）
///
///  - 承認の画面の中身: 日ごとに申請・今の予定・違い（足す・休む・時刻が変わる）・注意
///    （定員を超える・契約していない曜日・職員が変更済み。遅れは児童ごと）。
///  - 承認: 1 つの transaction で、申請（weeklySubmissions）の承認の欄と、予定（scheduleEntries）を書く。
///    同じ日を 2 人が同時に決めても、二重に入らず、違う内容なら後の人は断られる。
///    使う日は利用（契約していない曜日は「追加」）、使わない日は「お休み」。見送りは予定を変えない。
///    お迎えの時刻は「保護者の申請」（[PickupTimeSource.guardian]。手で入れた時刻と同じ強さ）。
///    担当者の欄は「保護者の申請（承認：職員名）」。
///  - すべての日を決め、見送りか直しがあれば、Functions の weeklyApprovalNotice で保護者へ知らせる
///    （保護者ごとに 1 通。月の上限で止まっても承認はそのまま）。
class WeeklyApprovalService {
  WeeklyApprovalService._();
  static final WeeklyApprovalService instance = WeeklyApprovalService._();

  static const String functionsRegion = 'asia-northeast1';

  /// 予定の担当者の欄
  static String scheduleStaffName(String staffName) => '保護者の申請（承認：$staffName）';

  /// 保護者への知らせ（テストで差し替える。既定は Functions の weeklyApprovalNotice）
  static Future<Map<String, dynamic>> Function(String weekKey, List<String> customerIds)
      noticeCaller = _callNotice;

  // ── 画面の中身 ──────────────────────────────────────────────

  /// その週の月〜土
  static List<DateTime> daysOf(String weekKey) {
    final m = WeekUtil.weekStartFromKey(weekKey);
    return [for (var i = 0; i < 6; i++) DateTime(m.year, m.month, m.day + i)];
  }

  /// 申請どおりに承認したときに入れる内容（お迎えの時刻は、時刻 → 型の下校時刻 + 迎えに行くまで。
  /// お迎え先は申請に場所があり、今も登録のある番号のときだけ）
  static WeeklyDayDecision proposedOf(WeeklySubmissionDay r, Customer? c,
      {WeeklyDecisionKind kind = WeeklyDecisionKind.approved}) {
    if (!r.use) return WeeklyDayDecision(decision: kind, use: false);
    final pk = usablePickup(c, r.pickup);
    return WeeklyDayDecision(
      decision: kind,
      use: true,
      typeId: r.typeId,
      typeName: r.typeName,
      time: r.time,
      pickupTime: pickupTimeOf(c, typeId: r.typeId, time: r.time),
      pickup: pk,
      pickupLabel: pk == null ? null : (r.pickupLabel ?? pickupPlaceLabel(c, pk)),
    );
  }

  /// 予定に入れられるお迎え先か（お迎えなし・児童に登録のある番号）。入れられなければ null
  static PickupChoice? usablePickup(Customer? c, PickupChoice? p) {
    if (p == null || c == null) return null;
    if (p.isNone) return p;
    return p.index! < c.transportLocations.length ? p : null;
  }

  /// お迎えの時刻（時刻があればそれ。型なら学校の表から。無ければ null）
  static String? pickupTimeOf(Customer? c, {String? typeId, String? time}) {
    final t = ClockTime.normalize(time);
    if (t != null) return t;
    if (typeId == null || c == null) return null;
    final s = SchoolService.instance.byName(c.school);
    return s?.pickupTimeOf(c.grade, typeId, SchoolService.instance.globalOffset);
  }

  /// 1 人分の画面の中身
  ApprovalChildView viewOf(WeeklySubmission sub) {
    final ws = WeeklyScheduleService.instance;
    final c = CustomerService.instance.getCustomerById(sub.customerId);
    final capacity = SettingsService.instance.getSettings().maxStudentsPerDay;
    final current = sub.currentApproval?.days ?? const <String, WeeklyDayDecision>{};
    final prev = sub.previousDecisions;
    final days = <ApprovalDayView>[];
    for (final date in daysOf(sub.weekKey)) {
      final key = dateOnlyToString(date)!;
      final r = sub.dayOf(key);
      final entry = ws.getAllEntriesForDate(date).where((e) => e.customerId == sub.customerId).firstOrNull;
      final active = entry != null && entry.status != ScheduleStatus.cancelled;
      final curPickup = active ? ws.pickupTimeFor(sub.customerId, entry, date).time : null;
      final currentText = entry == null
          ? '予定なし'
          : !active
              ? 'お休み'
              : curPickup == null
                  ? '利用'
                  : '利用（お迎え $curPickup）';
      final proposed = r == null ? null : proposedOf(r, c);
      // 今の予定のお迎え先（予定に無ければ、その日に使われるお迎え先＝前回・ふだん）
      final curPlace = c == null ? null : ws.pickupFor(c, entry, date);
      final placeChanged =
          r != null && r.use && proposed?.pickup != null && proposed!.pickup != curPlace;
      var change = ApprovalChange.none;
      if (r != null) {
        if (r.use && !active) {
          change = ApprovalChange.add;
        } else if (!r.use && active) {
          change = ApprovalChange.rest;
        } else if (r.use && proposed?.pickupTime != null && proposed!.pickupTime != curPickup) {
          change = ApprovalChange.time;
        } else if (placeChanged) {
          change = ApprovalChange.place;
        }
      }
      final activeCount = ws.getEntriesForDate(date).length;
      final countAfter = activeCount + (change == ApprovalChange.add ? 1 : 0) -
          (change == ApprovalChange.rest ? 1 : 0);
      final warnings = <ApprovalWarning>{};
      if (r != null && r.use) {
        if (countAfter > capacity) warnings.add(ApprovalWarning.overCapacity);
        if (c != null && !c.regularDays.contains(date.weekday)) {
          warnings.add(ApprovalWarning.notContracted);
        }
      }
      if (r != null && change != ApprovalChange.none && entry != null &&
          _staffEdited(entry, c, date) && !_matchesPrevious(entry, prev[key], curPickup)) {
        warnings.add(ApprovalWarning.staffChanged);
      }
      // お迎え先: 職員がその日の予定で選んだお迎え先と違う（時間割の入力の「お迎えなし」と、
      // 前に承認して入れたお迎え先は除く）。まとめての承認に入れない
      if (placeChanged && entry != null && entry.explicitPickup != null &&
          !(entry.noPickup && entry.pickupTimeSource == PickupTimeSource.schoolNone) &&
          prev[key]?.pickup != entry.explicitPickup) {
        warnings.add(ApprovalWarning.staffChanged);
      }
      days.add(ApprovalDayView(
        date: date,
        dateKey: key,
        request: r,
        entry: entry,
        currentText: currentText,
        currentPickup: curPlace,
        placeChanged: placeChanged,
        proposed: proposed,
        change: change,
        warnings: warnings,
        decided: current[key],
        previous: prev[key],
        countAfter: countAfter,
        capacity: capacity,
      ));
    }
    return ApprovalChildView(sub, c, c?.name ?? sub.customerName, days);
  }

  /// 職員が手で変えた予定か（自動で作った「通常」の予定から、状態か時刻を変えた）
  static bool _staffEdited(ScheduleEntry e, Customer? c, DateTime date) {
    if (e.pickupTimeSource == PickupTimeSource.manual ||
        e.pickupTimeSource == PickupTimeSource.cleared) {
      return true;
    }
    if (e.status == ScheduleStatus.additional) return true;
    if (e.status == ScheduleStatus.cancelled) return c == null || c.regularDays.contains(date.weekday);
    return false;
  }

  /// 今の予定が、前に承認して入れたものと同じか（それなら職員が変えたのではない）
  static bool _matchesPrevious(ScheduleEntry e, WeeklyDayDecision? p, String? curPickup) {
    if (p == null || p.skipped) return false;
    final active = e.status != ScheduleStatus.cancelled;
    if (p.use != active) return false;
    return !p.use || p.pickupTime == null || p.pickupTime == curPickup;
  }

  /// 承認の画面の一覧（その週の提出のある児童。注意の多い順ではなく、承認待ちが上・名前の順）
  List<ApprovalChildView> children() {
    final svc = WeeklySubmissionService.instance;
    final list = <ApprovalChildView>[];
    for (final r in svc.rows()) {
      final s = r.record;
      if (s == null || !s.isSubmitted || !r.state.hasRequest) continue;
      list.add(viewOf(s));
    }
    int rank(WeeklySubmissionState s) => s.waitingApproval ? 0 : 1;
    list.sort((a, b) {
      final x = rank(a.state).compareTo(rank(b.state));
      return x != 0 ? x : a.name.compareTo(b.name);
    });
    return list;
  }

  // ── 承認 ────────────────────────────────────────────────────

  /// 何日分かを決める（[decisions] は 日 → 決めた内容。[expected] は画面で見ていた決めた内容。
  /// 保存先がそれと違えば、同じ内容なら飛ばし、違う内容なら [WeeklyApprovalConflict]）。
  /// 担当者が必要。すべての日を決め、見送りか直しがあれば、保護者へ知らせる（[notify] が true のとき）。
  Future<ApprovalOutcome> decide(
    WeeklySubmission sub,
    Map<String, WeeklyDayDecision> decisions, {
    Map<String, WeeklyDayDecision?> expected = const {},
    bool notify = true,
  }) async {
    final stamp = await StaffSession.instance.requireStamp();
    final n = await _decideOne(sub, decisions, expected, stamp);
    WeeklyNoticeResult? notice;
    if (notify && n.$2) notice = await sendNotice(sub.weekKey, [sub.customerId]);
    return ApprovalOutcome(n.$1, const [], notice);
  }

  /// 注意の無い日をまとめて承認する（[children] の承認待ちの児童。定員を超える・契約していない曜日・
  /// 職員が変更済みの日は除く）。保護者への知らせは、知らせの要る児童をまとめて 1 回で送る。
  Future<ApprovalOutcome> approveClean(List<ApprovalChildView> children) async {
    final stamp = await StaffSession.instance.requireStamp();
    var total = 0;
    final conflicts = <String>[];
    final toNotify = <String>[];
    String? weekKey;
    for (final v in children) {
      final ok = v.days.where((d) => d.bulkOk).toList();
      if (ok.isEmpty) continue;
      weekKey = v.submission.weekKey;
      try {
        final r = await _decideOne(
          v.submission,
          {for (final d in ok) d.dateKey: d.proposed!},
          {for (final d in ok) d.dateKey: null},
          stamp,
        );
        total += r.$1;
        if (r.$2) toNotify.add(v.submission.customerId);
      } on WeeklyApprovalConflict {
        conflicts.add(v.name);
      }
    }
    final notice = toNotify.isEmpty || weekKey == null ? null : await sendNotice(weekKey, toNotify);
    return ApprovalOutcome(total, conflicts, notice);
  }

  /// 1 人分を 1 つの transaction で決める。戻り値は（決めた日の数、知らせが要るか）
  Future<(int, bool)> _decideOne(
    WeeklySubmission sub,
    Map<String, WeeklyDayDecision> decisions,
    Map<String, WeeklyDayDecision?> expected,
    AuditStamp stamp,
  ) async {
    final ws = WeeklyScheduleService.instance;
    final cs = CustomerService.instance;
    final c = cs.getCustomerById(sub.customerId);
    if (c == null) throw const WeeklyApprovalConflict('児童が見つかりません');
    // 週の予定が無ければ先に作る（定期利用曜日から。作らずに書くと、あとで自動作成に上書きされる）
    await ws.getOrCreateSchedule(WeekUtil.weekStartFromKey(sub.weekKey), cs.getAllCustomers());
    final ctx = FacilityContext.instance;
    final subRef = ctx.col(WeeklySubmission.collection).doc('${sub.weekKey}_${sub.customerId}');
    final entriesCol = ctx.col(FsPaths.scheduleEntries);
    final entryStamp =
        AuditStamp(staffId: stamp.staffId, staffName: scheduleStaffName(stamp.staffName));
    final total = daysOf(sub.weekKey).length;
    return ctx.db.runTransaction<(int, bool)>((tx) async {
      // 読む（transaction では書く前にすべて読む）
      final snap = await tx.get(subRef);
      final d = snap.data();
      if (d == null || d['status'] != 'submitted') {
        throw const WeeklyApprovalConflict('申請が見つかりません');
      }
      final revision = d['revision'] is num ? (d['revision'] as num).toInt() : 0;
      if (revision != sub.revision) {
        throw const WeeklyApprovalConflict('保護者が出し直しました。新しい申請を見直してください');
      }
      final existing = WeeklyApproval.read(d['approval'], readTime: readTimestamp);
      final same = existing != null && existing.revision == revision;
      final days = <String, WeeklyDayDecision>{...?(same ? existing.days : null)};
      final todo = <String, WeeklyDayDecision>{};
      for (final MapEntry(key: date, value: dec) in decisions.entries) {
        final had = days[date];
        if (had == dec) continue; // 同じ内容で決まっている（二重に入れない）
        if (had != expected[date]) {
          throw const WeeklyApprovalConflict('ほかの職員が先に決めました。画面を見直してください');
        }
        todo[date] = dec;
      }
      final entrySnaps = <String, DocumentSnapshot<Map<String, dynamic>>>{};
      for (final MapEntry(key: date, value: dec) in todo.entries) {
        if (dec.skipped) continue;
        final id = '${date}_${sub.customerId}';
        entrySnaps[date] = await tx.get(entriesCol.doc(id));
      }
      // 書く
      for (final MapEntry(key: date, value: dec) in todo.entries) {
        days[date] = dec;
        if (dec.skipped) continue;
        final day = dateOnlyFromString(date)!;
        final es = entrySnaps[date]!;
        final ref = entriesCol.doc(es.id);
        final cur = es.data();
        if (dec.use) {
          if (cur == null) {
            final times = ws.sameWeekTimesFor(c.id, day);
            tx.set(ref, {
              'date': date,
              'weekKey': sub.weekKey,
              'customerId': c.id,
              'customerName': c.name,
              'status': WeeklyScheduleService.useStatusFor(c, day).name,
              'plannedStartTime': times?.$1,
              'plannedEndTime': times?.$2,
              // お迎え先（2026-12-13）: 申請・職員の直しで決めたものがあれば入れる
              'transportLocationIndex': dec.pickup == null || dec.pickup!.isNone ? null : dec.pickup!.index,
              'noPickup': dec.pickup?.isNone ?? false,
              'note': null,
              'pickupTime': dec.pickupTime,
              'pickupTimeSource': dec.pickupTime == null ? null : PickupTimeSource.guardian,
              ...entryStamp.toCreateFields(),
            });
          } else {
            final up = <String, Object?>{};
            if (cur['status'] == ScheduleStatus.cancelled.name) {
              up['status'] = WeeklyScheduleService.useStatusFor(c, day).name;
            }
            if (dec.pickupTime != null) {
              up['pickupTime'] = dec.pickupTime;
              up['pickupTimeSource'] = PickupTimeSource.guardian;
              // 時間割の入力で「お迎えなし」にしていた予定は戻す（職員が選んだお迎えなしはそのまま）
              if (cur['noPickup'] == true && cur['pickupTimeSource'] == PickupTimeSource.schoolNone) {
                up['noPickup'] = false;
              }
            }
            // お迎え先（2026-12-13）: 決めたものがあれば、その日のお迎え先を変える（お迎えなしを含む）。
            // 無い（申請に場所が無い）ときは、予定のお迎え先を変えない
            final pk = dec.pickup;
            if (pk != null) {
              up['transportLocationIndex'] = pk.isNone ? null : pk.index;
              up['noPickup'] = pk.isNone;
            }
            tx.update(ref, {...up, ...entryStamp.toFields()});
          }
        } else if (cur != null && cur['status'] != ScheduleStatus.cancelled.name) {
          tx.update(ref, {'status': ScheduleStatus.cancelled.name, ...entryStamp.toFields()});
        }
      }
      final (state, complete, notifyNeeded) = WeeklyApproval.stateOf(days, total);
      Map<String, Object?>? previous;
      int? previousRevision;
      if (existing != null && !same) {
        previous = {
          for (final e in {...?existing.previous, ...existing.days}.entries) e.key: e.value.toFields(),
        };
        previousRevision = existing.revision;
      } else if (same) {
        previous = existing.previous == null
            ? null
            : {for (final e in existing.previous!.entries) e.key: e.value.toFields()};
        previousRevision = existing.previousRevision;
      }
      tx.update(subRef, {
        'approval': {
          'revision': revision,
          'days': {for (final e in days.entries) e.key: e.value.toFields()},
          'previous': previous,
          'previousRevision': previousRevision,
          'state': state,
          'complete': complete,
          'notify': notifyNeeded,
          'decidedAt': FieldValue.serverTimestamp(),
          'staffId': stamp.staffId,
          'staffName': stamp.staffName,
        },
        ...stamp.toFields(),
      });
      return (todo.length, complete && notifyNeeded && todo.isNotEmpty);
    });
  }

  // ── 保護者への知らせ ────────────────────────────────────────

  /// 見送り・直しを保護者へ知らせる（Functions。所属・設定・送り済みを確かめる）
  Future<WeeklyNoticeResult> sendNotice(String weekKey, List<String> customerIds) async {
    try {
      final r = await noticeCaller(weekKey, customerIds);
      int n(Object? v) => v is num ? v.toInt() : 0;
      return WeeklyNoticeResult(sent: n(r['sent']), stopped: n(r['stopped']), disabled: r['disabled'] == true);
    } on FirebaseFunctionsException catch (e) {
      return WeeklyNoticeResult(error: e.message ?? e.code);
    } catch (e) {
      return const WeeklyNoticeResult(error: '通信を確かめてください');
    }
  }

  static Future<Map<String, dynamic>> _callNotice(String weekKey, List<String> customerIds) async {
    final callable = FirebaseFunctions.instanceFor(region: functionsRegion).httpsCallable(
      'weeklyApprovalNotice',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 60)),
    );
    final res = await callable.call<dynamic>({'weekKey': weekKey, 'customerIds': customerIds});
    final d = res.data;
    return d is Map ? Map<String, dynamic>.from(d) : const {};
  }

  @visibleForTesting
  static void resetForTest() => noticeCaller = _callNotice;
}
