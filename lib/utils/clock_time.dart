/// 「時:分」の時刻（"14:40" の形）と、0 時からの分との行き来（2026-12-02）
class ClockTime {
  ClockTime._();

  /// "14:40" → 880。形が違えば null（"9:05" も読む）
  static int? toMinutes(String? hhmm) {
    if (hhmm == null) return null;
    final m = RegExp(r'^\s*(\d{1,2}):(\d{2})\s*$').firstMatch(hhmm);
    if (m == null) return null;
    final h = int.parse(m.group(1)!), min = int.parse(m.group(2)!);
    if (h > 23 || min > 59) return null;
    return h * 60 + min;
  }

  /// 880 → "14:40"
  static String format(int minutes) {
    final m = minutes % (24 * 60);
    return '${(m ~/ 60).toString().padLeft(2, '0')}:'
        '${(m % 60).toString().padLeft(2, '0')}';
  }

  /// 形をそろえる（"9:05" → "09:05"）。読めなければ null
  static String? normalize(String? hhmm) {
    final m = toMinutes(hhmm);
    return m == null ? null : format(m);
  }

  /// 「14:40〜15:00」（同じなら「14:40」）。時刻が無ければ null
  static String? range(Iterable<int> minutes) {
    if (minutes.isEmpty) return null;
    var lo = minutes.first, hi = minutes.first;
    for (final m in minutes) {
      if (m < lo) lo = m;
      if (m > hi) hi = m;
    }
    return lo == hi ? format(lo) : '${format(lo)}〜${format(hi)}';
  }
}
