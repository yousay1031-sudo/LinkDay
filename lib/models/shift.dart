// 事業所の暦（開所日・休業日・行事）とシフトの表（2026-12-14 段B0・B1）。
//
// Firestore:
// - facilities/{f}/calendarMonths/{YYYY-MM}: days.{DD} = {open: bool?, event: String?}
//   （ふだんの開所の曜日・祝日の扱いと違う日と、行事のある日だけを持つ）
// - facilities/{f}/shiftMonths/{YYYY-MM}: cells.{職員ID}.{DD} = {k: 種類?, from: "H:mm"?, to: "H:mm"?}
//   （何も入れていないマスは持たない。開所日の空のマスは「出勤」）
// どちらも 1 日・1 マスずつ書く（2 人が同時に直しても、ほかの日・マスを消さない）。

/// シフトのマスの種類（休・有休・希望休・出勤 と、設定で足した種類）
class ShiftKind {
  final String code;
  final String label;

  /// パソコンのキーボードで選ぶ 1 文字（英字か数字。大文字）
  final String key;

  /// 出勤として数えるか（日ごとの出勤の人数に入るか）
  final bool countsAsWork;

  /// アプリに最初からある種類（消せない）
  final bool builtIn;

  const ShiftKind({
    required this.code,
    required this.label,
    required this.key,
    required this.countsAsWork,
    this.builtIn = false,
  });

  static const String work = 'work';
  static const String off = 'off';
  static const String paid = 'paid';
  static const String wish = 'wish';

  /// 最初からある 4 つ（並びもこの順）
  static const List<ShiftKind> builtIns = [
    ShiftKind(code: off, label: '休', key: 'Y', countsAsWork: false, builtIn: true),
    ShiftKind(code: paid, label: '有休', key: 'U', countsAsWork: false, builtIn: true),
    ShiftKind(code: wish, label: '希望休', key: 'K', countsAsWork: false, builtIn: true),
    ShiftKind(code: work, label: '出勤', key: 'S', countsAsWork: true, builtIn: true),
  ];

  static const int maxLabelLength = 6;

  Map<String, Object?> toMap() =>
      {'code': code, 'label': label, 'key': key, 'counts': countsAsWork};

  static ShiftKind? fromMap(Object? v) {
    if (v is! Map) return null;
    final code = v['code'], label = v['label'];
    if (code is! String || code.isEmpty || label is! String || label.trim().isEmpty) return null;
    if (builtIns.any((b) => b.code == code)) return null;
    final key = v['key'] is String ? normalizeKey(v['key'] as String) : '';
    return ShiftKind(code: code, label: label.trim(), key: key, countsAsWork: v['counts'] == true);
  }

  /// キーは英字・数字の 1 文字（大文字）。それ以外は空（キーで選ばない）
  static String normalizeKey(String s) {
    final t = s.trim().toUpperCase();
    return t.length == 1 && RegExp(r'^[A-Z0-9]$').hasMatch(t) ? t : '';
  }

  ShiftKind copyWith({String? label, String? key, bool? countsAsWork}) => ShiftKind(
        code: code,
        label: label ?? this.label,
        key: key ?? this.key,
        countsAsWork: countsAsWork ?? this.countsAsWork,
        builtIn: builtIn,
      );
}

/// 使う種類（最初からある 4 つ + 設定で足した種類）
List<ShiftKind> effectiveShiftKinds(List<ShiftKind> custom) => [...ShiftKind.builtIns, ...custom];

/// "H:mm" に整える。読めなければ null
String? normalizeHm(String? s) {
  final m = RegExp(r'^\s*(\d{1,2})[:：](\d{2})\s*$').firstMatch(s ?? '');
  if (m == null) return null;
  final h = int.parse(m.group(1)!), mi = int.parse(m.group(2)!);
  if (h > 29 || mi > 59) return null;
  return '$h:${mi.toString().padLeft(2, '0')}';
}

/// シフトの 1 マス
class ShiftCell {
  /// 種類の code（無ければ時刻だけ・空）
  final String? kind;
  final String? from;
  final String? to;

  const ShiftCell({this.kind, this.from, this.to});

  bool get isEmpty => kind == null && from == null && to == null;
  bool get hasTime => from != null || to != null;

  String get timeLabel => hasTime ? '${from ?? ''}〜${to ?? ''}' : '';

  static ShiftCell? fromMap(Object? v) {
    if (v is! Map) return null;
    String? s(Object? x) => x is String && x.isNotEmpty ? x : null;
    final c = ShiftCell(kind: s(v['k']), from: normalizeHm(s(v['from'])), to: normalizeHm(s(v['to'])));
    return c.isEmpty ? null : c;
  }

  Map<String, Object?> toMap() => {
        if (kind != null) 'k': kind,
        if (from != null) 'from': from,
        if (to != null) 'to': to,
      };

  @override
  bool operator ==(Object other) =>
      other is ShiftCell && other.kind == kind && other.from == from && other.to == to;

  @override
  int get hashCode => Object.hash(kind, from, to);
}

/// 暦の 1 日のうち、ふだんと違うところ（開所・休業の切り替えと行事の名前）
class CalendarOverride {
  final bool? open;
  final String? event;

  const CalendarOverride({this.open, this.event});

  static CalendarOverride? fromMap(Object? v) {
    if (v is! Map) return null;
    final o = CalendarOverride(
      open: v['open'] is bool ? v['open'] as bool : null,
      event: v['event'] is String && (v['event'] as String).trim().isNotEmpty
          ? (v['event'] as String).trim()
          : null,
    );
    return o.open == null && o.event == null ? null : o;
  }
}

/// 暦の 1 日
class CalendarDay {
  final DateTime date;

  /// 開所日か（切り替えたあと）
  final bool open;

  /// ふだんの設定（曜日・祝日の扱い）での開所
  final bool defaultOpen;
  final String? event;
  final String? holidayName;

  const CalendarDay({
    required this.date,
    required this.open,
    required this.defaultOpen,
    this.event,
    this.holidayName,
  });

  int get day => date.day;
  bool get switched => open != defaultOpen;
}

const weekdayLabels = ['月', '火', '水', '木', '金', '土', '日'];

/// "YYYY-MM"
String monthKeyOf(int year, int month) => '$year-${month.toString().padLeft(2, '0')}';

/// "DD"
String dayKeyOf(int day) => day.toString().padLeft(2, '0');

/// 月の暦（ふだんの開所の曜日・祝日の扱い → 日ごとの切り替え・行事）
List<CalendarDay> buildCalendar({
  required int year,
  required int month,
  required List<int> openWeekdays,
  required bool holidayClosed,
  required Map<String, String> holidays,
  required Map<int, CalendarOverride> overrides,
}) {
  final last = DateTime(year, month + 1, 0).day;
  return [
    for (var d = 1; d <= last; d++)
      () {
        final date = DateTime(year, month, d);
        final key = '${monthKeyOf(year, month)}-${dayKeyOf(d)}';
        final hol = holidays[key];
        final def = openWeekdays.contains(date.weekday) && !(holidayClosed && hol != null);
        final o = overrides[d];
        return CalendarDay(
          date: date,
          open: o?.open ?? def,
          defaultOpen: def,
          event: o?.event,
          holidayName: hol,
        );
      }(),
  ];
}

/// シフトの月（職員 → 日 → マス）
class ShiftMonth {
  final int year;
  final int month;
  final Map<String, Map<int, ShiftCell>> cells;

  const ShiftMonth({required this.year, required this.month, this.cells = const {}});

  ShiftCell? cell(String staffId, int day) => cells[staffId]?[day];

  bool hasEntries(String staffId) => (cells[staffId] ?? const {}).isNotEmpty;

  static ShiftMonth fromFirestore(int year, int month, Map<String, dynamic>? d) {
    final out = <String, Map<int, ShiftCell>>{};
    final raw = d?['cells'];
    if (raw is Map) {
      raw.forEach((sid, days) {
        if (sid is! String || days is! Map) return;
        final m = <int, ShiftCell>{};
        days.forEach((k, v) {
          final day = int.tryParse('$k');
          final c = ShiftCell.fromMap(v);
          if (day != null && day >= 1 && day <= 31 && c != null) m[day] = c;
        });
        if (m.isNotEmpty) out[sid] = m;
      });
    }
    return ShiftMonth(year: year, month: month, cells: out);
  }
}

/// その日の予定が出勤か（開所日の空のマスは出勤。種類は「出勤として数える」か。
/// 時刻だけのマスは出勤。休業日の空のマスは出勤しない）
bool plansWork(ShiftCell? c, {required bool open, required Map<String, ShiftKind> kinds}) {
  if (c == null || c.isEmpty) return open;
  if (c.kind != null) return kinds[c.kind]?.countsAsWork ?? false;
  return true;
}

/// マスの短い表示（「休」「有休」「〜15:00」「休 9:00〜」）
String cellLabel(ShiftCell? c, Map<String, ShiftKind> kinds) {
  if (c == null || c.isEmpty) return '';
  final k = c.kind == null ? '' : (kinds[c.kind]?.label ?? '？');
  final t = c.timeLabel;
  return [k, t].where((s) => s.isNotEmpty).join(' ');
}

/// 出勤簿の行に並べる予定（開所日の空のマス → 「出勤」、休業日の空のマス → 「休業日」）
String planLabel(ShiftCell? c, {required bool open, required Map<String, ShiftKind> kinds}) {
  if (c == null || c.isEmpty) return open ? '出勤' : '休業日';
  if (c.kind == null) return '出勤 ${c.timeLabel}';
  return cellLabel(c, kinds);
}

/// 日ごとの出勤の人数（予定）
Map<int, int> workCounts(
    ShiftMonth m, List<String> staffIds, List<CalendarDay> cal, Map<String, ShiftKind> kinds) {
  return {
    for (final d in cal)
      d.day: staffIds.where((s) => plansWork(m.cell(s, d.day), open: d.open, kinds: kinds)).length,
  };
}

/// その月の何回目の同じ曜日か（1 日〜7 日は 1 回目）
int weekdayOrdinal(DateTime d) => (d.day - 1) ~/ 7 + 1;

/// 前の月から同じ曜日の並びで写す（12/3 が 1 回目の木曜なら、前の月の 1 回目の木曜のマスを写す。
/// 前の月に 5 回目が無い日は 4 回目）。休業日と、もう入っているマスには写さない。
/// 写すマス（職員 → 日 → マス）を返す
Map<String, Map<int, ShiftCell>> copyFromPrevious({
  required ShiftMonth previous,
  required ShiftMonth target,
  required List<CalendarDay> targetCalendar,
  required List<String> staffIds,
}) {
  final out = <String, Map<int, ShiftCell>>{};
  final prevLast = DateTime(previous.year, previous.month + 1, 0).day;
  int? prevDay(DateTime t) {
    final want = weekdayOrdinal(t);
    final days = [
      for (var d = 1; d <= prevLast; d++)
        if (DateTime(previous.year, previous.month, d).weekday == t.weekday) d
    ];
    if (days.isEmpty) return null;
    return days[(want - 1).clamp(0, days.length - 1)];
  }

  for (final s in staffIds) {
    for (final d in targetCalendar) {
      if (!d.open || target.cell(s, d.day) != null) continue;
      final p = prevDay(d.date);
      final c = p == null ? null : previous.cell(s, p);
      if (c != null) (out[s] ??= {})[d.day] = c;
    }
  }
  return out;
}

/// 職員の登録の勤務日（曜日）から下書き: 開所日で、勤務日でない曜日に「休」。
/// 勤務日の登録が無い職員と、もう入っているマスには入れない
Map<String, Map<int, ShiftCell>> draftFromWorkDays({
  required ShiftMonth target,
  required List<CalendarDay> targetCalendar,
  required Map<String, List<int>> workDays,
}) {
  final out = <String, Map<int, ShiftCell>>{};
  workDays.forEach((s, days) {
    if (days.isEmpty) return;
    for (final d in targetCalendar) {
      if (!d.open || target.cell(s, d.day) != null) continue;
      if (!days.contains(d.date.weekday)) {
        (out[s] ??= {})[d.day] = const ShiftCell(kind: ShiftKind.off);
      }
    }
  });
  return out;
}
