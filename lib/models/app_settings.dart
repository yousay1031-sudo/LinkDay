
import '../data/audit.dart' show readTimestamp;
import '../data/jp_holidays.dart';
import 'shift.dart';
import '../data/fs_values.dart';

/// アプリ設定モデル
/// box: 'app_settings'  key: 'settings'
class AppSettings {
  String facilityName;

  String facilityAddress;

  double? facilityLat; // Geocoding 結果キャッシュ

  double? facilityLng;

  int vehicleCount; // 1〜5

  List<String> vehicleNames; // ["車両A", "車両B", ...]

  List<int> vehicleCapacities; // [5, 5, ...]（人数）

  int maxStudentsPerDay; // 1日最大利用者数

  String defaultPickupStart; // "08:30"

  String defaultDropoffEnd; // "16:30"

  DateTime updatedAt;

  // ── Day 6 patch: 2キー方式 ───────────────────────────────────
  // field 11/12 はオプション追加なので既存データには影響しない（null 扱い）

  /// Maps JavaScript API 用キー（リファラー制限 OK）
  /// Hive には保存せず SharedPreferences に移動したため、
  /// このフィールドは互換のみ保持（常に null）
  String? jsApiKeyLegacy; // reserved / unused

  /// REST API 用キー legacy storage（SharedPreferences に移行済み）
  String? restApiKeyLegacy; // reserved / unused

  // ── Day 11: 空き枠 LINE 通知 ─────────────────────────────────
  // fieldId 13/14 の追加のみ（既存データは null → 既定値で動作）。
  // 後方互換: 旧データ読み込み時は Hive が null を渡すため
  // コンストラクタのデフォルト引数が適用される。

  /// 空き枠通知の回答期限時刻（"HH:mm"）
  /// 文面に「○○時までにご連絡ください」として差し込む。
  String vacancyReplyDeadline;

  /// 空き枠通知の文面テンプレート
  /// プレースホルダ: {facility} {date} {deadline} {child}
  String vacancyMessageTemplate;

  // ── Day 14: 空き枠の応募受付時間 ─────────────────────────────
  // fieldId 15 の追加のみ（既存データは null → 既定 6 時間で動作）。

  /// 空き枠の応募受付時間（時間）。通知送信時から何時間で締め切るか。
  /// サーバー側でも 1〜24 に丸められる（Functions clampSlotTtlHours）。
  int slotTtlHours;

  // ── Day 15: 管理者 LINE userId ───────────────────────────────
  // fieldId 16 の追加のみ（既存データは null → 未設定として動作）。

  /// 管理者（事業所代表者）の LINE userId。
  /// 設定されていれば、応募の確定・取り消し時に管理者へ LINE 通知する。
  /// null = 未設定（通知しない。確定処理には影響しない）。
  /// 形式は 'U' + 32桁 16進（[isValidLineUserId]）。
  String? adminLineUserId;

  /// 業務日誌「その日の内容」の選択肢（ステップ3。設定で増減できる）。
  /// 日誌には選んだ名前をそのまま写して残すので、ここから消しても過去の日誌には残る。
  List<String> journalActivityOptions;

  /// 帰りのお送りも行うか（2026-12-01 追加。既定は「行わない」= false）。
  /// 行わない事業所では、送迎計画のお送りのタブ・人数・注意、翌日予約選択のお送り、
  /// 送迎ルート表 PDF のお送りを出さず、自動グループ分けもお迎えだけにする。
  /// 「行う」に戻すと今までどおり。すでにあるお送りのルートは消さない。
  bool dropoffEnabled;

  /// 担当者の切り替えに 4 桁の暗証番号を求めるか（予約。このステップでは常に false。
  /// 職員ごとの暗証番号は staff/{id} の pinHash / pinSalt。Firestore のみ）
  bool staffPinEnabled;

  // ── お迎えの便（2026-12-02 追加。項目の無い設定は既定値）─────────────
  // 現場の感覚がまだ固まっていないので、数字はすべて設定で調整できる。

  /// 同じ便にまとめる時刻の幅（分）。いちばん早い児童の時刻から、この幅に収まる児童を 1 つの便の候補にする
  int tripWindowMinutes;

  /// 着いてから待たせてよい時間（分）。1 台の最初の児童の時刻から最後の児童の時刻までが、
  /// または児童の時刻から車が出られる時刻までが、これを超えたら印を出す
  int maxWaitMinutes;

  /// 車が戻ってから次に出られるまでの時間（分）。その車が前の便で出た時刻（便の候補の時刻と、
  /// その車に乗る児童のいちばん早い時刻の、遅いほう）から数える（2026-12-04）
  int vehicleTurnaroundMinutes;

  /// 車 1 台あたりの便の上限
  int maxTripsPerVehicle;

  /// 次の便に回した児童の待ち時間（車が出られる時刻 − 児童の時刻）が [maxWaitMinutes] を
  /// 超えるとき、乗せずに「乗れていない児童」に入れるか（2026-12-04。既定は入れずに印を出す）
  bool dropLongWaitTrips;

  /// 下校から何分後に迎えに行くか（段2。2026-12-05。学校ごとに変えることもできる
  /// → schools/{id}.offsetMinutes）。お迎えの時刻 = 下校時刻 + この分
  int pickupAfterDismissalMinutes;

  /// 運転日誌を使うか（2026-12-13。既定は使わない）。使わない事業所では、ホームの入口・
  /// 送迎計画のルートの「この便の日誌」を出さない（画面をうるさくしない）
  bool drivingLogEnabled;

  /// 運転日誌: 前回からの差がこれを超えたら確かめる（km）
  int odometerJumpKm;

  // ── 出勤簿（2026-12-14 段A1・A2。項目の無い設定は既定値）────────────

  /// 出勤簿を使うか（既定は使わない。使わない事業所の画面には何も増やさない）
  bool timeClockEnabled;

  /// いつもの休憩の分（退勤のときに最初から入っている）
  int defaultBreakMinutes;

  /// 休憩の入れ方: 'minutes'（退勤のときに分で入れる）| 'press'（休憩に入る・戻るを押す）
  String breakInputMode;

  /// 押した時刻と受け取った時刻のずれの目安（分）。これ以上なら印を出す
  int clockSkewMinutes;

  /// 出勤からこの時間たっても退勤が無ければ「退勤なし」
  int noOutHours;

  /// 事業所が足した祝日（日付 → 名前）・外した祝日（日付）
  Map<String, String> holidaysAdded;
  List<String> holidaysRemoved;

  // ── シフトと事業所の暦（2026-12-14 段B0・B1。項目の無い設定は既定値）────────

  /// シフトを使うか（既定は使わない。使わない事業所の画面には何も増やさない）
  bool shiftEnabled;

  /// ふだんの開所の曜日（1=月 … 7=日）。月の暦はここから下書きする
  List<int> openWeekdays;

  /// 祝日を休業日にするか（既定はしない＝曜日のとおり）
  bool holidayClosed;

  /// 設定で足したシフトのマスの種類（最初からある休・有休・希望休・出勤は含めない）
  List<ShiftKind> shiftKinds;

  /// シフトの表の職員の並び（職員 ID。空なら登録の順。無い職員は後ろに登録の順）
  List<String> shiftStaffOrder;

  static const List<int> defaultOpenWeekdays = [1, 2, 3, 4, 5, 6];
  static const int maxShiftKinds = 12;

  /// 使うシフトの種類（code → 種類）
  Map<String, ShiftKind> get shiftKindMap =>
      {for (final k in effectiveShiftKinds(shiftKinds)) k.code: k};

  static const String breakModeMinutes = 'minutes';
  static const String breakModePress = 'press';
  static const int defaultDefaultBreakMinutes = 60;
  static const ({int min, int max, int step}) defaultBreakRange = (min: 0, max: 180, step: 5);
  static const int defaultClockSkewMinutes = 10;
  static const ({int min, int max, int step}) clockSkewRange = (min: 1, max: 60, step: 1);
  static const int defaultNoOutHours = 16;
  static const ({int min, int max, int step}) noOutHoursRange = (min: 8, max: 24, step: 1);

  /// 休憩を押して記録する形か
  bool get pressBreaks => breakInputMode == breakModePress;

  /// 出勤簿の「祝」に使う祝日（アプリの一覧 + 足したもの − 外したもの）
  Map<String, String> get holidays =>
      effectiveHolidays(added: holidaysAdded, removed: holidaysRemoved);

  static const int defaultOdometerJumpKm = 100;
  static const ({int min, int max, int step}) odometerJumpRange =
      (min: 10, max: 1000, step: 10);

  static const int defaultPickupAfterDismissalMinutes = 10;
  static const ({int min, int max, int step}) pickupAfterDismissalRange =
      (min: 0, max: 90, step: 5);

  static const int defaultTripWindowMinutes = 20;
  static const int defaultMaxWaitMinutes = 15;
  static const int defaultVehicleTurnaroundMinutes = 40;
  static const int defaultMaxTripsPerVehicle = 2;

  /// 設定できる範囲（最小・最大・1 回で変える量）
  static const ({int min, int max, int step}) tripWindowRange = (min: 5, max: 90, step: 5);
  static const ({int min, int max, int step}) maxWaitRange = (min: 0, max: 90, step: 5);
  static const ({int min, int max, int step}) turnaroundRange = (min: 10, max: 180, step: 5);
  static const ({int min, int max, int step}) maxTripsRange = (min: 1, max: 5, step: 1);

  static int clampTo(int? v, ({int min, int max, int step}) r, int def) {
    if (v == null) return def;
    if (v < r.min) return r.min;
    if (v > r.max) return r.max;
    return v;
  }

  AppSettings({
    this.facilityName = 'ココスタディ',
    this.facilityAddress = '北海道帯広市西5条南21丁目8 2階',
    this.facilityLat,
    this.facilityLng,
    this.vehicleCount = 2,
    List<String>? vehicleNames,
    List<int>? vehicleCapacities,
    this.maxStudentsPerDay = 10,
    this.defaultPickupStart = '08:30',
    this.defaultDropoffEnd = '16:30',
    DateTime? updatedAt,
    this.jsApiKeyLegacy,
    this.restApiKeyLegacy,
    String? vacancyReplyDeadline,
    String? vacancyMessageTemplate,
    int? slotTtlHours,
    String? adminLineUserId,
    this.staffPinEnabled = false,
    List<String>? journalActivityOptions,
    this.dropoffEnabled = false,
    int? tripWindowMinutes,
    int? maxWaitMinutes,
    int? vehicleTurnaroundMinutes,
    int? maxTripsPerVehicle,
    this.dropLongWaitTrips = false,
    int? pickupAfterDismissalMinutes,
    this.drivingLogEnabled = false,
    int? odometerJumpKm,
    this.timeClockEnabled = false,
    int? defaultBreakMinutes,
    String? breakInputMode,
    int? clockSkewMinutes,
    int? noOutHours,
    Map<String, String>? holidaysAdded,
    List<String>? holidaysRemoved,
    this.shiftEnabled = false,
    List<int>? openWeekdays,
    this.holidayClosed = false,
    List<ShiftKind>? shiftKinds,
    List<String>? shiftStaffOrder,
  })  : openWeekdays = ((openWeekdays ?? defaultOpenWeekdays).where((d) => d >= 1 && d <= 7).toSet().toList()
              ..sort()),
        shiftKinds = List<ShiftKind>.from(shiftKinds ?? const []),
        shiftStaffOrder = List<String>.from(shiftStaffOrder ?? const []),
        defaultBreakMinutes =
            clampTo(defaultBreakMinutes, defaultBreakRange, defaultDefaultBreakMinutes),
        breakInputMode =
            breakInputMode == breakModePress ? breakModePress : breakModeMinutes,
        clockSkewMinutes =
            clampTo(clockSkewMinutes, clockSkewRange, defaultClockSkewMinutes),
        noOutHours = clampTo(noOutHours, noOutHoursRange, defaultNoOutHours),
        holidaysAdded = Map<String, String>.from(holidaysAdded ?? const {}),
        holidaysRemoved = List<String>.from(holidaysRemoved ?? const []),
        odometerJumpKm =
            clampTo(odometerJumpKm, odometerJumpRange, defaultOdometerJumpKm),
        pickupAfterDismissalMinutes = clampTo(pickupAfterDismissalMinutes,
            pickupAfterDismissalRange, defaultPickupAfterDismissalMinutes),
        tripWindowMinutes =
            clampTo(tripWindowMinutes, tripWindowRange, defaultTripWindowMinutes),
        maxWaitMinutes = clampTo(maxWaitMinutes, maxWaitRange, defaultMaxWaitMinutes),
        vehicleTurnaroundMinutes = clampTo(
            vehicleTurnaroundMinutes, turnaroundRange, defaultVehicleTurnaroundMinutes),
        maxTripsPerVehicle =
            clampTo(maxTripsPerVehicle, maxTripsRange, defaultMaxTripsPerVehicle),
        journalActivityOptions = journalActivityOptions == null
            ? List<String>.from(defaultJournalActivityOptions)
            : normalizeJournalActivityOptions(journalActivityOptions),
        slotTtlHours = clampSlotTtlHours(slotTtlHours),
        adminLineUserId = normalizeAdminLineUserId(adminLineUserId),
        vacancyReplyDeadline =
            (vacancyReplyDeadline == null || vacancyReplyDeadline.isEmpty)
                ? defaultVacancyReplyDeadline
                : vacancyReplyDeadline,
        vacancyMessageTemplate =
            (vacancyMessageTemplate == null || vacancyMessageTemplate.isEmpty)
                ? defaultVacancyMessageTemplate
                : vacancyMessageTemplate,
        vehicleNames = vehicleNames ?? ['車両A', '車両B'],
        vehicleCapacities = vehicleCapacities ?? [5, 5],
        updatedAt = updatedAt ?? DateTime.now();

  /// 車両台数に合わせてリストの長さを調整したコピーを返す
  AppSettings adjustedForVehicleCount(int count) {
    final names = List<String>.generate(count, (i) {
      if (i < vehicleNames.length) return vehicleNames[i];
      return '車両${String.fromCharCode(65 + i)}'; // A, B, C...
    });
    final caps = List<int>.generate(count, (i) {
      if (i < vehicleCapacities.length) return vehicleCapacities[i];
      return 5;
    });
    return copyWithData({'vehicleCount': count, 'vehicleNames': names, 'vehicleCapacities': caps});
  }

  /// [changes] の項目だけを変えた写しを返す（項目名は [toFirestoreData] と同じ）。
  /// 設定の項目を足しても、ここと保存の処理を直さずに済むよう、全部の項目を
  /// [toFirestoreData] → [AppSettings.fromFirestore] で写す（落とした項目が既定値に戻らない）。
  AppSettings copyWithData(Map<String, Object?> changes) =>
      AppSettings.fromFirestore({...toFirestoreData(), ...changes});

  /// 画面の上のバーと PDF に出す事業所名。設定の事業所名が空（空白だけを含む）なら
  /// 「事業所名 未設定」
  String get facilityLabel {
    final name = facilityName.trim();
    return name.isEmpty ? '事業所名 未設定' : name;
  }

  // ── ステップ3: 業務日誌「その日の内容」の選択肢 ─────────────────

  /// 選択肢の初期値
  static const List<String> defaultJournalActivityOptions = [
    '外遊び',
    '室内遊び',
    '工作',
    '宿題・学習',
    'おやつ',
    '調理',
    '散歩',
    '音楽・リズム',
    '運動',
    '行事・イベント',
    '個別の活動',
  ];

  /// 1 つの選択肢の長さの上限・選択肢の数の上限
  static const int maxJournalActivityLength = 30;
  static const int maxJournalActivityCount = 50;

  /// 前後の空白を除き、空・重複・長すぎるものを除いて、上限までに切る（並びは保つ）
  static List<String> normalizeJournalActivityOptions(Iterable<String> src) {
    final out = <String>[];
    for (final raw in src) {
      final v = raw.trim();
      if (v.isEmpty || v.length > maxJournalActivityLength || out.contains(v)) {
        continue;
      }
      out.add(v);
      if (out.length >= maxJournalActivityCount) break;
    }
    return out;
  }

  // ── Day 15: 管理者 LINE userId の形式 ────────────────────────

  static final RegExp _lineUserIdRe = RegExp(r'^U[0-9a-fA-F]{32}$');

  /// LINE userId の形式か（'U' + 32桁 16進。functions の isValidLineUserId と一致）
  static bool isValidLineUserId(String? v) =>
      v != null && _lineUserIdRe.hasMatch(v.trim());

  /// 保存用に正規化する。前後空白を除き、空は null。
  /// 形式の検証は行わない（形式不正の拒否は SettingsService 側）。
  static String? normalizeAdminLineUserId(String? v) {
    if (v == null) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }

  /// 管理者通知が有効か（設定済みかつ形式 OK）
  bool get hasAdminLineUserId => isValidLineUserId(adminLineUserId);

  // ── Day 14: 応募受付時間の既定値・範囲 ───────────────────────

  /// 既定の受付時間（functions/src/config.ts の SLOT_TTL_HOURS と一致必須）
  static const int defaultSlotTtlHours = 6;

  /// 許可範囲（functions/src/config.ts の SLOT_TTL_MIN/MAX_HOURS と一致必須）
  static const int minSlotTtlHours = 1;
  static const int maxSlotTtlHours = 24;

  /// 受付時間を許可範囲に丸める。null・範囲外は既定値/境界へ。
  static int clampSlotTtlHours(int? v) {
    if (v == null) return defaultSlotTtlHours;
    if (v < minSlotTtlHours) return minSlotTtlHours;
    if (v > maxSlotTtlHours) return maxSlotTtlHours;
    return v;
  }

  // ── Day 11: 空き枠通知の既定値 ────────────────────────────────

  /// 回答期限の既定（当日 13:00 までに連絡をもらう運用を想定）
  static const String defaultVacancyReplyDeadline = '13:00';

  /// 通知文面の既定テンプレート
  static const String defaultVacancyMessageTemplate =
      '【{facility}】\n'
      '本日（{date}）、急なキャンセルにより空き枠が出ました。\n'
      'ご利用を希望される場合は {deadline} までにお電話でご連絡ください。\n'
      '※先着順となりますのでご了承ください。';

  /// テンプレートに値を差し込んだ通知文面を生成する
  ///
  /// [dateLabel] は「10/2」等の表示用日付。
  /// [childName] は児童名（テンプレートに {child} があれば差し込む）。
  String buildVacancyMessage({
    required String dateLabel,
    String childName = '',
  }) {
    return vacancyMessageTemplate
        .replaceAll('{facility}', facilityName)
        .replaceAll('{date}', dateLabel)
        .replaceAll('{deadline}', vacancyReplyDeadline)
        .replaceAll('{child}', childName);
  }

  /// 事業所の緯度経度が取得済みかどうか
  bool get hasGeocode => facilityLat != null && facilityLng != null;

  /// 座標文字列（デバッグ・表示用）
  String get geocodeLabel {
    if (!hasGeocode) return '未取得';
    return '${facilityLat!.toStringAsFixed(6)}, ${facilityLng!.toStringAsFixed(6)}';
  }

  // ── Firestore（facilities/{facilityId}/settings/app）──────────────
  // Maps の API キー（jsApiKeyLegacy / restApiKeyLegacy）は保存しない。
  // キーは SharedPreferences（端末ごと）に置く。

  /// 業務データの項目（記録欄・作成日時を除く）
  Map<String, dynamic> toFirestoreData() => {
        'facilityName': facilityName,
        'facilityAddress': facilityAddress,
        'facilityLat': facilityLat,
        'facilityLng': facilityLng,
        'vehicleCount': vehicleCount,
        'vehicleNames': List<String>.from(vehicleNames),
        'vehicleCapacities': List<int>.from(vehicleCapacities),
        'maxStudentsPerDay': maxStudentsPerDay,
        'defaultPickupStart': defaultPickupStart,
        'defaultDropoffEnd': defaultDropoffEnd,
        'vacancyReplyDeadline': vacancyReplyDeadline,
        'vacancyMessageTemplate': vacancyMessageTemplate,
        'slotTtlHours': slotTtlHours,
        'adminLineUserId': adminLineUserId,
        'staffPinEnabled': staffPinEnabled,
        'journalActivityOptions': List<String>.from(journalActivityOptions),
        'dropoffEnabled': dropoffEnabled,
        'tripWindowMinutes': tripWindowMinutes,
        'maxWaitMinutes': maxWaitMinutes,
        'vehicleTurnaroundMinutes': vehicleTurnaroundMinutes,
        'maxTripsPerVehicle': maxTripsPerVehicle,
        'dropLongWaitTrips': dropLongWaitTrips,
        'pickupAfterDismissalMinutes': pickupAfterDismissalMinutes,
        'drivingLogEnabled': drivingLogEnabled,
        'odometerJumpKm': odometerJumpKm,
        'timeClockEnabled': timeClockEnabled,
        'defaultBreakMinutes': defaultBreakMinutes,
        'breakInputMode': breakInputMode,
        'clockSkewMinutes': clockSkewMinutes,
        'noOutHours': noOutHours,
        'holidaysAdded': [
          for (final k in (holidaysAdded.keys.toList()..sort()))
            {'date': k, 'name': holidaysAdded[k]}
        ],
        'holidaysRemoved': [...holidaysRemoved]..sort(),
        'shiftEnabled': shiftEnabled,
        'openWeekdays': [...openWeekdays],
        'holidayClosed': holidayClosed,
        'shiftKinds': [for (final k in shiftKinds) k.toMap()],
        'shiftStaffOrder': [...shiftStaffOrder],
      };

  factory AppSettings.fromFirestore(Map<String, dynamic> d) {
    final defaults = AppSettings();
    return AppSettings(
      facilityName: readString(d['facilityName']) ?? defaults.facilityName,
      facilityAddress: readString(d['facilityAddress']) ?? defaults.facilityAddress,
      facilityLat: readDouble(d['facilityLat']),
      facilityLng: readDouble(d['facilityLng']),
      vehicleCount: readInt(d['vehicleCount'], defaults.vehicleCount),
      vehicleNames: d['vehicleNames'] is List
          ? readStringList(d['vehicleNames'])
          : null,
      vehicleCapacities: d['vehicleCapacities'] is List
          ? readIntList(d['vehicleCapacities'])
          : null,
      maxStudentsPerDay: readInt(d['maxStudentsPerDay'], defaults.maxStudentsPerDay),
      defaultPickupStart: readString(d['defaultPickupStart']) ?? defaults.defaultPickupStart,
      defaultDropoffEnd: readString(d['defaultDropoffEnd']) ?? defaults.defaultDropoffEnd,
      updatedAt: readTimestamp(d['updatedAt']),
      vacancyReplyDeadline: readString(d['vacancyReplyDeadline']),
      vacancyMessageTemplate: readString(d['vacancyMessageTemplate']),
      slotTtlHours: d['slotTtlHours'] is num ? (d['slotTtlHours'] as num).toInt() : null,
      adminLineUserId: readString(d['adminLineUserId']),
      staffPinEnabled: d['staffPinEnabled'] == true,
      // 未保存（項目なし）なら初期値。空のリストは「すべて消した」として空のまま
      journalActivityOptions: d['journalActivityOptions'] is List
          ? readStringList(d['journalActivityOptions'])
          : null,
      // 項目の無い設定（2026-12-01 より前）は「行わない」
      dropoffEnabled: d['dropoffEnabled'] == true,
      // 項目の無い設定（2026-12-02 より前）は既定値
      tripWindowMinutes: _intOrNull(d['tripWindowMinutes']),
      maxWaitMinutes: _intOrNull(d['maxWaitMinutes']),
      vehicleTurnaroundMinutes: _intOrNull(d['vehicleTurnaroundMinutes']),
      maxTripsPerVehicle: _intOrNull(d['maxTripsPerVehicle']),
      // 項目の無い設定（2026-12-04 より前）は「入れずに印を出す」
      dropLongWaitTrips: d['dropLongWaitTrips'] == true,
      // 項目の無い設定（2026-12-05 より前）は既定値（10 分）
      pickupAfterDismissalMinutes: _intOrNull(d['pickupAfterDismissalMinutes']),
      // 項目の無い設定（2026-12-13 より前）は「使わない」・既定値（100km）
      drivingLogEnabled: d['drivingLogEnabled'] == true,
      odometerJumpKm: _intOrNull(d['odometerJumpKm']),
      // 項目の無い設定（2026-12-14 より前）は「使わない」・既定値
      timeClockEnabled: d['timeClockEnabled'] == true,
      defaultBreakMinutes: _intOrNull(d['defaultBreakMinutes']),
      breakInputMode: readString(d['breakInputMode']),
      clockSkewMinutes: _intOrNull(d['clockSkewMinutes']),
      noOutHours: _intOrNull(d['noOutHours']),
      holidaysAdded: {
        if (d['holidaysAdded'] is List)
          for (final e in d['holidaysAdded'] as List)
            if (e is Map && e['date'] is String && e['name'] is String)
              e['date'] as String: e['name'] as String
      },
      holidaysRemoved: d['holidaysRemoved'] is List
          ? readStringList(d['holidaysRemoved'])
          : null,
      // 項目の無い設定（2026-12-14 より前）は「使わない」・月〜土・祝日は曜日のとおり
      shiftEnabled: d['shiftEnabled'] == true,
      openWeekdays: d['openWeekdays'] is List ? readIntList(d['openWeekdays']) : null,
      holidayClosed: d['holidayClosed'] == true,
      shiftKinds: d['shiftKinds'] is List
          ? [
              for (final e in d['shiftKinds'] as List)
                if (ShiftKind.fromMap(e) case final k?) k
            ]
          : null,
      shiftStaffOrder:
          d['shiftStaffOrder'] is List ? readStringList(d['shiftStaffOrder']) : null,
    );
  }

  static int? _intOrNull(Object? v) => v is num ? v.toInt() : null;
}
