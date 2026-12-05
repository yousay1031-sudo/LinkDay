import 'package:uuid/uuid.dart';

import '../data/audit.dart' show readTimestamp;
import '../data/fs_values.dart';
import '../utils/school_year.dart';
import 'pickup_choice.dart';

/// 顧客（児童）モデル
///
/// 保存先: Firestore facilities/{facilityId}/customers/{id}（[toFirestoreData] /
/// [Customer.fromFirestore]）。Hive の注釈は段階8で削除する（現在は未使用）。
class Customer {
  final String id;

  String name; // 氏名（必須）

  String nameKana; // ふりがな（カタカナで保存・必須）

  DateTime? birthday; // 生年月日

  String? gender; // 性別: '男児' / '女児'

  String? phone; // 電話番号

  String? lineUserId; // LINE通知用ID

  String? guardianName; // 保護者氏名

  String? guardianPhone; // 保護者電話番号

  String? recipientCertNumber; // 受給者証番号

  DateTime? recipientCertExpiry; // 受給者証有効期限

  int monthlyAvailableDays; // 月間支給量（デフォルト23）

  int currentMonthUsedDays; // 当月利用日数（デフォルト0）

  List<int> regularDays; // 定期利用曜日: 1=月, 2=火, 3=水, 4=木, 5=金, 6=土, 7=日

  List<String> transportLocations; // 送迎場所（最大3箇所）

  String? notes; // 備考

  DateTime createdAt;

  DateTime updatedAt;

  bool isActive; // 在籍中フラグ（デフォルト true）

  // ── Day 8: 送迎場所ジオコーディング ─────────────────────────────
  // transportLocations[i] に対応。長さは transportLocations と同期させる。
  // Hive には primitive のみ保存（record 型はシリアライズ不可のため分割）。

  List<double?> transportLocationLats; // 採用済み緯度（未解決は null）

  List<double?> transportLocationLngs; // 採用済み経度（未解決は null）

  List<String> transportLocationStatus; // 'unresolved' / 'resolved' / 'manual' / 'failed'

  // ── Day 8 修正: 採用根拠メタデータ ───────────────────────────────
  // 誤ジオコード（「日本」・市全域重心・県外ヒット）の検出と一括解除のため、
  // 採用した候補の formattedAddress と types を保持する。
  // 旧データ（未保存）は null → 「根拠不明の自動採用」として扱う。

  List<String?> transportLocationFormatted; // 採用候補の formattedAddress

  List<String?> transportLocationTypes; // 採用候補の types（カンマ区切り）

  /// 在籍終了にした日時（在籍中・未記録は null）。Firestore のみ。
  DateTime? deactivatedAt;

  // ── お迎え先（2026-12-01 追加）────────────────────────────────
  // 事業所が行うのはお迎えだけ。送迎場所 1〜3 をお迎え先の候補として使う。

  /// 送迎場所 i の呼び名（例: 自宅・五中・母職場。空・未設定は null）。
  /// 長さは transportLocations と同じにそろえる。
  List<String?> transportLocationLabels;

  /// ふだんのお迎え先（送迎場所の番号 0〜2。未設定は null）
  int? usualPickupIndex;

  /// ふだんは「お迎えなし」（true のとき [usualPickupIndex] は使わない）
  bool usualNoPickup;

  // ── 学校・学年（2026-12-02 追加）───────────────────────────────
  // お迎えの時刻を、同じ学校・同じ学年の児童にまとめて入れるために使う。

  // 学年は「何年度の時点か」（[gradeYear]）と一緒に保存し、今の年度との差だけ上げて見せる
  // （段2 の 3。2026-12-05。年度は 4 月 1 日に切り替わる。[SchoolYear]）。
  // 保存の値は [storedSchool] / [storedGrade]、画面や計算で使うのは [school] / [grade]。

  /// 保存した学校（文字。未設定は null）
  final String? storedSchool;

  /// 保存した学年（[gradeYear] 年度の時点。[kGrades] のどれか。未設定は null）
  final String? storedGrade;

  /// [storedGrade] が何年度の時点か（年度の無い今のデータは 2026 年度として読む）
  final int gradeYear;

  /// 学年を自動で上げない（児童ごと）
  final bool noAutoAdvanceGrade;

  /// 進学しても学校は変わらない（義務教育学校など。児童ごと）
  final bool keepSchoolOnAdvance;

  /// 今の年度までに上がった年数（「その他」・自動で上げない児童は 0）
  int get gradeSteps {
    final g = storedGrade;
    if (g == null || noAutoAdvanceGrade || !SchoolYear.ladder.contains(g)) return 0;
    final d = SchoolYear.current - gradeYear;
    return d < 0 ? 0 : d;
  }

  /// 今の年度の学年（卒業した児童は null。[gradeLabel] は「卒業」）
  String? get grade {
    final g = storedGrade;
    if (g == null) return null;
    return SchoolYear.advance(g, gradeSteps);
  }

  /// 高3 の次の年度になった（利用が続くかを確かめる）
  bool get isGraduated => storedGrade != null && gradeSteps > 0 && grade == null;

  /// 画面に出す学年（卒業は「卒業」）
  String? get gradeLabel => isGraduated ? '卒業' : grade;

  /// 小学校 → 中学校、中学校 → 高校に進んだので、学校の確認が要る（学校は未設定として扱う）
  bool get needsSchoolCheck =>
      !keepSchoolOnAdvance &&
      !isGraduated &&
      gradeSteps > 0 &&
      SchoolYear.crossesStage(storedGrade!, gradeSteps);

  /// 今の学校（進学して学校の確認が要るときは null）
  String? get school => needsSchoolCheck ? null : storedSchool;

  /// 進学する前の学校（学校の確認が要るときだけ）
  String? get previousSchool => needsSchoolCheck ? storedSchool : null;

  /// 学年の選択肢（小1〜小6、中1〜中3、高1〜高3、その他）
  static const List<String> kGrades = [
    '小1', '小2', '小3', '小4', '小5', '小6',
    '中1', '中2', '中3',
    '高1', '高2', '高3',
    'その他',
  ];

  /// 学年の書き方を [kGrades] にそろえる（「小学1年」「中学校３年」「高校2年生」なども読む。
  /// 読めなければ null）
  static String? normalizeGrade(String? raw) {
    if (raw == null) return null;
    var s = raw.replaceAll(RegExp(r'[\s　]+'), '');
    if (s.isEmpty) return null;
    // 全角の数字を半角に
    s = String.fromCharCodes(s.runes.map((r) => r >= 0xFF10 && r <= 0xFF19 ? r - 0xFEE0 : r));
    if (kGrades.contains(s)) return s;
    final m = RegExp(r'^(小|中|高)(?:学校|学|校)?([1-6])(?:年生?)?$').firstMatch(s);
    if (m == null) return null;
    final n = int.parse(m.group(2)!);
    if (m.group(1) != '小' && n > 3) return null;
    return '${m.group(1)}$n';
  }

  Customer({
    String? id,
    required this.name,
    required this.nameKana,
    this.birthday,
    this.gender,
    this.phone,
    this.lineUserId,
    this.guardianName,
    this.guardianPhone,
    this.recipientCertNumber,
    this.recipientCertExpiry,
    this.monthlyAvailableDays = 23,
    this.currentMonthUsedDays = 0,
    List<int>? regularDays,
    List<String>? transportLocations,
    this.notes,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.isActive = true,
    List<double?>? transportLocationLats,
    List<double?>? transportLocationLngs,
    List<String>? transportLocationStatus,
    List<String?>? transportLocationFormatted,
    List<String?>? transportLocationTypes,
    this.deactivatedAt,
    List<String?>? transportLocationLabels,
    this.usualPickupIndex,
    this.usualNoPickup = false,
    String? school,
    String? grade,
    int? gradeYear,
    this.noAutoAdvanceGrade = false,
    this.keepSchoolOnAdvance = false,
  })  : storedSchool = school,
        storedGrade = grade,
        gradeYear = gradeYear ?? SchoolYear.current,
        id = id ?? const Uuid().v4(),
        regularDays = regularDays ?? [],
        transportLocations = transportLocations ?? [],
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now(),
        transportLocationLats = _alignNullable(
            transportLocationLats, (transportLocations ?? []).length),
        transportLocationLngs = _alignNullable(
            transportLocationLngs, (transportLocations ?? []).length),
        transportLocationStatus = _alignStatus(
            transportLocationStatus, (transportLocations ?? []).length),
        transportLocationFormatted = _alignStrings(
            transportLocationFormatted, (transportLocations ?? []).length),
        transportLocationTypes = _alignStrings(
            transportLocationTypes, (transportLocations ?? []).length),
        transportLocationLabels = _alignStrings(
            transportLocationLabels, (transportLocations ?? []).length);

  // ── Day 8: 座標ステータス定数 ──
  static const String locUnresolved = 'unresolved';
  static const String locResolved = 'resolved'; // 自動採用（候補1件）
  static const String locManual = 'manual'; // ユーザー選択/微調整
  static const String locFailed = 'failed';

  /// 長さを transportLocations に合わせる（旧データは null 埋め）
  static List<double?> _alignNullable(List<double?>? src, int n) {
    final out = List<double?>.filled(n, null, growable: true);
    if (src != null) {
      for (int i = 0; i < n && i < src.length; i++) {
        out[i] = src[i];
      }
    }
    return out;
  }

  static List<String?> _alignStrings(List<String?>? src, int n) {
    final out = List<String?>.filled(n, null, growable: true);
    if (src != null) {
      for (int i = 0; i < n && i < src.length; i++) {
        out[i] = src[i];
      }
    }
    return out;
  }

  static List<String> _alignStatus(List<String>? src, int n) {
    final out = List<String>.filled(n, locUnresolved, growable: true);
    if (src != null) {
      for (int i = 0; i < n && i < src.length; i++) {
        out[i] = src[i];
      }
    }
    return out;
  }

  /// 送迎場所 i の採用済み座標（未解決なら null）
  ({double lat, double lng})? transportCoord(int i) {
    if (i < 0 || i >= transportLocationLats.length || i >= transportLocationLngs.length) {
      return null;
    }
    final lat = transportLocationLats[i];
    final lng = transportLocationLngs[i];
    if (lat == null || lng == null) return null;
    return (lat: lat, lng: lng);
  }

  /// 送迎場所 i の解決状態
  String transportStatus(int i) =>
      (i >= 0 && i < transportLocationStatus.length)
          ? transportLocationStatus[i]
          : locUnresolved;

  /// 送迎場所 i が座標解決済み（resolved / manual かつ座標あり）か
  bool isTransportResolved(int i) {
    final st = transportStatus(i);
    return (st == locResolved || st == locManual) && transportCoord(i) != null;
  }

  /// 送迎場所 i の採用根拠（formattedAddress）。未記録なら null
  String? transportFormatted(int i) =>
      (i >= 0 && i < transportLocationFormatted.length)
          ? transportLocationFormatted[i]
          : null;

  /// 送迎場所 i の採用根拠 types（未記録なら空）
  List<String> transportTypes(int i) {
    final raw = (i >= 0 && i < transportLocationTypes.length)
        ? transportLocationTypes[i]
        : null;
    if (raw == null || raw.trim().isEmpty) return const [];
    return raw.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
  }

  /// 送迎場所 1〜3 の入力欄（空欄を含む）の番号 [i] が、空欄を詰めて保存したあとの
  /// 何番目になるか（その欄が空・範囲外なら null）。顧客の編集と取り込みで使う。
  static int? compactedIndex(List<String> slots, int? i) {
    if (i == null || i < 0 || i >= slots.length) return null;
    if (slots[i].trim().isEmpty) return null;
    var n = 0;
    for (var k = 0; k < i; k++) {
      if (slots[k].trim().isNotEmpty) n++;
    }
    return n;
  }

  /// 送迎場所 i の呼び名（未設定は null）
  String? transportLabel(int i) {
    final v = i >= 0 && i < transportLocationLabels.length
        ? transportLocationLabels[i]?.trim()
        : null;
    return (v == null || v.isEmpty) ? null : v;
  }

  /// 送迎場所 i の表示名（呼び名、無ければ「送迎場所N」）
  String transportPlaceName(int i) =>
      PickupChoice.placeName(transportLocationLabels, i);

  /// お迎え先の表示（「自宅　住所」「送迎場所2　住所」「お迎えなし」）
  String pickupPlaceText(PickupChoice choice) {
    if (choice.isNone) return PickupChoice.noneLabel;
    final i = choice.index!;
    if (i < 0 || i >= transportLocations.length) return '送迎場所未登録';
    return '${transportPlaceName(i)}　${transportLocations[i]}';
  }

  /// ふだんのお迎え先（未設定なら null。登録の無い番号も null）
  PickupChoice? get usualPickup {
    if (usualNoPickup) return const PickupChoice.none();
    final i = usualPickupIndex;
    if (i == null || i < 0 || i >= transportLocations.length) return null;
    return PickupChoice.location(i);
  }

  /// 採用根拠メタデータが記録されているか（旧データは false）
  bool hasTransportMeta(int i) =>
      (transportFormatted(i) ?? '').trim().isNotEmpty || transportTypes(i).isNotEmpty;

  /// 送迎場所 i の座標を設定する（status 付き）
  ///
  /// [formatted] / [types] は採用した候補の根拠。地図微調整や解除では null を渡す。
  void setTransportCoord(
    int i,
    double? lat,
    double? lng,
    String status, {
    String? formatted,
    List<String>? types,
  }) {
    while (transportLocationLats.length <= i) {
      transportLocationLats.add(null);
    }
    while (transportLocationLngs.length <= i) {
      transportLocationLngs.add(null);
    }
    while (transportLocationStatus.length <= i) {
      transportLocationStatus.add(locUnresolved);
    }
    while (transportLocationFormatted.length <= i) {
      transportLocationFormatted.add(null);
    }
    while (transportLocationTypes.length <= i) {
      transportLocationTypes.add(null);
    }
    transportLocationLats[i] = lat;
    transportLocationLngs[i] = lng;
    transportLocationStatus[i] = status;
    transportLocationFormatted[i] = formatted;
    transportLocationTypes[i] = (types == null || types.isEmpty) ? null : types.join(',');
  }

  /// 月間残日数を返す
  int get remainingDays => monthlyAvailableDays - currentMonthUsedDays;

  /// 受給者証の残日数を返す（期限なしの場合 null）
  int? get certExpiryDaysLeft {
    if (recipientCertExpiry == null) return null;
    final today = DateTime.now();
    final todayDate = DateTime(today.year, today.month, today.day);
    final expiryDate = DateTime(
      recipientCertExpiry!.year,
      recipientCertExpiry!.month,
      recipientCertExpiry!.day,
    );
    return expiryDate.difference(todayDate).inDays;
  }

  /// 受給者証が期限切れかどうか
  bool get isCertExpired {
    final days = certExpiryDaysLeft;
    return days != null && days < 0;
  }

  /// 定期利用曜日を文字列リストで返す（例: ['月', '水', '金']）
  List<String> get regularDayLabels {
    // 2026-12-01: 日曜（7）も出す（取り込みで日曜を含む児童が入るため）
    const labels = {1: '月', 2: '火', 3: '水', 4: '木', 5: '金', 6: '土', 7: '日'};
    return regularDays.map((d) => labels[d] ?? '').where((s) => s.isNotEmpty).toList();
  }

  /// 編集用にコピーを作成（updatedAt を現在時刻に更新）
  Customer copyWith({
    String? name,
    String? nameKana,
    DateTime? birthday,
    String? gender,
    String? phone,
    String? lineUserId,
    String? guardianName,
    String? guardianPhone,
    String? recipientCertNumber,
    DateTime? recipientCertExpiry,
    int? monthlyAvailableDays,
    int? currentMonthUsedDays,
    List<int>? regularDays,
    List<String>? transportLocations,
    String? notes,
    bool? isActive,
    List<double?>? transportLocationLats,
    List<double?>? transportLocationLngs,
    List<String>? transportLocationStatus,
    List<String?>? transportLocationFormatted,
    List<String?>? transportLocationTypes,
    List<String?>? transportLocationLabels,
    int? usualPickupIndex,
    bool? usualNoPickup,
    bool clearUsualPickup = false,
    String? school,
    String? grade,
    bool? noAutoAdvanceGrade,
    bool? keepSchoolOnAdvance,
  }) {
    // 学校か学年を変えたときは今の年度の値で保存し直す。変えないときは保存の値のまま
    final rebase = school != null || grade != null;
    return Customer(
      id: id,
      name: name ?? this.name,
      nameKana: nameKana ?? this.nameKana,
      birthday: birthday ?? this.birthday,
      gender: gender ?? this.gender,
      phone: phone ?? this.phone,
      lineUserId: lineUserId ?? this.lineUserId,
      guardianName: guardianName ?? this.guardianName,
      guardianPhone: guardianPhone ?? this.guardianPhone,
      recipientCertNumber: recipientCertNumber ?? this.recipientCertNumber,
      recipientCertExpiry: recipientCertExpiry ?? this.recipientCertExpiry,
      monthlyAvailableDays: monthlyAvailableDays ?? this.monthlyAvailableDays,
      currentMonthUsedDays: currentMonthUsedDays ?? this.currentMonthUsedDays,
      regularDays: regularDays ?? List.from(this.regularDays),
      transportLocations: transportLocations ?? List.from(this.transportLocations),
      notes: notes ?? this.notes,
      createdAt: createdAt,
      updatedAt: DateTime.now(),
      isActive: isActive ?? this.isActive,
      transportLocationLats:
          transportLocationLats ?? List<double?>.from(this.transportLocationLats),
      transportLocationLngs:
          transportLocationLngs ?? List<double?>.from(this.transportLocationLngs),
      transportLocationStatus:
          transportLocationStatus ?? List<String>.from(this.transportLocationStatus),
      transportLocationFormatted: transportLocationFormatted ??
          List<String?>.from(this.transportLocationFormatted),
      transportLocationTypes:
          transportLocationTypes ?? List<String?>.from(this.transportLocationTypes),
      deactivatedAt: deactivatedAt,
      transportLocationLabels: transportLocationLabels ??
          List<String?>.from(this.transportLocationLabels),
      usualPickupIndex: clearUsualPickup
          ? null
          : (usualPickupIndex ?? this.usualPickupIndex),
      usualNoPickup: usualNoPickup ?? this.usualNoPickup,
      school: rebase ? (school ?? this.school) : storedSchool,
      grade: rebase ? (grade ?? this.grade) : storedGrade,
      gradeYear: rebase ? null : gradeYear,
      noAutoAdvanceGrade: noAutoAdvanceGrade ?? this.noAutoAdvanceGrade,
      keepSchoolOnAdvance: keepSchoolOnAdvance ?? this.keepSchoolOnAdvance,
    );
  }

  // ── Firestore ─────────────────────────────────────────────────────
  //
  // 送迎場所は、Hive では 6 本の並列リストだったものを 1 つの配列
  // transportLocations: [{address, lat, lng, status, formattedAddress, types[]}]
  // にまとめる（長さのずれをなくすため）。
  // createdAt / updatedAt / updatedBy* / deactivatedAt は書き込み側で付ける。

  static const String fIsActive = 'isActive';
  static const String fDeactivatedAt = 'deactivatedAt';
  static const String fCurrentMonthUsedDays = 'currentMonthUsedDays';
  static const String fUsualPickupIndex = 'usualPickupIndex';
  static const String fUsualNoPickup = 'usualNoPickup';
  static const String fSchool = 'school';
  static const String fGrade = 'grade';
  static const String fGradeYear = 'gradeYear';
  static const String fNoAutoAdvanceGrade = 'noAutoAdvanceGrade';
  static const String fKeepSchoolOnAdvance = 'keepSchoolOnAdvance';

  /// 業務データの項目（記録欄・日時を除く）。差分の比較にも使う。
  Map<String, dynamic> toFirestoreData() => {
        'name': name,
        'nameKana': nameKana,
        'birthday': dateOnlyToString(birthday),
        'gender': gender,
        'phone': phone,
        'lineUserId': lineUserId,
        'guardianName': guardianName,
        'guardianPhone': guardianPhone,
        'recipientCertNumber': recipientCertNumber,
        'recipientCertExpiry': dateOnlyToString(recipientCertExpiry),
        'monthlyAvailableDays': monthlyAvailableDays,
        fCurrentMonthUsedDays: currentMonthUsedDays,
        'regularDays': List<int>.from(regularDays),
        'transportLocations': [
          for (var i = 0; i < transportLocations.length; i++)
            {
              'address': transportLocations[i],
              'lat': i < transportLocationLats.length ? transportLocationLats[i] : null,
              'lng': i < transportLocationLngs.length ? transportLocationLngs[i] : null,
              'status': transportStatus(i),
              'formattedAddress': transportFormatted(i),
              'types': transportTypes(i),
              'label': transportLabel(i),
            },
        ],
        'notes': notes,
        fIsActive: isActive,
        fUsualPickupIndex: usualPickupIndex,
        fUsualNoPickup: usualNoPickup,
        fSchool: storedSchool,
        fGrade: storedGrade,
        // 学年が無ければ年度も持たない
        fGradeYear: storedGrade == null ? null : gradeYear,
        fNoAutoAdvanceGrade: noAutoAdvanceGrade,
        fKeepSchoolOnAdvance: keepSchoolOnAdvance,
      };

  factory Customer.fromFirestore(String id, Map<String, dynamic> d) {
    final locs = d['transportLocations'] is List
        ? [for (final e in d['transportLocations'] as List) if (e is Map) e]
        : const <Map>[];
    final types = [
      for (final l in locs) readStringList(l['types']),
    ];
    return Customer(
      id: id,
      name: readString(d['name']) ?? '',
      nameKana: readString(d['nameKana']) ?? '',
      birthday: dateOnlyFromString(d['birthday']),
      gender: readString(d['gender']),
      phone: readString(d['phone']),
      lineUserId: readString(d['lineUserId']),
      guardianName: readString(d['guardianName']),
      guardianPhone: readString(d['guardianPhone']),
      recipientCertNumber: readString(d['recipientCertNumber']),
      recipientCertExpiry: dateOnlyFromString(d['recipientCertExpiry']),
      monthlyAvailableDays: readInt(d['monthlyAvailableDays'], 23),
      currentMonthUsedDays: readInt(d[fCurrentMonthUsedDays], 0),
      regularDays: readIntList(d['regularDays']),
      transportLocations: [for (final l in locs) readString(l['address']) ?? ''],
      notes: readString(d['notes']),
      createdAt: readTimestamp(d['createdAt']),
      updatedAt: readTimestamp(d['updatedAt']),
      isActive: d[fIsActive] is bool ? d[fIsActive] as bool : true,
      transportLocationLats: [for (final l in locs) readDouble(l['lat'])],
      transportLocationLngs: [for (final l in locs) readDouble(l['lng'])],
      transportLocationStatus: [
        for (final l in locs) readString(l['status']) ?? locUnresolved,
      ],
      transportLocationFormatted: [
        for (final l in locs) readString(l['formattedAddress']),
      ],
      transportLocationTypes: [
        for (final t in types) t.isEmpty ? null : t.join(','),
      ],
      deactivatedAt: readTimestamp(d[fDeactivatedAt]),
      transportLocationLabels: [
        for (final l in locs) readString(l['label']),
      ],
      usualPickupIndex: d[fUsualPickupIndex] is num
          ? (d[fUsualPickupIndex] as num).toInt()
          : null,
      usualNoPickup: d[fUsualNoPickup] == true,
      school: readString(d[fSchool]),
      grade: normalizeGrade(readString(d[fGrade])),
      // 年度の無い今のデータ（2026-12-05 より前）は 2026 年度の学年として読む（書き換えない）
      gradeYear: d[fGradeYear] is num ? (d[fGradeYear] as num).toInt() : SchoolYear.legacyYear,
      noAutoAdvanceGrade: d[fNoAutoAdvanceGrade] == true,
      keepSchoolOnAdvance: d[fKeepSchoolOnAdvance] == true,
    );
  }
}
