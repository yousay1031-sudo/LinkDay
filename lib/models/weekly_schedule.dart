import 'package:uuid/uuid.dart';

import 'pickup_choice.dart';

// ── ScheduleStatus ──────────────────────────────────────────
enum ScheduleStatus {
  /// 通常予定（regularDays から自動生成）
  planned,

  /// 追加（イレギュラーで増やした）
  additional,

  /// キャンセル（regularDays 対象だが今週は休む）
  cancelled,
}

// ── LineClaimMark ───────────────────────────────────────────
/// LINE の空き枠の応募で予定に入った印（Functions が書く。アプリは書き換えない）。
///
/// 保存先の項目 `lineClaim` = { slotId, customerId, claimedAt, via: 'line',
/// prev, prevAttendance, releasedAt?, keptReason? }。ここでは表示に使うものだけ読む。
class LineClaimMark {
  /// 空き枠の記録の名前（日付_欠席した児童の ID）
  final String slotId;

  /// 確定した時刻（保護者が LINE で応募して確定した時刻）
  final DateTime? claimedAt;

  /// 保護者が取り消した時刻（入室済みで予定に残したときだけ入る）
  final DateTime? releasedAt;

  const LineClaimMark({required this.slotId, this.claimedAt, this.releasedAt});

  /// 取り消されたが、入室の記録があるため予定に残している
  bool get releasedButKept => releasedAt != null;

  static DateTime? _time(Object? v) {
    if (v is DateTime) return v;
    if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
    try {
      // Firestore の Timestamp（この層では cloud_firestore を読み込まない）
      final d = (v as dynamic)?.toDate();
      return d is DateTime ? d : null;
    } catch (_) {
      return null;
    }
  }

  /// 保存先の値（Map）から読む。形が違えば null
  static LineClaimMark? read(Object? v) {
    if (v is! Map) return null;
    final id = v['slotId'];
    if (id is! String || id.isEmpty) return null;
    return LineClaimMark(
      slotId: id,
      claimedAt: _time(v['claimedAt']),
      releasedAt: _time(v['releasedAt']),
    );
  }

  /// 差分の比較用（届いた内容が変わったかを見る）
  Map<String, Object?> toFields() => {
        'slotId': slotId,
        'claimedAt': claimedAt?.millisecondsSinceEpoch,
        'releasedAt': releasedAt?.millisecondsSinceEpoch,
      };
}

// ── ScheduleEntry ────────────────────────────────────────────
/// 1利用者の1日分のエントリ
class ScheduleEntry {
  String customerId;

  String customerName; // スナップショット

  ScheduleStatus status;

  String? plannedStartTime; // "09:00" 形式

  String? plannedEndTime; // "15:00" 形式

  int? transportLocationIndex; // Customer.transportLocations のインデックス

  /// その日は「お迎えなし」（2026-12-01 追加。true のとき [transportLocationIndex] は使わない）
  bool noPickup;

  String? note;

  /// LINE の空き枠の応募で入った印（無ければ null。表示だけに使い、アプリからは書かない）
  LineClaimMark? lineClaim;

  /// その日のお迎えの時刻（"14:40" の形。2026-12-02 追加。この予定で入れていなければ null）。
  /// 入れていなければ、前の週の同じ曜日の値を使う（WeeklyScheduleService.pickupTimeFor）
  String? pickupTime;

  /// [pickupTime] の入れ方（[PickupTimeSource]。入れていなければ null）
  String? pickupTimeSource;

  ScheduleEntry({
    required this.customerId,
    required this.customerName,
    this.status = ScheduleStatus.planned,
    this.plannedStartTime,
    this.plannedEndTime,
    this.transportLocationIndex,
    this.noPickup = false,
    this.note,
    this.lineClaim,
    this.pickupTime,
    this.pickupTimeSource,
  });

  /// この予定で、職員が手で時刻を入れた（または消した）か、保護者の申請を承認して入れた（段3-B）。
  /// 同じ学校・学年へのまとめての入力・時間割の入力・学校の表の直しで上書きしない
  bool get pickupTimeByHand =>
      pickupTimeSource == PickupTimeSource.manual ||
      pickupTimeSource == PickupTimeSource.cleared ||
      pickupTimeSource == PickupTimeSource.guardian;

  /// 職員がこの予定で選んだお迎え先（選んでいなければ null。前回・ふだんから決める）
  PickupChoice? get explicitPickup {
    if (noPickup) return const PickupChoice.none();
    final i = transportLocationIndex;
    return i == null ? null : PickupChoice.location(i);
  }

  /// LINE の応募で入り、いまも利用する予定（取り消されていない・お休みでない）
  bool get isLineClaimActive =>
      lineClaim != null &&
      !lineClaim!.releasedButKept &&
      status != ScheduleStatus.cancelled;

  /// ステータスのラベル
  String get statusLabel {
    switch (status) {
      case ScheduleStatus.planned:
        return '予定';
      case ScheduleStatus.additional:
        return '追加';
      case ScheduleStatus.cancelled:
        return 'キャンセル';
    }
  }

  /// コピーを作成
  ScheduleEntry copyWith({
    ScheduleStatus? status,
    String? plannedStartTime,
    String? plannedEndTime,
    int? transportLocationIndex,
    bool? noPickup,
    String? note,
    bool clearTransport = false,
    bool clearNote = false,
  }) {
    return ScheduleEntry(
      customerId: customerId,
      customerName: customerName,
      status: status ?? this.status,
      plannedStartTime: plannedStartTime ?? this.plannedStartTime,
      plannedEndTime: plannedEndTime ?? this.plannedEndTime,
      transportLocationIndex: clearTransport
          ? null
          : (transportLocationIndex ?? this.transportLocationIndex),
      noPickup: noPickup ?? (clearTransport ? false : this.noPickup),
      note: clearNote ? null : (note ?? this.note),
      lineClaim: lineClaim,
      pickupTime: pickupTime,
      pickupTimeSource: pickupTimeSource,
    );
  }
}

/// お迎えの時刻の入れ方（保存の値）
class PickupTimeSource {
  PickupTimeSource._();

  /// 職員がその児童に手で入れた
  static const String manual = 'manual';

  /// 同じ学校・同じ学年の児童にまとめて入れた
  static const String group = 'group';

  /// 職員が手で消した（前の週の値を引き継がず、未設定にする）
  static const String cleared = 'cleared';

  /// 時間割の入力（学校の下校時刻 + 迎えに行くまでの分）から入れた（段2。2026-12-05）。
  /// 手で入れた時刻ではないので、時間割の入力・まとめての入力で入れ直す
  static const String school = 'school';

  /// 時間割の入力で「お迎えなし」にした（段2）。[ScheduleEntry.noPickup] を true にし、時刻は
  /// 空。時間割の入力で型や時刻を選び直すと「お迎えなし」を戻す。次の日のお迎え先の引き継ぎ
  /// （前回選んだお迎え先）には使わない
  static const String schoolNone = 'schoolNone';

  /// 保護者の申請（週の入力）を職員が承認して入れた（段3-B。2026-12-10）。
  /// 手で入れた時刻と同じ強さ（時間割の入力・学校の表の直し・まとめての入力で上書きしない。
  /// 職員がその日に手で入れ直せば、手で入れた時刻になる）
  static const String guardian = 'guardian';
}

/// 時間割の入力で、その日の予定に入れるもの（時刻か「お迎えなし」）
class SchoolTimeAction {
  /// お迎えの時刻（"14:35"）。null は「お迎えなし」
  final String? time;
  const SchoolTimeAction.time(String this.time);
  const SchoolTimeAction.none() : time = null;
  bool get isNone => time == null;
}

/// 時間割の入力で予定に入れた結果
class SchoolApplyOutcome {
  /// 時刻（または「お迎えなし」）を入れた児童
  final Set<String> applied;

  /// 手で入れた時刻があるので変えなかった児童
  final Set<String> byHand;

  const SchoolApplyOutcome(this.applied, this.byHand);
}

/// その日のお迎えの時刻の決まり方
enum PickupTimeOrigin {
  /// この予定で入れた
  entry,

  /// 前の週の同じ曜日から引き継いだ（5 週までさかのぼる）
  previousWeek,

  /// 未設定
  none,
}

/// その日のお迎えの時刻（[time] は "14:40" の形。未設定は null）
class PickupTimeInfo {
  final String? time;
  final PickupTimeOrigin origin;

  /// 引き継いだときは、何週前の値か（1〜5）
  final int weeksBack;

  const PickupTimeInfo(this.time, this.origin, {this.weeksBack = 0});

  static const PickupTimeInfo unset = PickupTimeInfo(null, PickupTimeOrigin.none);

  /// 「14:40」「14:40（前の週から）」「未設定」
  String get label => time == null
      ? '未設定'
      : origin == PickupTimeOrigin.previousWeek
          ? '$time（${weeksBack <= 1 ? '前の週' : '$weeksBack週前'}から）'
          : time!;
}

// ── DailySlot ────────────────────────────────────────────────
/// 1日分のスロット（複数利用者のエントリを保持）
class DailySlot {
  DateTime date;

  int dayOfWeek; // 1=月〜7=日

  List<ScheduleEntry> entries;

  DailySlot({
    required this.date,
    required this.dayOfWeek,
    List<ScheduleEntry>? entries,
  }) : entries = entries ?? [];

  /// customerId でエントリを検索
  ScheduleEntry? findEntry(String customerId) {
    try {
      return entries.firstWhere((e) => e.customerId == customerId);
    } catch (_) {
      return null;
    }
  }

  /// cancelled を除く有効なエントリ数
  int get activeCount =>
      entries.where((e) => e.status != ScheduleStatus.cancelled).length;
}

// ── WeeklySchedule ───────────────────────────────────────────
/// 週間利用計画
/// キー: weekKey（例: "2026-W25"）
class WeeklySchedule {
  final String id; // UUID

  DateTime weekStartDate; // 月曜日 0:00

  String weekKey; // "2026-W25"

  List<DailySlot> dailySlots; // 7日分

  DateTime createdAt;

  DateTime updatedAt;

  String? note;

  WeeklySchedule({
    String? id,
    required this.weekStartDate,
    required this.weekKey,
    List<DailySlot>? dailySlots,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.note,
  })  : id = id ?? const Uuid().v4(),
        dailySlots = dailySlots ?? _emptySlots(weekStartDate),
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  /// 月曜〜日曜の空スロットリストを生成
  static List<DailySlot> _emptySlots(DateTime monday) {
    return List.generate(7, (i) {
      final date = monday.add(Duration(days: i));
      return DailySlot(date: date, dayOfWeek: date.weekday);
    });
  }

  /// 曜日番号（1〜7）でスロットを取得
  DailySlot? slotForDay(int dayOfWeek) {
    try {
      return dailySlots.firstWhere((s) => s.dayOfWeek == dayOfWeek);
    } catch (_) {
      return null;
    }
  }

  /// 日付でスロットを取得
  DailySlot? slotForDate(DateTime date) {
    try {
      return dailySlots.firstWhere(
        (s) =>
            s.date.year == date.year &&
            s.date.month == date.month &&
            s.date.day == date.day,
      );
    } catch (_) {
      return null;
    }
  }

  /// 今週の利用者ごとの有効日数（cancelled 除く）
  Map<String, int> usageByCustomer() {
    final result = <String, int>{};
    for (final slot in dailySlots) {
      for (final entry in slot.entries) {
        if (entry.status == ScheduleStatus.cancelled) continue;
        result[entry.customerId] = (result[entry.customerId] ?? 0) + 1;
      }
    }
    return result;
  }

  /// 全利用者 ID のセット
  Set<String> get allCustomerIds {
    final ids = <String>{};
    for (final slot in dailySlots) {
      for (final entry in slot.entries) {
        ids.add(entry.customerId);
      }
    }
    return ids;
  }
}
