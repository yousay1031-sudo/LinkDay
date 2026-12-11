import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';

import '../data/audit.dart' show readTimestamp;
import '../data/data_errors.dart';
import '../data/facility_context.dart';
import '../models/weekly_submission.dart';
import '../utils/week_util.dart';
import 'customer_service.dart';
import 'line_service.dart';

/// 手での送り直しの結果
@immutable
class WeeklyResendResult {
  final int sent;
  final int skipped;
  final int stopped;
  const WeeklyResendResult({this.sent = 0, this.skipped = 0, this.stopped = 0});

  String get message {
    if (sent > 0) return '知らせを送り直しました（$sent通）';
    if (skipped > 0) return '今日はもう送り直しています（保護者 1 人につき 1 日 1 回まで）';
    if (stopped > 0) return 'LINE の月の上限のため送れませんでした';
    return '送れませんでした';
  }
}

/// 週の提出状況（段3-A。2026-12-10）
///
///  - facilities/{f}/weeklySubmissions（週ごと。Functions が書く）と weeklyRequests/{週} を購読する。
///  - 一覧: その週の在籍の児童と、記録のある児童を合わせて、未提出／提出済み（承認待ち）／LINE 未連携。
///    期日を過ぎた未提出は上にまとめる（画面で赤）。
///  - 未提出の保護者へ、手で知らせを送り直す（Functions の weeklyResend。1 人 1 日 1 回まで）。
///  - ホームの「未提出 N名」: 最後の再送（日曜）のあと、または期日のあとに出す。
class WeeklySubmissionService extends ChangeNotifier {
  WeeklySubmissionService._();
  static final WeeklySubmissionService instance = WeeklySubmissionService._();

  /// 時計（テストで差し替える）
  static DateTime Function() now = DateTime.now;

  /// 手での送り直し（テストで差し替える。既定は Functions の weeklyResend）
  static Future<Map<String, dynamic>> Function(String customerId) resendCaller = _callResend;

  static const String functionsRegion = 'asia-northeast1';
  static const String colRequests = 'weeklyRequests';

  final Map<String, WeeklySubmission> _records = {};
  StreamSubscription<Object?>? _sub;
  StreamSubscription<Object?>? _reqSub;
  String? _weekKey;
  DateTime? _finalReminderAt;
  bool _attached = false;
  bool get isAttached => _attached;

  /// 依頼の対象の週（今の週の次の週）の月曜
  DateTime get targetMonday =>
      WeekUtil.nextWeekStart(WeekUtil.weekStartFromDate(now()));

  String get targetWeekKey => WeekUtil.weekKeyFromDate(targetMonday);

  /// 表示中の週（既定は依頼の対象の週）
  String get weekKey => _weekKey ?? targetWeekKey;
  DateTime get monday => WeekUtil.weekStartFromKey(weekKey);

  Future<void> attach({Duration timeout = const Duration(seconds: 10)}) async {
    await detach();
    _attached = true;
    final first = Completer<void>();
    _subscribe(targetWeekKey, first);
    await first.future.timeout(timeout, onTimeout: () {});
  }

  /// 表示する週を変える（前の週・次の週）
  Future<void> showWeek(String weekKey) async {
    if (!_attached || weekKey == _weekKey) return;
    final first = Completer<void>();
    _subscribe(weekKey, first);
    notifyListeners();
    await first.future.timeout(const Duration(seconds: 10), onTimeout: () {});
  }

  // ── 開いている画面の数（2026-12-11） ─────────────────────────
  //
  // 提出状況・承認の画面は、週間利用計画で表示している週を開ける。画面をすべて閉じたら
  // 依頼の対象の週に戻す（ホームの帯と週間利用計画のボタンの人数は、依頼の対象の週の分）。
  int _views = 0;

  /// 提出状況・承認の画面を開いた（weekKey を渡すとその週を出す）
  void openView([String? key]) {
    _views++;
    if (key == null) return;
    // 画面を作っている途中に知らせを出さないように、あとで切り替える
    scheduleMicrotask(() {
      if (_attached && key != _weekKey) showWeek(key);
    });
  }

  /// 提出状況・承認の画面を閉じた
  void closeView() {
    if (_views > 0) _views--;
    scheduleMicrotask(() {
      if (_views == 0 && _attached && _weekKey != targetWeekKey) showWeek(targetWeekKey);
    });
  }

  void _subscribe(String key, Completer<void> first) {
    _sub?.cancel();
    _reqSub?.cancel();
    _records.clear();
    _finalReminderAt = null;
    _weekKey = key;
    final ctx = FacilityContext.instance;
    _sub = ctx
        .col(WeeklySubmission.collection)
        .where('weekKey', isEqualTo: key)
        .snapshots()
        .listen((snap) {
      for (final ch in snap.docChanges) {
        if (ch.type == DocumentChangeType.removed) {
          _records.remove(ch.doc.data()?['customerId'] ?? ch.doc.id);
          continue;
        }
        final d = ch.doc.data();
        if (d == null) continue;
        final r = WeeklySubmission.fromFirestore(ch.doc.id, d, readTime: readTimestamp);
        if (r != null) _records[r.customerId] = r;
      }
      if (!first.isCompleted) first.complete();
      notifyListeners();
    }, onError: (Object e) {
      if (!first.isCompleted) first.complete();
      DataErrors.report('週の提出状況を読み込めませんでした（${DataErrors.describe(e)}）');
    });
    _reqSub = ctx.col(colRequests).doc(key).snapshots().listen((snap) {
      _finalReminderAt = readTimestamp(snap.data()?['finalReminderAt']);
      notifyListeners();
    }, onError: (Object e) {});
  }

  Future<void> detach() async {
    await _sub?.cancel();
    await _reqSub?.cancel();
    _sub = null;
    _reqSub = null;
    _records.clear();
    _finalReminderAt = null;
    _weekKey = null;
    _attached = false;
    _views = 0;
  }

  // ── 読み取り ────────────────────────────────────────────────

  WeeklySubmission? recordOf(String customerId) => _records[customerId];

  /// その週の提出を 1 回だけ読む（時間割の入力の「申請をこの行に使う」。購読中の週ならそれを使う）
  Future<Map<String, WeeklySubmission>> fetchWeek(String key) async {
    if (_attached && key == _weekKey) return Map.of(_records);
    final snap = await FacilityContext.instance
        .col(WeeklySubmission.collection)
        .where('weekKey', isEqualTo: key)
        .get();
    return {
      for (final d in snap.docs)
        if (WeeklySubmission.fromFirestore(d.id, d.data(), readTime: readTimestamp) case final r?)
          r.customerId: r,
    };
  }

  /// 週の依頼を使う設定か（自動送信と週の依頼の両方）
  bool get enabled {
    final a = LineService.instance.automation;
    return a.enabled && a.weeklyEnabled;
  }

  /// 表示中の週の期日（その前の週の、設定の曜日と時刻。Functions の deadlineOf と同じ）
  DateTime get deadline {
    final dl = LineService.instance.automation.weeklyDeadline;
    final prevMonday = WeekUtil.previousWeekStart(monday);
    final hm = dl.time.split(':');
    final day = prevMonday.add(Duration(days: dl.weekday - 1));
    return DateTime(day.year, day.month, day.day, int.parse(hm[0]), int.parse(hm[1]));
  }

  bool get deadlinePassed => now().isAfter(deadline);

  /// 最後の再送（日曜）を送った時刻
  DateTime? get finalReminderAt => _finalReminderAt;

  static const _order = [
    WeeklySubmissionState.overdue,
    WeeklySubmissionState.notSubmitted,
    WeeklySubmissionState.resubmitted,
    WeeklySubmissionState.submitted,
    WeeklySubmissionState.partial,
    WeeklySubmissionState.skipped,
    WeeklySubmissionState.approved,
    WeeklySubmissionState.notLinked,
  ];

  /// 一覧（在籍の児童 + 記録のある児童）。期日を過ぎた未提出が上
  List<WeeklySubmissionRow> rows() {
    final cs = CustomerService.instance;
    final ids = <String>{
      for (final c in cs.getAllCustomers())
        if (c.isActive) c.id,
      ..._records.keys,
    };
    final passed = deadlinePassed;
    final out = <WeeklySubmissionRow>[];
    for (final id in ids) {
      final rec = _records[id];
      final c = cs.getCustomerById(id);
      final WeeklySubmissionState state;
      if (rec != null && rec.isSubmitted) {
        state = rec.approvalState;
      } else if (_linked(id)) {
        state = passed ? WeeklySubmissionState.overdue : WeeklySubmissionState.notSubmitted;
      } else {
        state = WeeklySubmissionState.notLinked;
      }
      out.add(WeeklySubmissionRow(
        customerId: id,
        name: c?.name ?? rec?.customerName ?? '',
        state: state,
        record: rec,
      ));
    }
    out.sort((a, b) {
      final s = _order.indexOf(a.state).compareTo(_order.indexOf(b.state));
      return s != 0 ? s : a.name.compareTo(b.name);
    });
    return out;
  }

  bool _linked(String id) {
    final st = LineService.instance.statusOf(id);
    return st != null && st.linked && st.activeCount > 0;
  }

  int countOf(WeeklySubmissionState s) => rows().where((r) => r.state == s).length;

  /// ホームの「未提出 N名」: 依頼の対象の週で、最後の再送のあと（または期日のあと）も未提出の人数。
  /// 出さないときは 0
  /// ホームの「承認待ち N名」（段3-B）: 表示中の週で、承認待ち（出し直しを含む）の人数
  int get pendingApprovalCount =>
      rows().where((r) => r.state.waitingApproval).length;

  /// 表示中の週の人数（ホームの帯・週間利用計画のボタン）: 依頼した人（LINE 連携あり。提出のある人を含む）、
  /// 提出した人、未提出の人
  ({int requested, int submitted, int unsubmitted, int pending}) get counts {
    var requested = 0, submitted = 0, unsubmitted = 0, pending = 0;
    for (final r in rows()) {
      if (r.state != WeeklySubmissionState.notLinked) requested++;
      if (r.state.hasRequest) submitted++;
      if (r.state == WeeklySubmissionState.notSubmitted ||
          r.state == WeeklySubmissionState.overdue) {
        unsubmitted++;
      }
      if (r.state.waitingApproval) pending++;
    }
    return (requested: requested, submitted: submitted, unsubmitted: unsubmitted, pending: pending);
  }

  /// ホームの帯・週間利用計画のボタンを出すか: 週の依頼を使う設定のとき。
  /// 使わない設定でも、承認待ちが残っていれば出す（使っていない事業所には何も出さない）
  bool get showEntries => enabled || (weekKey == targetWeekKey && pendingApprovalCount > 0);

  int get homeUnsubmittedCount {
    if (!enabled || weekKey != targetWeekKey) return 0;
    if (_finalReminderAt == null && !deadlinePassed) return 0;
    return rows()
        .where((r) =>
            r.state == WeeklySubmissionState.notSubmitted ||
            r.state == WeeklySubmissionState.overdue)
        .length;
  }

  // ── 手での送り直し ──────────────────────────────────────────

  /// 未提出の保護者へ知らせを送り直す（Functions が所属・設定・1 日 1 回を確かめる）
  Future<WeeklyResendResult> resend(String customerId) async {
    final r = await resendCaller(customerId);
    int n(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
    return WeeklyResendResult(sent: n(r['sent']), skipped: n(r['skipped']), stopped: n(r['stopped']));
  }

  static Future<Map<String, dynamic>> _callResend(String customerId) async {
    final callable = FirebaseFunctions.instanceFor(region: functionsRegion).httpsCallable(
      'weeklyResend',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
    );
    final res = await callable.call<dynamic>({'customerId': customerId});
    final d = res.data;
    return d is Map ? Map<String, dynamic>.from(d) : const {};
  }

  /// 送り直しの失敗の文（Functions の文をそのまま出す）
  static String describeError(Object e) {
    if (e is FirebaseFunctionsException) return e.message ?? '送れませんでした（${e.code}）';
    return '送れませんでした。通信を確かめて、もう一度お試しください。';
  }

  @visibleForTesting
  static void resetForTest() {
    now = DateTime.now;
    resendCaller = _callResend;
  }
}

/// 期日などの表示（'12/13（日）21:00'）
String weeklyDateTimeLabel(DateTime d) =>
    '${d.month}/${d.day}（${WeekUtil.dayOfWeekJp(d.weekday)}）'
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
