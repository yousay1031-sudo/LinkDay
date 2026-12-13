import 'package:flutter/foundation.dart';

import 'customer.dart';
import 'pickup_choice.dart';

/// 週の提出（段3-A。2026-12-10）。facilities/{f}/weeklySubmissions/{週}_{児童}。
///
/// 保護者の入力ページ（LIFF）から Functions（functions/src/weeklyRequest.ts）が書く「申請」。
/// 段3-B: 職員は承認の欄（approval）だけを担当者の記録付きで書ける（承認した日を予定に入れる）。
/// 結果の知らせの記録（resultNotice）は Functions が書く。
enum WeeklySubmissionState {
  /// 期日を過ぎた未提出（一覧の上にまとめて赤で出す）
  overdue('未提出（期日を過ぎた）'),

  /// 未提出
  notSubmitted('未提出'),

  /// 提出済み（承認待ち。まだ決めていない日がある）
  submitted('提出済み（承認待ち）'),

  /// 承認のあとに保護者が出し直した（承認待ちに戻る。前に入れた予定はそのまま）
  resubmitted('出し直し（承認待ち）'),

  /// すべての日を決め、見送りの日と承認の日がある
  partial('一部承認'),

  /// すべての日を承認した（直した日を含む）
  approved('承認済み'),

  /// すべての日を見送った
  skipped('見送り'),

  /// LINE とつながっていない（依頼を送らない）
  notLinked('LINE 未連携');

  const WeeklySubmissionState(this.label);
  final String label;

  /// 承認待ち（出し直しを含む）
  bool get waitingApproval => this == submitted || this == resubmitted;

  /// 承認の画面に出す（提出がある）
  bool get hasRequest => waitingApproval || this == partial || this == approved || this == skipped;
}

/// お迎え場所の保存の値（2026-12-13）: 場所の番号（Customer.transportLocations の番号）か 'none'（お迎えなし）。
/// 無い（null）は「指定なし」（古い入力ページの申請・選ぶ欄を出さない児童）
Object? pickupToField(PickupChoice? p) => p == null ? null : (p.isNone ? 'none' : p.index);

PickupChoice? pickupFromField(Object? v) {
  if (v == 'none') return const PickupChoice.none();
  if (v is int && v >= 0) return PickupChoice.location(v);
  if (v is num && v >= 0 && v == v.roundToDouble()) return PickupChoice.location(v.toInt());
  return null;
}

/// お迎え場所の表示（職員の画面。場所の呼び名、無ければ「送迎場所N」。今は登録の無い番号は写しの呼び名に印）
String pickupPlaceLabel(Customer? c, PickupChoice p, {String? snapshot}) {
  if (p.isNone) return PickupChoice.noneLabel;
  final i = p.index!;
  if (c != null && i < c.transportLocations.length) return c.transportPlaceName(i);
  return '${snapshot ?? '送迎場所${i + 1}'}（今は登録が無い）';
}

/// 提出の 1 日（使う／使わないと時間割）
@immutable
class WeeklySubmissionDay {
  final String date;
  final bool use;
  final String? typeId;
  final String? typeName;

  /// 保護者が入れたお迎えの時刻（型を選んだときは null）
  final String? time;

  /// 保護者が選んだお迎え場所（2026-12-13。null は「指定なし」＝予定のお迎え先を変えない）
  final PickupChoice? pickup;

  /// 申請したときの場所の呼び名の写し（保護者のページの呼び名。無ければ null）
  final String? pickupLabel;
  const WeeklySubmissionDay(
      {required this.date,
      required this.use,
      this.typeId,
      this.typeName,
      this.time,
      this.pickup,
      this.pickupLabel});

  /// 一覧・詳しくの文
  String get text {
    if (!use) return '使わない';
    if (typeName != null && typeName!.isNotEmpty) return '使う・$typeName';
    if (time != null && time!.isNotEmpty) return '使う・お迎え $time';
    return '使う（時間割は施設にお任せ）';
  }

  static WeeklySubmissionDay? read(Object? x) {
    if (x is! Map || x['date'] is! String) return null;
    String? s(Object? v) => v is String && v.isNotEmpty ? v : null;
    return WeeklySubmissionDay(
      date: x['date'] as String,
      use: x['use'] == true,
      typeId: s(x['typeId']),
      typeName: s(x['typeName']),
      time: s(x['time']),
      pickup: x['use'] == true ? pickupFromField(x['pickup']) : null,
      pickupLabel: s(x['pickupLabel']),
    );
  }
}

/// 承認で決めた 1 日（段3-B）
enum WeeklyDecisionKind {
  /// 申請どおり承認
  approved,

  /// 職員が直して承認
  modified,

  /// 見送り（予定は変えない）
  skipped;

  static WeeklyDecisionKind? read(Object? v) {
    for (final k in values) {
      if (k.name == v) return k;
    }
    return null;
  }

  String get label => switch (this) {
        approved => '承認',
        modified => '直して承認',
        skipped => '見送り',
      };
}

@immutable
class WeeklyDayDecision {
  final WeeklyDecisionKind decision;
  final bool use;
  final String? typeId;
  final String? typeName;

  /// 保護者の（または職員が直した）お迎えの時刻
  final String? time;

  /// 予定に入れたお迎えの時刻（型なら下校時刻 + 迎えに行くまでの分。入れなかったら null）
  final String? pickupTime;

  /// 予定に入れたお迎え先（2026-12-13。null は予定のお迎え先を変えない）
  final PickupChoice? pickup;

  /// そのお迎え先の呼び名の写し（保護者への知らせに使う）
  final String? pickupLabel;

  const WeeklyDayDecision({
    required this.decision,
    required this.use,
    this.typeId,
    this.typeName,
    this.time,
    this.pickupTime,
    this.pickup,
    this.pickupLabel,
  });

  bool get skipped => decision == WeeklyDecisionKind.skipped;

  Map<String, Object?> toFields() => {
        'decision': decision.name,
        'use': use,
        'typeId': typeId,
        'typeName': typeName,
        'time': time,
        'pickupTime': pickupTime,
        // お迎え先は決めたときだけ書く（今までの承認と同じ形を保つ）
        if (pickup != null) 'pickup': pickupToField(pickup),
        if (pickup != null) 'pickupLabel': pickupLabel,
      };

  static WeeklyDayDecision? read(Object? x) {
    if (x is! Map) return null;
    final k = WeeklyDecisionKind.read(x['decision']);
    if (k == null) return null;
    String? s(Object? v) => v is String && v.isNotEmpty ? v : null;
    return WeeklyDayDecision(
      decision: k,
      use: x['use'] == true,
      typeId: s(x['typeId']),
      typeName: s(x['typeName']),
      time: s(x['time']),
      pickupTime: s(x['pickupTime']),
      pickup: pickupFromField(x['pickup']),
      pickupLabel: s(x['pickupLabel']),
    );
  }

  /// 決めた内容の文（見送りは申請の内容を使わない）
  String get text {
    if (skipped) return '見送り';
    if (!use) return 'お休み';
    final t = typeName != null ? '・$typeName' : '';
    final p = pickupTime ?? time;
    return p != null ? '利用$t（お迎え $p）' : '利用$t';
  }

  @override
  bool operator ==(Object other) =>
      other is WeeklyDayDecision &&
      other.decision == decision &&
      other.use == use &&
      other.typeId == typeId &&
      other.time == time &&
      other.pickupTime == pickupTime &&
      other.pickup == pickup;

  @override
  int get hashCode => Object.hash(decision, use, typeId, time, pickupTime, pickup);
}

/// 職員の承認（段3-B。approval の欄）
@immutable
class WeeklyApproval {
  /// どの申請（revision）への承認か
  final int revision;
  final Map<String, WeeklyDayDecision> days;

  /// 前の申請への承認（出し直しの前に決めた日。違いを出すため）
  final Map<String, WeeklyDayDecision>? previous;
  final int? previousRevision;

  /// pending / approved / partial / skipped
  final String state;
  final bool complete;

  /// 見送りか直しがあり、すべての日を決めた（保護者へ知らせる）
  final bool notify;
  final DateTime? decidedAt;
  final String staffName;

  const WeeklyApproval({
    required this.revision,
    required this.days,
    this.previous,
    this.previousRevision,
    required this.state,
    required this.complete,
    required this.notify,
    this.decidedAt,
    required this.staffName,
  });

  static Map<String, WeeklyDayDecision> _days(Object? v) => {
        if (v is Map)
          for (final e in v.entries)
            if (e.key is String && WeeklyDayDecision.read(e.value) != null)
              e.key as String: WeeklyDayDecision.read(e.value)!,
      };

  static WeeklyApproval? read(Object? v, {required DateTime? Function(Object?) readTime}) {
    if (v is! Map || v['revision'] is! num) return null;
    return WeeklyApproval(
      revision: (v['revision'] as num).toInt(),
      days: _days(v['days']),
      previous: v['previous'] is Map ? _days(v['previous']) : null,
      previousRevision: v['previousRevision'] is num ? (v['previousRevision'] as num).toInt() : null,
      state: v['state'] is String ? v['state'] as String : 'pending',
      complete: v['complete'] == true,
      notify: v['notify'] == true,
      decidedAt: readTime(v['decidedAt']),
      staffName: v['staffName'] is String ? v['staffName'] as String : '',
    );
  }

  /// 決めた日から状態を求める（[total] はその週の日数）
  static (String state, bool complete, bool notify) stateOf(
      Map<String, WeeklyDayDecision> days, int total) {
    final complete = days.length >= total;
    if (!complete) return ('pending', false, false);
    final skipped = days.values.where((d) => d.skipped).length;
    final notify = days.values.any((d) => d.decision != WeeklyDecisionKind.approved);
    if (skipped == days.length) return ('skipped', true, notify);
    if (skipped > 0) return ('partial', true, notify);
    return ('approved', true, notify);
  }
}

/// 承認の結果の知らせ（Functions が書く）
@immutable
class WeeklyResultNotice {
  final DateTime? at;
  final int sent;
  final bool stopped;
  const WeeklyResultNotice({this.at, this.sent = 0, this.stopped = false});
}

@immutable
class WeeklySubmission {
  static const String collection = 'weeklySubmissions';

  final String weekKey;
  final String customerId;
  final String customerName;

  /// 保存の値: not_submitted / submitted / not_linked
  final String status;
  final DateTime? submittedAt;
  final bool late;
  final List<WeeklySubmissionDay>? days;
  final int revision;
  final int noticeCount;
  final DateTime? lastNoticeAt;

  /// 段3-B: 職員の承認（無ければ null）
  final WeeklyApproval? approval;

  /// 段3-B: 承認の結果の知らせ（無ければ null）
  final WeeklyResultNotice? resultNotice;

  const WeeklySubmission({
    required this.weekKey,
    required this.customerId,
    required this.customerName,
    required this.status,
    this.submittedAt,
    this.late = false,
    this.days,
    this.revision = 0,
    this.noticeCount = 0,
    this.lastNoticeAt,
    this.approval,
    this.resultNotice,
  });

  bool get isSubmitted => status == 'submitted';

  /// 今の申請への承認（出し直されていれば null）
  WeeklyApproval? get currentApproval =>
      approval != null && approval!.revision == revision ? approval : null;

  /// 承認のあとに出し直された（前の承認がある）
  bool get resubmittedAfterApproval =>
      isSubmitted && approval != null && approval!.revision < revision && approval!.days.isNotEmpty;

  /// 前に承認した日（出し直しの前の承認。違いを出すため）
  Map<String, WeeklyDayDecision> get previousDecisions {
    final a = approval;
    if (a == null) return const {};
    if (a.revision < revision) return {...?a.previous, ...a.days};
    return a.previous ?? const {};
  }

  WeeklySubmissionDay? dayOf(String date) {
    for (final d in days ?? const <WeeklySubmissionDay>[]) {
      if (d.date == date) return d;
    }
    return null;
  }

  /// 一覧の状態（提出があるとき）
  WeeklySubmissionState get approvalState {
    final a = currentApproval;
    if (a == null) {
      return resubmittedAfterApproval
          ? WeeklySubmissionState.resubmitted
          : WeeklySubmissionState.submitted;
    }
    switch (a.state) {
      case 'approved':
        return WeeklySubmissionState.approved;
      case 'partial':
        return WeeklySubmissionState.partial;
      case 'skipped':
        return WeeklySubmissionState.skipped;
    }
    return WeeklySubmissionState.submitted;
  }

  static WeeklySubmission? fromFirestore(String id, Map<String, dynamic> d,
      {required DateTime? Function(Object?) readTime}) {
    final weekKey = d['weekKey'];
    final cid = d['customerId'];
    if (weekKey is! String || cid is! String || cid.isEmpty) return null;
    List<WeeklySubmissionDay>? days;
    if (d['days'] is List) {
      days = [
        for (final x in d['days'] as List)
          if (WeeklySubmissionDay.read(x) != null) WeeklySubmissionDay.read(x)!,
      ];
    }
    int n(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
    final rn = d['resultNotice'];
    return WeeklySubmission(
      weekKey: weekKey,
      customerId: cid,
      customerName: d['customerName'] is String ? d['customerName'] as String : '',
      status: d['status'] is String ? d['status'] as String : 'not_submitted',
      submittedAt: readTime(d['submittedAt']),
      late: d['late'] == true,
      days: days,
      revision: n(d['revision']),
      noticeCount: n(d['noticeCount']),
      lastNoticeAt: readTime(d['lastNoticeAt']),
      approval: WeeklyApproval.read(d['approval'], readTime: readTime),
      resultNotice: rn is Map
          ? WeeklyResultNotice(at: readTime(rn['at']), sent: n(rn['sent']), stopped: rn['stopped'] == true)
          : null,
    );
  }
}

/// 一覧の 1 行
@immutable
class WeeklySubmissionRow {
  final String customerId;
  final String name;
  final WeeklySubmissionState state;
  final WeeklySubmission? record;
  const WeeklySubmissionRow({
    required this.customerId,
    required this.name,
    required this.state,
    this.record,
  });

  bool get late => record?.late ?? false;
  int get noticeCount => record?.noticeCount ?? 0;
  DateTime? get submittedAt => record?.submittedAt;

  /// 手で知らせを送り直せる（未提出で LINE とつながっている）
  bool get canResend =>
      state == WeeklySubmissionState.notSubmitted || state == WeeklySubmissionState.overdue;
}
