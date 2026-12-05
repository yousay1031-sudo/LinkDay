/// 年度と学年の進み方（段2 の 3。2026-12-05）
///
/// - 年度は 4 月 1 日に切り替わる（2027 年 3 月 31 日までは 2026 年度）
/// - 学年は「何年度の時点か」と一緒に保存し、今の年度との差だけ上げて見せる
/// - 小6 の次は中1、中3 の次は高1、高3 の次は卒業。「その他」は動かない
class SchoolYear {
  SchoolYear._();

  /// テスト用: 今の時刻を差し替える
  static DateTime Function() now = DateTime.now;

  /// 年度の情報が無い今のデータは、この年度の学年として読む
  static const int legacyYear = 2026;

  /// その日の年度
  static int of(DateTime d) => d.month >= 4 ? d.year : d.year - 1;

  /// 今の年度
  static int get current => of(now());

  /// 上がっていく学年の並び
  static const List<String> ladder = [
    '小1', '小2', '小3', '小4', '小5', '小6',
    '中1', '中2', '中3',
    '高1', '高2', '高3',
  ];

  /// [grade] を [steps] 年上げた学年。高3 を超えたら null（卒業）。並びに無い学年（その他）はそのまま
  static String? advance(String grade, int steps) {
    final i = ladder.indexOf(grade);
    if (i < 0 || steps <= 0) return grade;
    final j = i + steps;
    return j < ladder.length ? ladder[j] : null;
  }

  /// 小・中・高のどれか（並びに無ければ null）
  static String? stageOf(String? grade) {
    if (grade == null || !ladder.contains(grade)) return null;
    return grade.substring(0, 1);
  }

  /// [steps] 年上げる間に、小学校 → 中学校、中学校 → 高校に進むか（卒業は含まない）
  static bool crossesStage(String grade, int steps) {
    final to = advance(grade, steps);
    if (to == null) return false;
    final a = stageOf(grade), b = stageOf(to);
    return a != null && b != null && a != b;
  }
}
