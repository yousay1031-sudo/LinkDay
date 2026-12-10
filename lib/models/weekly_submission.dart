import 'package:flutter/foundation.dart';

/// 週の提出（段3-A。2026-12-10）。facilities/{f}/weeklySubmissions/{週}_{児童}。
///
/// 保護者の入力ページ（LIFF）から Functions（functions/src/weeklyRequest.ts）が書く「申請」。
/// 予定にはまだ入れない（承認は次の段）。職員は読むだけ。
enum WeeklySubmissionState {
  /// 期日を過ぎた未提出（一覧の上にまとめて赤で出す）
  overdue('未提出（期日を過ぎた）'),

  /// 未提出
  notSubmitted('未提出'),

  /// 提出済み（承認待ち）
  submitted('提出済み（承認待ち）'),

  /// LINE とつながっていない（依頼を送らない）
  notLinked('LINE 未連携');

  const WeeklySubmissionState(this.label);
  final String label;
}

/// 提出の 1 日（使う／使わないと時間割）
@immutable
class WeeklySubmissionDay {
  final String date;
  final bool use;
  final String? typeName;
  final String? time;
  const WeeklySubmissionDay({required this.date, required this.use, this.typeName, this.time});

  /// 一覧・詳しくの文
  String get text {
    if (!use) return '使わない';
    if (typeName != null && typeName!.isNotEmpty) return '使う・$typeName';
    if (time != null && time!.isNotEmpty) return '使う・お迎え $time';
    return '使う（時間割は施設にお任せ）';
  }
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
  });

  bool get isSubmitted => status == 'submitted';

  static WeeklySubmission? fromFirestore(String id, Map<String, dynamic> d,
      {required DateTime? Function(Object?) readTime}) {
    final weekKey = d['weekKey'];
    final cid = d['customerId'];
    if (weekKey is! String || cid is! String || cid.isEmpty) return null;
    List<WeeklySubmissionDay>? days;
    if (d['days'] is List) {
      days = [
        for (final x in d['days'] as List)
          if (x is Map && x['date'] is String)
            WeeklySubmissionDay(
              date: x['date'] as String,
              use: x['use'] == true,
              typeName: x['typeName'] is String ? x['typeName'] as String : null,
              time: x['time'] is String ? x['time'] as String : null,
            ),
      ];
    }
    int n(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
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
