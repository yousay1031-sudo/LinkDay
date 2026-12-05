import '../data/fs_values.dart';
import '../utils/clock_time.dart';

/// 学校ごとの下校時刻の表（段2。2026-12-05）
///
/// 保存先: facilities/{facilityId}/schools/{id}（1 校 1 文書）。
/// - 下校の型（最初は「4時間」「5時間」「6時間」。足す・名前を変えることができる）
/// - 学年のまとまり（最初は「全学年」の 1 つ）。まとまりごとに、型ごとの下校時刻を持つ。
///   2 つ目からのまとまりは対象の学年を持ち、どれにも入らない学年は 1 つ目のまとまり
/// - 「下校から何分後に迎えに行くか」をこの学校だけ変えるとき [offsetMinutes]（無ければ全体の設定）
class SchoolTimetable {
  final String id;

  /// 学校名（児童の「学校」と同じ書き方。前後の空白は無視して比べる）
  final String name;

  /// この学校だけの「下校から迎えに行くまで」（分）。null は全体の設定
  final int? offsetMinutes;

  final List<DismissalType> types;
  final List<GradeBand> bands;

  const SchoolTimetable({
    required this.id,
    required this.name,
    this.offsetMinutes,
    required this.types,
    required this.bands,
  });

  /// 最初の型
  static const List<DismissalType> defaultTypes = [
    DismissalType(id: 't4', name: '4時間'),
    DismissalType(id: 't5', name: '5時間'),
    DismissalType(id: 't6', name: '6時間'),
  ];

  /// 新しく登録した学校（型は 3 つ、まとまりは「全学年」だけ、時刻は空）
  factory SchoolTimetable.create(String id, String name) => SchoolTimetable(
        id: id,
        name: normalizeName(name),
        types: defaultTypes,
        bands: const [GradeBand(id: 'all', name: '全学年', grades: [], times: {})],
      );

  /// 学校名の比べ方（前後の空白を除き、続く空白・全角の空白を 1 つの半角にする）
  static String normalizeName(String? s) =>
      (s ?? '').replaceAll(RegExp(r'[\s　]+'), ' ').trim();

  /// その学年のまとまり（2 つ目から探し、無ければ 1 つ目）
  GradeBand bandFor(String? grade) {
    for (final b in bands.skip(1)) {
      if (grade != null && b.grades.contains(grade)) return b;
    }
    return bands.first;
  }

  DismissalType? typeById(String? id) {
    for (final t in types) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// その学年・その型の下校時刻（"14:25"。空なら null）
  String? dismissalOf(String? grade, String typeId) =>
      ClockTime.normalize(bandFor(grade).times[typeId]);

  /// 迎えに行くまでの分（この学校の値、無ければ全体の設定）
  int offsetOr(int globalOffset) => offsetMinutes ?? globalOffset;

  /// お迎えの時刻（下校時刻 + 迎えに行くまでの分）。下校時刻が空なら null
  String? pickupTimeOf(String? grade, String typeId, int globalOffset) {
    final m = ClockTime.toMinutes(dismissalOf(grade, typeId));
    return m == null ? null : ClockTime.format(m + offsetOr(globalOffset));
  }

  /// 新しい型の ID（ほかと重ならない）
  String newTypeId() {
    var i = types.length + 1;
    while (types.any((t) => t.id == 'x$i')) {
      i++;
    }
    return 'x$i';
  }

  /// 新しいまとまりの ID
  String newBandId() {
    var i = bands.length + 1;
    while (bands.any((b) => b.id == 'b$i')) {
      i++;
    }
    return 'b$i';
  }

  SchoolTimetable copyWith({
    int? offsetMinutes,
    bool clearOffset = false,
    List<DismissalType>? types,
    List<GradeBand>? bands,
  }) =>
      SchoolTimetable(
        id: id,
        name: name,
        offsetMinutes: clearOffset ? null : (offsetMinutes ?? this.offsetMinutes),
        types: types ?? this.types,
        bands: bands ?? this.bands,
      );

  Map<String, dynamic> toFirestoreData() => {
        'name': name,
        'offsetMinutes': offsetMinutes,
        'types': [for (final t in types) {'id': t.id, 'name': t.name}],
        'bands': [
          for (final b in bands)
            {
              'id': b.id,
              'name': b.name,
              'grades': List<String>.from(b.grades),
              'times': {
                for (final e in b.times.entries)
                  if (ClockTime.normalize(e.value) != null) e.key: ClockTime.normalize(e.value),
              },
            },
        ],
      };

  factory SchoolTimetable.fromFirestore(String id, Map<String, dynamic> d) {
    final types = <DismissalType>[
      if (d['types'] is List)
        for (final t in d['types'] as List)
          if (t is Map && t['id'] is String && (t['id'] as String).isNotEmpty)
            DismissalType(id: t['id'] as String, name: readString(t['name']) ?? ''),
    ];
    final bands = <GradeBand>[
      if (d['bands'] is List)
        for (final b in d['bands'] as List)
          if (b is Map && b['id'] is String)
            GradeBand(
              id: b['id'] as String,
              name: readString(b['name']) ?? '',
              grades: readStringList(b['grades']),
              times: {
                if (b['times'] is Map)
                  for (final e in (b['times'] as Map).entries)
                    if (e.key is String && ClockTime.normalize(readString(e.value)) != null)
                      e.key as String: ClockTime.normalize(readString(e.value))!,
              },
            ),
    ];
    return SchoolTimetable(
      id: id,
      name: normalizeName(readString(d['name'])),
      offsetMinutes: d['offsetMinutes'] is num ? (d['offsetMinutes'] as num).toInt() : null,
      types: types.isEmpty ? defaultTypes : types,
      bands: bands.isEmpty
          ? const [GradeBand(id: 'all', name: '全学年', grades: [], times: {})]
          : bands,
    );
  }
}

/// 下校の型（「5時間」「短縮」「午前授業」など）
class DismissalType {
  final String id;
  final String name;
  const DismissalType({required this.id, required this.name});

  DismissalType rename(String n) => DismissalType(id: id, name: n);
}

/// 学年のまとまり（例: 低学年 小1〜小3）。[times] は 型の ID → 下校時刻
class GradeBand {
  final String id;
  final String name;

  /// 対象の学年（1 つ目のまとまりでは使わない: ほかのまとまりに入らない学年すべて）
  final List<String> grades;
  final Map<String, String> times;

  const GradeBand({
    required this.id,
    required this.name,
    required this.grades,
    required this.times,
  });

  GradeBand copyWith({String? name, List<String>? grades, Map<String, String>? times}) =>
      GradeBand(
        id: id,
        name: name ?? this.name,
        grades: grades ?? this.grades,
        times: times ?? this.times,
      );

  /// 型の時刻を入れる（null は空にする）
  GradeBand withTime(String typeId, String? time) {
    final t = Map<String, String>.from(times);
    final n = ClockTime.normalize(time);
    if (n == null) {
      t.remove(typeId);
    } else {
      t[typeId] = n;
    }
    return copyWith(times: t);
  }
}
