import 'package:flutter/foundation.dart';

/// 保護者への LINE の自動送信の設定（段3-0。2026-12-09）
///
/// 事業所の設定の文書（facilities/{f}/settings/app）の `lineAutomation` に置く。
/// Functions（functions/src/line/automationSettings.ts の sanitizeLineAutomation）と
/// 同じ既定値・範囲で丸める。Functions も読むたびに丸め直す（アプリの値を信用しない）。
@immutable
class WeeklyTime {
  /// 1=月〜7=日
  final int weekday;

  /// "HH:mm"（日本時間）
  final String time;

  const WeeklyTime(this.weekday, this.time);

  Map<String, dynamic> toMap() => {'weekday': weekday, 'time': time};

  static WeeklyTime read(Object? v, WeeklyTime fallback) {
    if (v is! Map) return fallback;
    final wd = v['weekday'];
    final weekday = wd is int && wd >= 1 && wd <= 7 ? wd : fallback.weekday;
    return WeeklyTime(weekday, LineAutomationSettings.normalizeTime(v['time']) ?? fallback.time);
  }

  WeeklyTime copyWith({int? weekday, String? time}) =>
      WeeklyTime(weekday ?? this.weekday, time ?? this.time);

  @override
  bool operator ==(Object other) =>
      other is WeeklyTime && other.weekday == weekday && other.time == time;

  @override
  int get hashCode => Object.hash(weekday, time);

  static const weekdayLabels = ['月', '火', '水', '木', '金', '土', '日'];
  String get label => '${weekdayLabels[weekday - 1]}曜 $time';
}

@immutable
class LineTemplates {
  final String weeklyRequest;
  final String weeklyReminder;
  final String dayConfirm;

  /// お迎えの時刻が無い児童（お迎えなし・時刻が未設定）への当日の確認（段3-C）
  final String dayConfirmNoTime;
  final String cancelConfirm;
  final String policy;

  /// 承認の結果、申請と違うところ（見送り・直し）があったときの知らせ（段3-B）
  final String weeklyResult;

  const LineTemplates({
    required this.weeklyRequest,
    required this.weeklyReminder,
    required this.dayConfirm,
    required this.dayConfirmNoTime,
    required this.cancelConfirm,
    required this.policy,
    required this.weeklyResult,
  });

  static const defaults = LineTemplates(
    weeklyRequest: '来週の利用予定日と、その日の時間割を入力してください。\n期日: {deadline}',
    weeklyReminder: '来週の利用予定がまだ入力されていません。\n期日: {deadline}',
    dayConfirm: '本日ご利用予定です。{time}にお迎えに上がる予定ですが、よろしいでしょうか。',
    dayConfirmNoTime: '本日ご利用予定です。ご利用でよろしいでしょうか。',
    cancelConfirm: '本当によろしいですか。本日のご利用は中止となります。',
    policy: '当日の中止や不在は、保護者さまのご責任となります。',
    weeklyResult: '来週の利用予定を施設で確かめました。申請と違うところがありますので、ご確認ください。\n'
        'ご不明な点は施設へお電話ください。',
  );

  Map<String, dynamic> toMap() => {
        'weeklyRequest': weeklyRequest,
        'weeklyReminder': weeklyReminder,
        'dayConfirm': dayConfirm,
        'dayConfirmNoTime': dayConfirmNoTime,
        'cancelConfirm': cancelConfirm,
        'policy': policy,
        'weeklyResult': weeklyResult,
      };

  static String _t(Object? v, String fallback) {
    if (v is! String) return fallback;
    final t = v.trim();
    if (t.isEmpty) return fallback;
    return t.length > LineAutomationSettings.templateMaxLength
        ? t.substring(0, LineAutomationSettings.templateMaxLength)
        : t;
  }

  static LineTemplates read(Object? v) {
    final m = v is Map ? v : const {};
    const d = defaults;
    return LineTemplates(
      weeklyRequest: _t(m['weeklyRequest'], d.weeklyRequest),
      weeklyReminder: _t(m['weeklyReminder'], d.weeklyReminder),
      dayConfirm: _t(m['dayConfirm'], d.dayConfirm),
      dayConfirmNoTime: _t(m['dayConfirmNoTime'], d.dayConfirmNoTime),
      cancelConfirm: _t(m['cancelConfirm'], d.cancelConfirm),
      policy: _t(m['policy'], d.policy),
      weeklyResult: _t(m['weeklyResult'], d.weeklyResult),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LineTemplates && mapEquals(other.toMap(), toMap());

  @override
  int get hashCode => Object.hashAll(toMap().values);
}

@immutable
class LineAutomationSettings {
  /// 自動送信を使うか（既定は使わない）
  final bool enabled;

  /// 週の入力の依頼（既定: 土 19:00）
  final WeeklyTime weeklyRequest;

  /// 未入力の保護者へもう一度知らせる（既定: 土 21:00・日 18:00。最大 3 つ）
  final List<WeeklyTime> weeklyReminders;

  /// 週の入力の期日（既定: 日 21:00）
  final WeeklyTime weeklyDeadline;

  /// 週の依頼を使うか（段3-A。既定は使わない。[enabled] と両方 true のときだけ送る）
  final bool weeklyEnabled;

  /// 当日の確認を使うか（段3-C。既定は使わない。[enabled] と両方 true のときだけ送る）
  final bool dayConfirmEnabled;

  /// 当日の確認を送る時刻（既定 11:00）
  final String dayConfirmTime;

  /// 当日の確認の再送の間隔（分）
  final int dayConfirmResendIntervalMinutes;

  /// 当日の確認の再送の回数（0 で再送しない）
  final int dayConfirmResendCount;

  /// 「はい」「いいえ」を選び直せるのは、お迎えの何分前まで
  final int dayConfirmChangeCutoffMinutes;

  /// お迎えの時刻が無い児童（お迎えなし・時刻が未設定）の締め切りの時刻（段3-C。既定 13:00）
  final String dayConfirmNoTimeCutoff;

  final LineTemplates templates;

  /// 月の通数の上限（超えそうなら送らずに止める）
  final int monthlyLimit;

  const LineAutomationSettings({
    this.enabled = false,
    this.weeklyRequest = const WeeklyTime(6, '19:00'),
    this.weeklyReminders = const [WeeklyTime(6, '21:00'), WeeklyTime(7, '18:00')],
    this.weeklyDeadline = const WeeklyTime(7, '21:00'),
    this.weeklyEnabled = false,
    this.dayConfirmEnabled = false,
    this.dayConfirmTime = '11:00',
    this.dayConfirmResendIntervalMinutes = 60,
    this.dayConfirmResendCount = 1,
    this.dayConfirmChangeCutoffMinutes = 60,
    this.dayConfirmNoTimeCutoff = '13:00',
    this.templates = LineTemplates.defaults,
    this.monthlyLimit = defaultMonthlyLimit,
  });

  static const int defaultMonthlyLimit = 4500;
  static const int templateMaxLength = 1000;
  static const int maxReminders = 3;
  static const ({int min, int max, int step}) resendIntervalRange = (min: 15, max: 240, step: 5);
  static const ({int min, int max, int step}) resendCountRange = (min: 0, max: 3, step: 1);
  static const ({int min, int max, int step}) changeCutoffRange = (min: 0, max: 240, step: 5);
  static const ({int min, int max, int step}) monthlyLimitRange = (min: 0, max: 30000, step: 1);

  static final RegExp _time = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$');

  /// "H:mm" / "HH:mm" → "HH:mm"（正しくなければ null）
  static String? normalizeTime(Object? v) {
    if (v is! String) return null;
    final m = _time.firstMatch(v.trim());
    if (m == null) return null;
    return '${m.group(1)!.padLeft(2, '0')}:${m.group(2)}';
  }

  static int clampTo(Object? v, ({int min, int max, int step}) r, int fallback) {
    if (v is! num || !v.isFinite) return fallback;
    var n = v.round();
    if (r.step > 1) n = (n / r.step).round() * r.step;
    return n.clamp(r.min, r.max).toInt();
  }

  /// 保存された値を丸める（無い・おかしい値は既定値）
  factory LineAutomationSettings.read(Object? raw) {
    const d = LineAutomationSettings();
    if (raw is! Map) return d;
    final reminders = raw['weeklyReminders'] is List
        ? (raw['weeklyReminders'] as List)
            .take(maxReminders)
            .map((x) => WeeklyTime.read(x, d.weeklyReminders.first))
            .toList()
        : d.weeklyReminders;
    return LineAutomationSettings(
      enabled: raw['enabled'] == true,
      weeklyRequest: WeeklyTime.read(raw['weeklyRequest'], d.weeklyRequest),
      weeklyReminders: List.unmodifiable(reminders),
      weeklyDeadline: WeeklyTime.read(raw['weeklyDeadline'], d.weeklyDeadline),
      weeklyEnabled: raw['weeklyEnabled'] == true,
      dayConfirmEnabled: raw['dayConfirmEnabled'] == true,
      dayConfirmTime: normalizeTime(raw['dayConfirmTime']) ?? d.dayConfirmTime,
      dayConfirmResendIntervalMinutes: clampTo(raw['dayConfirmResendIntervalMinutes'],
          resendIntervalRange, d.dayConfirmResendIntervalMinutes),
      dayConfirmResendCount:
          clampTo(raw['dayConfirmResendCount'], resendCountRange, d.dayConfirmResendCount),
      dayConfirmChangeCutoffMinutes: clampTo(raw['dayConfirmChangeCutoffMinutes'],
          changeCutoffRange, d.dayConfirmChangeCutoffMinutes),
      dayConfirmNoTimeCutoff:
          normalizeTime(raw['dayConfirmNoTimeCutoff']) ?? d.dayConfirmNoTimeCutoff,
      templates: LineTemplates.read(raw['templates']),
      monthlyLimit: clampTo(raw['monthlyLimit'], monthlyLimitRange, d.monthlyLimit),
    );
  }

  Map<String, dynamic> toMap() => {
        'enabled': enabled,
        'weeklyRequest': weeklyRequest.toMap(),
        'weeklyReminders': [for (final r in weeklyReminders) r.toMap()],
        'weeklyDeadline': weeklyDeadline.toMap(),
        'weeklyEnabled': weeklyEnabled,
        'dayConfirmEnabled': dayConfirmEnabled,
        'dayConfirmTime': dayConfirmTime,
        'dayConfirmResendIntervalMinutes': dayConfirmResendIntervalMinutes,
        'dayConfirmResendCount': dayConfirmResendCount,
        'dayConfirmChangeCutoffMinutes': dayConfirmChangeCutoffMinutes,
        'dayConfirmNoTimeCutoff': dayConfirmNoTimeCutoff,
        'templates': templates.toMap(),
        'monthlyLimit': monthlyLimit,
      };

  /// 画面で入れた値を丸め直す（保存の前に通す）
  LineAutomationSettings normalized() => LineAutomationSettings.read(toMap());

  LineAutomationSettings copyWith({
    bool? enabled,
    WeeklyTime? weeklyRequest,
    List<WeeklyTime>? weeklyReminders,
    WeeklyTime? weeklyDeadline,
    bool? weeklyEnabled,
    bool? dayConfirmEnabled,
    String? dayConfirmTime,
    int? dayConfirmResendIntervalMinutes,
    int? dayConfirmResendCount,
    int? dayConfirmChangeCutoffMinutes,
    String? dayConfirmNoTimeCutoff,
    LineTemplates? templates,
    int? monthlyLimit,
  }) =>
      LineAutomationSettings(
        enabled: enabled ?? this.enabled,
        weeklyRequest: weeklyRequest ?? this.weeklyRequest,
        weeklyReminders: weeklyReminders ?? this.weeklyReminders,
        weeklyDeadline: weeklyDeadline ?? this.weeklyDeadline,
        weeklyEnabled: weeklyEnabled ?? this.weeklyEnabled,
        dayConfirmEnabled: dayConfirmEnabled ?? this.dayConfirmEnabled,
        dayConfirmTime: dayConfirmTime ?? this.dayConfirmTime,
        dayConfirmResendIntervalMinutes:
            dayConfirmResendIntervalMinutes ?? this.dayConfirmResendIntervalMinutes,
        dayConfirmResendCount: dayConfirmResendCount ?? this.dayConfirmResendCount,
        dayConfirmChangeCutoffMinutes:
            dayConfirmChangeCutoffMinutes ?? this.dayConfirmChangeCutoffMinutes,
        dayConfirmNoTimeCutoff: dayConfirmNoTimeCutoff ?? this.dayConfirmNoTimeCutoff,
        templates: templates ?? this.templates,
        monthlyLimit: monthlyLimit ?? this.monthlyLimit,
      );

  @override
  bool operator ==(Object other) =>
      other is LineAutomationSettings && mapEquals(_flat(other.toMap()), _flat(toMap()));

  @override
  int get hashCode => _flat(toMap()).toString().hashCode;

  static Map<String, String> _flat(Map<String, dynamic> m) =>
      {for (final e in m.entries) e.key: e.value.toString()};
}

/// 児童ごとの「連携しているか」（facilities/{f}/lineLinkStatus/{児童}。Functions が書く）
@immutable
class LineLinkContact {
  /// 連絡先の伏せた印（生の LINE の ID ではない）
  final String contactId;
  final DateTime? linkedAt;
  final bool blocked;
  const LineLinkContact({required this.contactId, this.linkedAt, this.blocked = false});
}

@immutable
class LineLinkStatus {
  final String customerId;
  final bool linked;
  final List<LineLinkContact> contacts;

  const LineLinkStatus({required this.customerId, required this.linked, required this.contacts});

  int get activeCount => contacts.where((c) => !c.blocked).length;
  int get blockedCount => contacts.where((c) => c.blocked).length;

  static final RegExp _contactId = RegExp(r'^[0-9a-f]{32}$');

  factory LineLinkStatus.fromFirestore(String id, Map<String, dynamic> d,
      {DateTime? Function(Object?)? readTime}) {
    final list = d['contacts'] is List ? d['contacts'] as List : const [];
    final contacts = <LineLinkContact>[];
    for (final x in list) {
      if (x is! Map) continue;
      final c = x['contactId'];
      if (c is! String || !_contactId.hasMatch(c)) continue;
      contacts.add(LineLinkContact(
        contactId: c,
        linkedAt: readTime?.call(x['linkedAt']),
        blocked: x['blocked'] == true,
      ));
    }
    return LineLinkStatus(
      customerId: id,
      linked: d['linked'] == true && contacts.any((c) => !c.blocked),
      contacts: List.unmodifiable(contacts),
    );
  }
}

/// その月に送った数（facilities/{f}/lineUsage/{YYYY-MM}。Functions が書く）
@immutable
class LineUsage {
  final String month;
  final int count;
  final int limit;
  final DateTime? stoppedAt;

  const LineUsage({required this.month, this.count = 0, required this.limit, this.stoppedAt});

  /// 上限で止めたことがある（その月）
  bool get stopped => stoppedAt != null;

  /// 上限の 9 割を超えた
  bool get nearLimit => limit > 0 && count * 10 >= limit * 9;

  /// 職員に知らせるか
  bool get needsAttention => stopped || nearLimit;
}
