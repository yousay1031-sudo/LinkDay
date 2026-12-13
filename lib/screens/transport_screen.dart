import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../services/pickup_plan.dart';
import '../services/pickup_confirm_service.dart';
import 'pickup_confirm_screen.dart';
import 'timetable_input_screen.dart';
import '../widgets/pickup_time_dialog.dart';
import '../widgets/pickup_choice_dialog.dart';
import '../verify/verify_config.dart';
import '../verify/verify_faults.dart';
import '../models/transport_load.dart';
import '../models/transport_plan.dart';
import '../models/weekly_schedule.dart';
import '../services/customer_service.dart';
import '../services/settings_service.dart';
import '../services/transport_pdf_service.dart';
import '../data/staff_session.dart';
import '../services/transport_plan_service.dart';
import '../services/weekly_schedule_service.dart';
import '../theme/app_motion.dart';
import '../theme/app_theme.dart';
import '../utils/clock_time.dart';
import '../utils/load_sequencer.dart';
import '../widgets/motion/app_buttons.dart';
import '../widgets/motion/empty_state.dart';
import '../widgets/motion/press_scale.dart';
import '../widgets/motion/skeleton_gate.dart';
import '../widgets/motion/staggered.dart';
import '../widgets/motion/state_switcher.dart';
import '../widgets/motion/success_feedback.dart';
import '../widgets/skeletons/screen_skeletons.dart';
import 'driving_log_screen.dart';
import 'settings_screen.dart';
import 'transport_map_screen.dart';
import '../widgets/request_entries.dart';

/// 送迎計画画面
class TransportScreen extends StatefulWidget {
  const TransportScreen({super.key, this.scheduledCustomersLoader});

  /// テスト用: 利用予定者の取得処理の差し替え（読込の保留・失敗の再現用）。
  /// 本番では常に null。
  @visibleForTesting
  final Future<List<Customer>> Function(DateTime date)?
      scheduledCustomersLoader;

  /// [date] の送迎の対象の児童（在籍中）。画面から切り出した（テストで直接呼ぶ）。
  ///
  /// 週間利用計画がある週は、その日の有効な予定（キャンセルを除く）だけ。0 件なら 0 人
  /// （全員をキャンセルにした日に、利用曜日から全員を対象にしない）。
  /// 週間利用計画が無い週だけ、利用曜日から。
  static Future<List<Customer>> scheduledCustomersFor(DateTime date) async {
    final allActive = CustomerService.instance.getAllCustomers();
    final dateLabel =
        '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

    // ── 優先度 1: 週間利用計画 ──────────────────────────────
    try {
      // 選んだ日の週を読み込んでから参照する（Firestore。読み込み済みの週だけを持つ）
      await WeeklyScheduleService.instance.ensureRange(date, date);
      final entries = WeeklyScheduleService.instance.getEntriesForDate(date);
      // planned + additional (cancelled 除外済み)

      // 週間利用計画がある週なら、その日の有効な予定だけを対象にする（0 件なら 0 人。
      // 全員をキャンセルにした日に、利用曜日から全員を対象にしないため）
      if (WeeklyScheduleService.instance.hasWeekFor(date)) {
        // ScheduleEntry.customerId → Customer に変換
        final result = <Customer>[];
        final idSet = <String>{};
        for (final entry in entries) {
          if (idSet.contains(entry.customerId)) continue;
          final customer =
              CustomerService.instance.getCustomerById(entry.customerId);
          if (customer != null && customer.isActive) {
            result.add(customer);
            idSet.add(entry.customerId);
          }
        }

        debugPrint('[TransportScreen] [$dateLabel] '
            'source=weekly_schedule, '
            'entries=${entries.length}, '
            'matched=${result.length}, '
            'ids=${result.map((c) => c.id).toList()}');

        return result;
      } else {
        debugPrint('[TransportScreen] [$dateLabel] '
            '週間計画が無い週。フォールバックへ。');
      }
    } catch (e) {
      debugPrint('[TransportScreen] [$dateLabel] '
          '週間計画取得エラー: $e。フォールバックへ。');
    }

    // ── 優先度 2: regularDays（曜日フォールバック）──────────
    final dayOfWeek = date.weekday; // 1=月〜7=日
    if (dayOfWeek >= 1 && dayOfWeek <= 6) {
      final result =
          allActive.where((c) => c.regularDays.contains(dayOfWeek)).toList();

      debugPrint('[TransportScreen] [$dateLabel] '
          'source=regular_days, '
          'weekday=$dayOfWeek, '
          'matched=${result.length}, '
          'ids=${result.map((c) => c.id).toList()}');

      if (result.isNotEmpty) return result;
    }

    // ── 優先度 3: アクティブ顧客全員（最終フォールバック）──
    debugPrint('[TransportScreen] [$dateLabel] '
        'source=all_active_customers (final fallback), '
        'count=${allActive.length}');
    return [];
  }

  @override
  State<TransportScreen> createState() => _TransportScreenState();
}

class _TransportScreenState extends State<TransportScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  DateTime _selectedDate = DateTime.now();
  bool _isLoading = false;
  String? _errorMessage;

  /// 全データ読込（初回・日付変更）中。骨格表示用。
  /// 最適化・削除などの操作中（_isLoading）では立てない（画面を潰さない）
  bool _initialLoading = true;

  /// 全データ読込に失敗した（骨格ではなくエラー＋再試行を出す）
  bool _loadFailed = false;

  // 現在表示中のルート
  List<TransportVehicleRoute> _pickupRoutes = [];
  List<TransportVehicleRoute> _dropoffRoutes = [];

  // 利用予定者（週間計画 or regularDays から取得）
  List<Customer> _scheduledCustomers = [];

  // 設定
  String _facilityAddress = 'ここすたでぃ';
  String? _jsApiKey; // Google Maps API キー（JS Interop経由）

  @override
  void initState() {
    super.initState();
    debugPrint('[TransportScreen] initState start: '
        'initial selected date=$_dateKey');
    _tabController = TabController(length: 2, vsync: this);
    _loadSettings();
    _loadAll();
    TransportPlanService.instance.addListener(_onRoutesChanged);
    // 翌日予約選択・週間利用計画で「お休み」にしたら、停留所の表示を変える（ステップ4）
    WeeklyScheduleService.instance.addListener(_onScheduleChanged);
    // 設定の「帰りのお送りも行う」を変えたら、お送りの表示を出し入れする
    SettingsService.instance.addListener(_onScheduleChanged);
    debugPrint('[TransportScreen] initState end');
  }

  void _onScheduleChanged() {
    if (mounted) setState(() {});
  }

  /// 帰りのお送りも行う事業所か（設定。既定は行わない）。行わないときは、お送りのタブ・人数・
  /// 注意・PDF を出さず、自動グループ分けもお迎えだけ。お送りのルートのデータは消さない
  bool get _dropoff => SettingsService.instance.getSettings().dropoffEnabled;

  /// 表示・印刷・全最適化の対象のルート
  List<TransportVehicleRoute> get _shownRoutes =>
      [..._pickupRoutes, if (_dropoff) ..._dropoffRoutes];

  /// 乗る人数に入れない児童（その日お休みの印が付いた児童）
  Set<String> _absentIds() => {
        for (final e in WeeklyScheduleService.instance
            .getAllEntriesForDate(_selectedDate))
          if (e.status == ScheduleStatus.cancelled) e.customerId
      };

  /// その日の予定がお休み（キャンセル）になっている児童か（表示だけ。ルートからは外さない）
  bool _isAbsent(String customerId) => WeeklyScheduleService.instance
      .getAllEntriesForDate(_selectedDate)
      .any((e) =>
          e.customerId == customerId && e.status == ScheduleStatus.cancelled);

  // ── その日のお迎え先（2026-12-01）─────────────────────────────

  ScheduleEntry? _entryOf(String customerId) {
    for (final e in WeeklyScheduleService.instance
        .getAllEntriesForDate(_selectedDate)) {
      if (e.customerId == customerId) return e;
    }
    return null;
  }

  /// その日のお迎え先（予定で選んだもの、前回、ふだん、候補1 の順）
  PickupChoice _pickupOf(Customer c) => WeeklyScheduleService.instance
      .pickupFor(c, _entryOf(c.id), _selectedDate);

  /// 利用予定の児童のお迎え先（自動グループ分けに渡す）
  Map<String, PickupChoice> _pickupChoices() =>
      {for (final c in _scheduledCustomers) c.id: _pickupOf(c)};

  /// お迎えの対象（利用予定のうち「お迎えなし」を除く）
  List<Customer> get _pickupTargets =>
      [for (final c in _scheduledCustomers) if (!_pickupOf(c).isNone) c];

  /// お迎えのルートにいるが「お迎えなし」になった児童（乗る人数に入れない）
  Set<String> _noPickupIds() {
    final out = <String>{};
    for (final r in _pickupRoutes) {
      for (final s in r.stops) {
        final c = CustomerService.instance.getCustomerById(s.customerId);
        if (c != null && _pickupOf(c).isNone) out.add(s.customerId);
      }
    }
    return out;
  }

  /// お迎え先が変わった・お迎えなしになった停留所（児童 ID → 状態）
  Map<String, PickupStopState> _staleOf(TransportVehicleRoute route) =>
      PickupPlan.staleStops(route,
          customerOf: CustomerService.instance.getCustomerById,
          pickupOf: _pickupOf);

  /// 停留所の行から、その日のお迎え先を選び直す（ルートは自動では組み直さない）
  Future<void> _choosePickup(TransportStop stop) async {
    final c = CustomerService.instance.getCustomerById(stop.customerId);
    if (c == null) return;
    if (_entryOf(c.id) == null) {
      _showSnack('この日の予定が無いため、お迎え先を選べません（週間利用計画で予定を作ってください）',
          isError: true);
      return;
    }
    final current = _pickupOf(c);
    final d = _selectedDate;
    final picked = await showPickupChoiceDialog(context,
        customer: c,
        current: current,
        dateLabel: '${d.month}月${d.day}日');
    if (picked == null || picked == current || !mounted) return;
    try {
      await WeeklyScheduleService.instance.setPickup(d, c.id, picked);
    } on StaffNotSelectedException {
      return; // 担当者の選択を閉じた → 変えない
    }
    if (!mounted) return;
    setState(() {});
    _showSnack('${c.name}さんのお迎え先を「${c.pickupPlaceText(picked)}」にしました。'
        'ルートは自動では組み直しません');
  }

  // ── その日のお迎えの時刻（2026-12-02）─────────────────────────────

  /// その日のお迎えの時刻（予定で入れた値、前の週の同じ曜日、未設定の順）
  PickupTimeInfo _pickupTimeOf(String customerId) => WeeklyScheduleService.instance
      .pickupTimeFor(customerId, _entryOf(customerId), _selectedDate);

  /// 利用予定の児童のお迎えの時刻（自動グループ分けに渡す。未設定は null）
  Map<String, String?> _pickupTimes() =>
      {for (final c in _scheduledCustomers) c.id: _pickupTimeOf(c.id).time};

  /// お迎えの対象のうち、どのお迎えのルートにも入っていない児童（乗れていない児童）。
  /// お迎えのルートが 1 つも無い日は数えない
  List<Customer> _notRiding() {
    if (_pickupRoutes.isEmpty) return const [];
    final inRoute = {for (final r in _pickupRoutes) for (final s in r.stops) s.customerId};
    return [for (final c in _pickupTargets) if (!inRoute.contains(c.id)) c];
  }

  /// お迎えの対象のうち、お迎えの時刻が未設定の児童
  List<Customer> _untimedTargets() =>
      [for (final c in _pickupTargets) if (_pickupTimeOf(c.id).time == null) c];

  /// 自動グループ分けのお迎えのルートを保存する（前のお迎えのルートで、今回に無い便は消す）
  Future<void> _savePickupRoutes(List<TransportVehicleRoute> routes) =>
      TransportPlanService.instance.saveRoutes(routes,
          remove: TransportPlanService.instance.getPickupRoutes(_dateKey));

  /// 停留所の行から、その日のお迎えの時刻を入れる（ルートは自動では組み直さない）
  Future<void> _choosePickupTime(TransportStop stop) async {
    final c = CustomerService.instance.getCustomerById(stop.customerId);
    if (c == null) return;
    final e = _entryOf(c.id);
    if (e == null) {
      _showSnack('この日の予定が無いため、お迎えの時刻を入れられません（週間利用計画で予定を作ってください）',
          isError: true);
      return;
    }
    final d = _selectedDate;
    final w = WeeklyScheduleService.instance;
    final group =
        w.groupTimeTargets(d, c, customerOf: CustomerService.instance.getCustomerById);
    final r = await showPickupTimeDialog(context,
        customer: c,
        dateLabel: '${d.month}月${d.day}日',
        current: _pickupTimeOf(c.id),
        group: group);
    if (r == null || !mounted) return;
    String? msg;
    try {
      msg = await applyPickupTimeResult(
          date: d, customer: c, result: r, group: group);
    } on StaffNotSelectedException {
      return; // 担当者の選択を閉じた → 変えない
    }
    if (!mounted) return;
    setState(() {});
    if (msg != null) _showSnack(msg);
  }

  /// 他の端末（またはこの端末の別の画面）で送迎計画が変わった: 開き直さずに反映する
  void _onRoutesChanged() {
    if (!mounted || _initialLoading) return;
    _loadRoutes();
  }

  @override
  void dispose() {
    TransportPlanService.instance.removeListener(_onRoutesChanged);
    WeeklyScheduleService.instance.removeListener(_onScheduleChanged);
    SettingsService.instance.removeListener(_onScheduleChanged);
    _loadSeq.invalidate();
    _tabController.dispose();
    super.dispose();
  }

  String get _dateKey {
    final d = _selectedDate;
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }

  // ── 設定読み込み ─────────────────────────────────────────────

  Future<void> _loadSettings() async {
    final settings = SettingsService.instance.getSettings();
    final key = await SettingsService.instance.loadJsApiKey();
    if (mounted) {
      setState(() {
        _facilityAddress = settings.facilityAddress.isNotEmpty
            ? settings.facilityAddress
            : 'ここすたでぃ';
        _jsApiKey = key;
      });
    }
  }

  // ── 全データ読み込み ─────────────────────────────────────────

  /// 日付を素早く切り替えたとき、古い日付の読込結果で新しい日付を上書きしない
  final LoadSequencer _loadSeq = LoadSequencer();

  Future<void> _loadAll() async {
    final token = _loadSeq.begin();
    final dateKey = _dateKey;
    setState(() {
      _isLoading = true;
      _initialLoading = true;
      _loadFailed = false;
    });
    try {
      if (VerifyConfig.enabled) {
        await VerifyFaults.apply(VerifyFaults.transport);
      }
      // 利用予定者を取得（3段階フォールバック）
      final loader = widget.scheduledCustomersLoader;
      final customers = loader != null
          ? await loader(_selectedDate)
          : await _fetchScheduledCustomers();

      // 前回の予定で選んだお迎え先を探すため、前の週も読み込む
      await WeeklyScheduleService.instance.ensurePickupHistory(_selectedDate);
      // 選んだ日の送迎計画（Firestore）を読み込んでから参照する
      await TransportPlanService.instance.ensureDate(dateKey);
      if (!mounted || !_loadSeq.isCurrent(token)) return;

      // ルートを取得
      final pickup = TransportPlanService.instance.getPickupRoutes(dateKey);
      final dropoff = TransportPlanService.instance.getDropoffRoutes(dateKey);

      debugPrint('[TransportScreen] _loadAll: customers=${customers.length}, '
          'pickupRoutes=${pickup.length}, dropoffRoutes=${dropoff.length}');
      if (mounted) {
        setState(() {
          _scheduledCustomers = customers;
          _pickupRoutes = pickup;
          _dropoffRoutes = dropoff;
          _isLoading = false;
          _initialLoading = false;
          _errorMessage = null;
        });
      }
    } catch (e) {
      if (mounted && _loadSeq.isCurrent(token)) {
        setState(() {
          _isLoading = false;
          _initialLoading = false;
          _loadFailed = true;
          _errorMessage = '読み込みエラー: $e';
        });
      }
    }
  }

  Future<void> _loadRoutes() async {
    setState(() => _isLoading = true);
    try {
      final pickup = TransportPlanService.instance.getPickupRoutes(_dateKey);
      final dropoff = TransportPlanService.instance.getDropoffRoutes(_dateKey);
      if (mounted) {
        setState(() {
          _pickupRoutes = pickup;
          _dropoffRoutes = dropoff;
          _isLoading = false;
          _errorMessage = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = '読み込みエラー: $e';
        });
      }
    }
  }

  // ────────────────────────────────────────────────────────────
  // 利用予定者取得（3段階フォールバック）
  // ────────────────────────────────────────────────────────────

  /// 指定日の利用予定者を取得する
  ///
  /// 優先度 1: WeeklyScheduleService.getEntriesForDate（週間利用計画）
  /// 優先度 2: AttendanceService のスケジュール（未実装なら省略）
  /// 優先度 3: CustomerService の regularDays
  Future<List<Customer>> _fetchScheduledCustomers() =>
      TransportScreen.scheduledCustomersFor(_selectedDate);

  // ── 自動グループ分け ────────────────────────────────────────

  /// AppBar 用: 簡易グループ分け（APIキーなし）
  Future<void> _runAutoAssignSimple() async {
    await _runAutoAssign(useApi: false);
  }

  /// AppBar 用: AI実道路距離グループ分け
  Future<void> _runAutoAssignDistance() async {
    await _runAutoAssign(useApi: true);
  }

  /// お迎え・お送り両方を同時にグループ分け
  Future<void> _runAutoAssign({required bool useApi}) async {
    // 利用者を再取得（日付変更後に呼ばれる場合があるため）
    final customers = _scheduledCustomers.isNotEmpty
        ? _scheduledCustomers
        : await _fetchScheduledCustomers();

    if (customers.isEmpty) {
      _showSnack('利用予定者がいません', isError: true);
      return;
    }

    if (useApi && (_jsApiKey ?? '').isEmpty) {
      _showSnack('APIキーが設定されていません。設定画面で登録してください。', isError: true);
      return;
    }

    setState(() => _isLoading = true);

    try {
      final apiKey = useApi ? _jsApiKey : null;

      // お迎え・お送り両方生成（お迎えはその日のお迎え先。「お迎えなし」は入れない）
      final pickupRoutes =
          await TransportPlanService.instance.autoGroupCustomers(
        dateKey: _dateKey,
        customers: customers,
        type: TransportType.pickup,
        apiKey: apiKey,
        pickupChoices: _pickupChoices(),
        pickupTimes: _pickupTimes(),
      );
      // お送りは「帰りのお送りも行う」ときだけ（行わないときは作らない・消さない）
      final dropoffRoutes = _dropoff
          ? await TransportPlanService.instance.autoGroupCustomers(
              dateKey: _dateKey,
              customers: customers,
              type: TransportType.dropoff,
              apiKey: apiKey,
            )
          : const <TransportVehicleRoute>[];

      // 保存（お迎えは便の数が変わるので、今回に無い便のルートは消す）
      await _savePickupRoutes(pickupRoutes);
      for (final r in dropoffRoutes) {
        await TransportPlanService.instance.saveRoute(r);
      }

      await _loadRoutes();
      final mode = useApi ? 'AI実道路' : '簡易';
      _showSnack(_dropoff
          ? '[$mode] ${customers.length}名 → '
              'お迎え${pickupRoutes.length}台 / お送り${dropoffRoutes.length}台'
          : '[$mode] お迎え ${_pickupTargets.length}名 → ${_tripSummary(pickupRoutes)}');
    } catch (e) {
      setState(() => _isLoading = false);
      _showSnack('グループ分けエラー: $e', isError: true);
    }
  }

  /// タブ内アクションバー用（旧互換）
  Future<void> _autoGroup(TransportType type) async {
    final customers = _scheduledCustomers.isNotEmpty
        ? _scheduledCustomers
        : await _fetchScheduledCustomers();

    if (customers.isEmpty) {
      _showSnack('利用予定者がいません', isError: true);
      return;
    }

    setState(() => _isLoading = true);

    try {
      final routes = await TransportPlanService.instance.autoGroupCustomers(
        dateKey: _dateKey,
        customers: customers,
        type: type,
        apiKey: _jsApiKey,
        pickupChoices:
            type == TransportType.pickup ? _pickupChoices() : null,
        pickupTimes: type == TransportType.pickup ? _pickupTimes() : null,
      );

      if (type == TransportType.pickup) {
        await _savePickupRoutes(routes);
      } else {
        for (final r in routes) {
          await TransportPlanService.instance.saveRoute(r);
        }
      }

      await _loadRoutes();
      final n = type == TransportType.pickup
          ? _pickupTargets.length
          : customers.length;
      _showSnack(
        '${type == TransportType.pickup ? 'お迎え' : 'お送り'}を自動グループ分けしました'
        '（$n名 → ${type == TransportType.pickup ? _tripSummary(routes) : '${routes.length}台'}）'
        '${type == TransportType.pickup && _notRiding().isNotEmpty ? '。乗れていない児童 ${_notRiding().length}名' : ''}'
        '${type == TransportType.pickup && _longWaits().isNotEmpty ? '。待たせる児童 ${_longWaits().length}名' : ''}',
      );
    } catch (e) {
      setState(() => _isLoading = false);
      _showSnack('グループ分けエラー: $e', isError: true);
    }
  }

  // ── ルート最適化 ────────────────────────────────────────────

  Future<void> _optimizeRoute(TransportVehicleRoute route) async {
    if ((_jsApiKey ?? '').isEmpty) {
      _showSnack('APIキーが設定されていません。設定画面で登録してください。', isError: true);
      return;
    }
    if (route.stops.isEmpty) {
      _showSnack('停留所がありません', isError: true);
      return;
    }

    // 最新の設定を再読込み（facilityLat/Lng の更新を反映）
    final latestSettings = SettingsService.instance.getSettings();
    final facilityLat = latestSettings.facilityLat;
    final facilityLng = latestSettings.facilityLng;
    final facilityAddress = latestSettings.facilityAddress.isNotEmpty
        ? latestSettings.facilityAddress
        : _facilityAddress;

    debugPrint('[TransportScreen] facilityLatLng='
        '${(facilityLat != null && facilityLng != null) ? "${facilityLat.toStringAsFixed(7)},${facilityLng.toStringAsFixed(7)}" : "null"}');

    // facilityLat/Lng 未設定の場合は警告して処理を続行（距離計算スキップ）
    if (facilityLat == null || facilityLng == null) {
      _showSnack(
        '事業所位置が未設定です。設定画面で住所確認後、位置を保存してください。',
        isError: true,
      );
      return;
    }

    setState(() => _isLoading = true);
    try {
      await TransportPlanService.instance.optimizeRoute(
        route,
        facilityAddress,
        // apiKey は内部で SettingsService から取得するため不要
      );
      await _loadRoutes();
      _showSnack('${route.vehicleName} のルートを最適化しました');
    } on DirectionsFallbackException catch (e) {
      // Directions API 失敗 → Haversine フォールバック適用済み
      // アプリは落ちていない。概算値で表示中である旨を通知する。
      await _loadRoutes();
      debugPrint('[TransportScreen] DirectionsFallback: ${e.message}');
      _showSnack(
        '⚠ ${e.message}',
        isError: false, // 警告（エラーではない）
      );
    } catch (e) {
      setState(() => _isLoading = false);
      _showSnack('最適化エラー: $e', isError: true);
    }
  }

  /// AppBar: 全ルート最適化（お迎え・お送り両方）
  Future<void> _optimizeAllRoutesAppBar() async {
    final allRoutes = _shownRoutes;
    await _optimizeAllRoutes(allRoutes);
  }

  // ── Google Maps を開く ──────────────────────────────────────

  Future<void> _openGoogleMaps(TransportVehicleRoute route) async {
    String? url = route.googleMapsUrl;
    if (url == null || url.isEmpty) {
      if (route.stops.isEmpty) {
        _showSnack('停留所がありません', isError: true);
        return;
      }
      url = _buildGoogleMapsUrl(route);
    }
    try {
      final uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      } else {
        _showSnack('Google マップを開けませんでした', isError: true);
      }
    } catch (e) {
      _showSnack('URL エラー: $e', isError: true);
    }
  }

  String _buildGoogleMapsUrl(TransportVehicleRoute route) {
    final addresses = route.stops.map((s) => s.address).toList();
    if (addresses.isEmpty) return '';

    if (route.transportType == TransportType.pickup) {
      final origin = Uri.encodeComponent(addresses.first);
      final dest = Uri.encodeComponent(_facilityAddress);
      final wps = addresses.length > 1
          ? addresses.sublist(1).map(Uri.encodeComponent).join('/')
          : '';
      return 'https://www.google.com/maps/dir/$origin/'
          '${wps.isNotEmpty ? '$wps/' : ''}$dest?travelmode=driving';
    } else {
      final origin = Uri.encodeComponent(_facilityAddress);
      final dest = Uri.encodeComponent(addresses.last);
      final wps = addresses.length > 1
          ? addresses
              .sublist(0, addresses.length - 1)
              .map(Uri.encodeComponent)
              .join('/')
          : '';
      return 'https://www.google.com/maps/dir/$origin/'
          '${wps.isNotEmpty ? '$wps/' : ''}$dest?travelmode=driving';
    }
  }

  // ── PDF 出力 ────────────────────────────────────────────────

  Future<void> _printPdf() async {
    final all = [
      for (final r in TransportPlanService.instance.getRoutesByDate(_dateKey))
        if (_dropoff || r.transportType == TransportType.pickup) r
    ];
    if (all.isEmpty) {
      _showSnack('ルートデータがありません', isError: true);
      return;
    }
    try {
      final stale = <String>{
        for (final r in _pickupRoutes)
          for (final e in _staleOf(r).entries)
            if (e.value == PickupStopState.changed) e.key
      };
      await TransportPdfService.instance.printTransportSheet(_dateKey, all,
          absentIds: _absentIds(),
          noPickupIds: _noPickupIds(),
          pickupChangedIds: stale,
          includeDropoff: _dropoff,
          notRiding: [for (final c in _notRiding()) c.name],
          pickupTimes: {
            for (final r in _pickupRoutes)
              for (final s in r.stops) s.customerId: _stopTimeOf(s)
          });
    } catch (e) {
      _showSnack('PDF エラー: $e', isError: true);
    }
  }

  // ── ルート削除 ──────────────────────────────────────────────

  Future<void> _deleteRoute(TransportVehicleRoute route) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('ルートを削除'),
        content: Text('${route.vehicleName}（${route.typeLabel}'
            '${route.transportType == TransportType.pickup ? '・${route.tripLabel}' : ''}）を削除しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('キャンセル'),
          ),
          AppElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.error),
            child: const Text('削除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      try {
        await TransportPlanService.instance.deleteRoute(
          route.dateKey,
          route.vehicleIndex,
          route.transportType,
          trip: route.trip,
        );
      } on StaffNotSelectedException {
        return; // 担当者の選択を閉じた → 削除しない
      }
      await _loadRoutes();
      _showSnack('${route.vehicleName} を削除しました');
    }
  }

  // ── 停留所並び替え ──────────────────────────────────────────

  Future<void> _reorderStop(
      TransportVehicleRoute route, int oldIndex, int newIndex) async {
    final stops = List<TransportStop>.from(route.stops);
    if (newIndex > oldIndex) newIndex -= 1;
    final item = stops.removeAt(oldIndex);
    stops.insert(newIndex, item);
    for (int i = 0; i < stops.length; i++) {
      stops[i].orderIndex = i;
    }
    route.stops
      ..clear()
      ..addAll(stops);
    try {
      await TransportPlanService.instance.saveRoute(route);
    } on StaffNotSelectedException {
      // 担当者の選択を閉じた → 保存しない（ルートは保存先の内容に戻る）
    }
    await _loadRoutes();
  }

  // ── 便・車の間の移動（2026-12-02）─────────────────────────────

  /// 停留所を別の便・車へ移す（移した先の最後に足す。並びはあとで並べ替える）
  Future<void> _moveStop(TransportVehicleRoute route, int stopIndex) async {
    final stop = route.stops[stopIndex];
    final all = route.transportType == TransportType.pickup
        ? _pickupRoutes
        : _dropoffRoutes;
    final targets = [for (final r in all) if (!identical(r, route)) r];
    if (targets.isEmpty) {
      _showSnack('移せる便・車がありません（「便を足す」で便を足せます）', isError: true);
      return;
    }
    final isPickup = route.transportType == TransportType.pickup;
    final to = await showDialog<TransportVehicleRoute>(
      context: context,
      builder: (ctx) => SimpleDialog(
        key: const Key('transportMoveDialog'),
        title: Text('${stop.customerName}さんを移す先'),
        children: [
          for (final r in targets)
            SimpleDialogOption(
              key: ValueKey('transportMoveTo_${r.trip}_${r.vehicleIndex}'),
              onPressed: () => Navigator.of(ctx).pop(r),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '${isPickup ? '${r.tripLabel}　' : ''}${r.vehicleName}'
                    '（${_loadOf(r).countLabel}'
                    '${isPickup && _routeTimeRange(r) != null ? '・${_routeTimeRange(r)}' : ''}）',
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    if (to == null || !mounted) return;
    try {
      await TransportPlanService.instance.moveStop(route, stopIndex, to);
    } on StaffNotSelectedException {
      return; // 担当者の選択を閉じた → 移さない（保存先の内容に戻る）
    }
    await _loadRoutes();
    _showSnack('${stop.customerName}さんを'
        '${isPickup ? '${to.tripLabel}の' : ''}${to.vehicleName}に移しました');
  }

  /// 時刻と順番の食い違い（お迎えのルートだけ）。道のりの所要時間は地図のキーがある端末だけ使う
  RouteTiming? _timingOf(TransportVehicleRoute r) => PickupPlan.timing(r,
      timeOf: _stopTimeOf,
      maxWaitMinutes: SettingsService.instance.getSettings().maxWaitMinutes,
      useTravel: (_jsApiKey ?? '').isNotEmpty);

  /// 車が出られる時刻と、児童の待ち時間（遅れる車だけ。2026-12-04）
  RouteDeparture? _departureOf(TransportVehicleRoute r) => PickupPlan.departureOf(r,
      timeOf: _stopTimeOf,
      maxWaitMinutes: SettingsService.instance.getSettings().maxWaitMinutes);

  /// 待たせてよい時間を超えて待たせる児童（児童 ID → 待ち時間。お迎えのルート全体）
  Map<String, int> _longWaits() => {
        for (final r in _pickupRoutes) ...?_departureOf(r)?.tooLong,
      };

  /// 「2便・のべ 3台」（1 便だけなら「2台」）
  String _tripSummary(List<TransportVehicleRoute> routes) {
    final used = [for (final r in routes) if (r.stops.isNotEmpty) r];
    final trips = {for (final r in used) r.trip};
    return trips.length <= 1 ? '${used.length}台' : '${trips.length}便・のべ ${used.length}台';
  }

  /// 便を足す（車ごとに空のルートを作る）
  Future<void> _addTrip(TransportType type) async {
    int next;
    try {
      next = await TransportPlanService.instance.addTrip(_dateKey, type);
    } on StaffNotSelectedException {
      return;
    }
    await _loadRoutes();
    _showSnack('$next便を足しました。児童は停留所の「移す」で入れられます');
  }

  /// その車のお迎えの時刻の範囲（「14:40〜15:00」。時刻の無い児童だけなら null）
  String? _routeTimeRange(TransportVehicleRoute r) => ClockTime.range([
        for (final s in r.stops)
          if (ClockTime.toMinutes(_stopTimeOf(s)) case final m?) m
      ]);

  /// 停留所のお迎えの時刻（その日の予定の時刻。無ければルートを作ったときの写し）
  String? _stopTimeOf(TransportStop s) =>
      _pickupTimeOf(s.customerId).time ?? s.pickupTime;

  // ── 停留所削除 ──────────────────────────────────────────────

  Future<void> _removeStop(TransportVehicleRoute route, int stopIndex) async {
    final stops = List<TransportStop>.from(route.stops)..removeAt(stopIndex);
    for (int i = 0; i < stops.length; i++) {
      stops[i].orderIndex = i;
    }
    route.stops
      ..clear()
      ..addAll(stops);
    try {
      await TransportPlanService.instance.saveRoute(route);
    } on StaffNotSelectedException {
      // 担当者の選択を閉じた → 保存しない（ルートは保存先の内容に戻る）
    }
    await _loadRoutes();
  }

  // ── 地図画面を開く ──────────────────────────────────────────

  void _openMap(TransportVehicleRoute route) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TransportMapScreen(
          route: route,
          facilityAddress: _facilityAddress,
        ),
      ),
    ).then((_) => _loadRoutes());
  }

  void _showSnack(String msg, {bool isError = false}) {
    if (!mounted) return;
    if (!isError) {
      // 成功はチェックマーク付き（文言は呼び出し元のまま）
      showSuccessSnack(context, msg);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: AppColors.error,
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.controlBorderRadius)),
    ));
  }

  // ────────────────────────────────────────────────────────────
  // Build
  // ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // 詰めた表示（PC のブラウザ）でも、この画面のボタンは押せる範囲を 48 以上にする。
    // 見た目の大きさは各ボタンの指定のまま、押せる範囲だけを 48 に広げる。
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        visualDensity: VisualDensity.standard,
        materialTapTargetSize: MaterialTapTargetSize.padded,
      ),
      child: _buildScaffold(),
    );
  }

  Widget _buildScaffold() {
    return Scaffold(
      appBar: _buildAppBar(),
      body: Column(
        children: [
          _buildDateNav(),
          // 段3-C: 当日の確認（今日）の一覧を開く（使う設定のとき。2026-12-11）
          const PickupConfirmBanner(
            keyPrefix: 'transportToday',
            title: '今日の当日の確認',
            margin: EdgeInsets.fromLTRB(8, 4, 8, 4),
          ),
          // 段3-C: 今日、当日の確認で中止になった児童（組み直しは職員が行う。自動では外さない）
          if (!_initialLoading)
            ListenableBuilder(
              listenable: PickupConfirmService.instance,
              builder: (context, _) => _buildDayCancelBanner(),
            ),
          if (!_initialLoading) _buildShortageBanner(),
          if (!_initialLoading) _buildNotRidingBanner(),
          if (!_initialLoading) _buildLongWaitBanner(),
          // 帰りのお送りを行わない事業所: タブを出さず、お迎えだけ
          if (_dropoff) _buildTabBar() else _buildPickupHeader(),
          // 操作中（最適化・グループ分け等）の細い進行バー。初回読込は骨格が担当
          if (_isLoading && !_initialLoading)
            RefreshingBar(reduced: AppMotion.reduced(context)),
          if (_errorMessage != null && !_loadFailed) _buildErrorBanner(),
          _buildFacilityNotSetBanner(),
          Expanded(
            child: SkeletonGate(
              loading: _initialLoading,
              contentKey: _dateKey,
              errorMessage: _loadFailed ? _errorMessage : null,
              onRetry: _loadAll,
              skeleton: const TransportSkeleton(),
              builder: (context) => _dropoff
                  ? _buildTabView()
                  : _buildRouteTab(TransportType.pickup, _pickupRoutes),
            ),
          ),
        ],
      ),
    );
  }

  // ── AppBar ───────────────────────────────────────────────────

  AppBar _buildAppBar() {
    return AppBar(
      title: const Text('送迎計画'),
      actions: [
        // 時間割の入力（段2。学校と学年ごとに下校の型を選んで、お迎えの時刻を入れる）
        IconButton(
          key: const Key('transportTimetable'),
          visualDensity: VisualDensity.standard, // 押せる範囲 48（パソコンのブラウザでも）
          icon: const Icon(Icons.school_outlined),
          tooltip: '時間割の入力',
          onPressed: () async {
            await Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => TimetableInputScreen(initialDate: _selectedDate)));
            if (mounted) _loadAll();
          },
        ),
        // 自動グループ分けポップアップ
        PopupMenuButton<String>(
          icon: const Icon(Icons.auto_awesome),
          tooltip: '自動グループ分け',
          onSelected: (mode) {
            if (mode == 'simple') {
              _runAutoAssignSimple();
            } else {
              _runAutoAssignDistance();
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(
              value: 'simple',
              child: Row(children: [
                Icon(Icons.shuffle, size: 18),
                SizedBox(width: 8),
                Text('簡易（定員均等）'),
              ]),
            ),
            const PopupMenuItem(
              value: 'distance',
              child: Row(children: [
                Icon(Icons.route, size: 18),
                SizedBox(width: 8),
                Text('AI実道路距離'),
              ]),
            ),
          ],
        ),
        // ルート最適化（全件）
        IconButton(
          icon: const Icon(Icons.alt_route),
          tooltip: 'ルート最適化（全件）',
          onPressed: _isLoading ? null : _optimizeAllRoutesAppBar,
        ),
        // PDF出力
        IconButton(
          icon: const Icon(Icons.picture_as_pdf),
          tooltip: 'PDF出力',
          onPressed: _printPdf,
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  // ── 日付ナビゲーション ───────────────────────────────────────

  Widget _buildDateNav() {
    final weekdays = ['月', '火', '水', '木', '金', '土', '日'];
    final wd = weekdays[_selectedDate.weekday - 1];
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(
            icon: const Icon(Icons.chevron_left),
            onPressed: () {
              setState(() {
                _selectedDate = _selectedDate.subtract(const Duration(days: 1));
              });
              _loadAll();
            },
          ),
          // 狭い幅では日付の枠を少し小さくして、横にはみ出さない
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: PressableScale(
            child: GestureDetector(
              key: const Key('transportPickDate'),
              onTap: _pickDate,
              behavior: HitTestBehavior.opaque,
              // 押せる範囲は高さ 48（見た目の丸い枠は変えない）
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                alignment: Alignment.center,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  decoration: BoxDecoration(
                    color: AppColors.primary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                        color: AppColors.primary.withValues(alpha: 0.3)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.calendar_today,
                          size: 16, color: AppColors.primary),
                      const SizedBox(width: 8),
                      // 日付の切替は StateSwitcher（0.7→1.0 / 250ms、消えない）
                      StateSwitcher(
                        stateKey: _dateKey,
                        child: Text(
                          '${_selectedDate.year}年${_selectedDate.month}月'
                          '${_selectedDate.day}日（$wd）',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: AppColors.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.chevron_right),
            onPressed: () {
              setState(() {
                _selectedDate = _selectedDate.add(const Duration(days: 1));
              });
              _loadAll();
            },
          ),
          TextButton(
            key: const Key('transportToday'),
            style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () {
              setState(() => _selectedDate = DateTime.now());
              _loadAll();
            },
            child: const Text('今日', style: TextStyle(color: AppColors.primary)),
          ),
        ],
      ),
    );
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime.now().subtract(const Duration(days: 365)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      locale: const Locale('ja'),
    );
    if (picked != null && mounted) {
      setState(() => _selectedDate = picked);
      _loadAll();
    }
  }

  // ── タブ ─────────────────────────────────────────────────────

  Widget _buildTabBar() {
    return Container(
      color: Colors.white,
      child: TabBar(
        controller: _tabController,
        labelColor: AppColors.primary,
        unselectedLabelColor: AppColors.onSurfaceVariant,
        indicatorColor: AppColors.primary,
        tabs: [
          Tab(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.arrow_downward, size: 18),
                const SizedBox(width: 6),
                Text(
                  'お迎え${_tabCount(_pickupRoutes)}',
                  key: const Key('transportTabPickup'),
                ),
              ],
            ),
          ),
          Tab(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.arrow_upward, size: 18),
                const SizedBox(width: 6),
                Text(
                  'お送り${_tabCount(_dropoffRoutes)}',
                  key: const Key('transportTabDropoff'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// お送りを行わないときの見出し（タブの代わり。お迎えの人数）
  Widget _buildPickupHeader() {
    return Container(
      width: double.infinity,
      color: Colors.white,
      constraints: const BoxConstraints(minHeight: 48),
      alignment: Alignment.center,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.arrow_downward, size: 18, color: AppColors.primary),
          const SizedBox(width: 6),
          Text(
            'お迎え${_tabCount(_pickupRoutes)}',
            key: const Key('transportTabPickup'),
            style: const TextStyle(
                color: AppColors.primary, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  Widget _buildTabView() {
    return TabBarView(
      controller: _tabController,
      children: [
        _buildRouteTab(TransportType.pickup, _pickupRoutes),
        _buildRouteTab(TransportType.dropoff, _dropoffRoutes),
      ],
    );
  }

  Widget _buildErrorBanner() {
    return Container(
      color: AppColors.error.withValues(alpha: 0.1),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: AppColors.error, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _errorMessage ?? '',
              style: const TextStyle(color: AppColors.error, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  /// 事業所位置未設定バナー
  Widget _buildFacilityNotSetBanner() {
    final settings = SettingsService.instance.getSettings();
    if (settings.hasGeocode) return const SizedBox.shrink();

    return Container(
      color: AppColors.warning.withValues(alpha: 0.12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.location_off, color: AppColors.warning, size: 18),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              '事業所の位置が未設定です。設定画面で住所を確認し、座標を取得・保存してください。',
              style: TextStyle(color: AppColors.warning, fontSize: 12),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsScreen()),
            ),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.warning,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 36),
            ),
            child: const Text('設定へ', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  // ── ルートタブ本体 ───────────────────────────────────────────

  Widget _buildRouteTab(
      TransportType type, List<TransportVehicleRoute> routes) {
    final label = type == TransportType.pickup ? 'お迎え' : 'お送り';
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: _buildActionBar(type, routes)),
        // お迎えなしの児童の人数（人数のバッジとは別の行。狭い幅でボタンの文字を折らない）
        if (type == TransportType.pickup &&
            _scheduledCustomers.length > _pickupTargets.length)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                'お迎えなし ${_scheduledCustomers.length - _pickupTargets.length} 名'
                '（利用はするが、送迎の車には乗せない）',
                key: const Key('transportNoPickupCount_pickup'),
                style: const TextStyle(
                    fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
            ),
          ),
        // お迎えの時刻が未設定の児童の人数（便の候補に入れず、空きのある車に入れる）
        if (type == TransportType.pickup && _untimedTargets().isNotEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                '時刻未設定 ${_untimedTargets().length} 名'
                '（便の候補に入れず、空きのある便の車に入れます）',
                key: const Key('transportUntimedCount'),
                style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.error),
              ),
            ),
          ),
        if (routes.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: _buildEmptyState(label),
          )
        else
          SliverToBoxAdapter(
            child: StaggerScope(
              child: Column(
                children: [
                  for (var i = 0; i < routes.length; i++) ...[
                    // お迎えは便ごとに車を並べる（便の見出し: 時刻の範囲と人数）
                    if (type == TransportType.pickup &&
                        (i == 0 || routes[i - 1].trip != routes[i].trip))
                      _buildTripHeader(routes, routes[i].trip),
                    StaggeredItem(
                      index: i,
                      total: routes.length,
                      child: _buildRouteCard(routes[i]),
                    ),
                  ],
                  if (type == TransportType.pickup)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: AppOutlinedButton.icon(
                          key: const Key('transportAddTrip'),
                          onPressed: _isLoading ? null : () => _addTrip(type),
                          icon: const Icon(Icons.add, size: 16),
                          label: Text('${routes.last.trip + 1}便を足す'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 4),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 80)),
      ],
    );
  }

  /// 便の見出し（「1便　14:40〜15:00　6名」）
  Widget _buildTripHeader(List<TransportVehicleRoute> routes, int trip) {
    final inTrip = [for (final r in routes) if (r.trip == trip) r];
    final range = ClockTime.range([
      for (final r in inTrip)
        for (final s in r.stops)
          if (ClockTime.toMinutes(_stopTimeOf(s)) case final m?) m
    ]);
    final absent = _absentIds();
    final noPickup = _noPickupIds();
    final riding = inTrip.fold(
        0,
        (n, r) =>
            n + RouteLoad.of(r, absentIds: absent, noPickupIds: noPickup).riding);
    // 戻ってから出るので、児童の時刻より遅れる車（「出られるのは16:50ごろ」）
    final late = <int>{
      for (final r in inTrip)
        if (_departureOf(r) case final d?) d.departure
    }.toList()
      ..sort();
    return Container(
      key: ValueKey('transportTrip_$trip'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 16, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.secondary.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('$trip便',
              style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: AppColors.secondaryDark)),
          Text(range ?? '時刻未設定',
              key: ValueKey('transportTripRange_$trip'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          Text('$riding名',
              key: ValueKey('transportTripCount_$trip'),
              style: const TextStyle(fontSize: 13)),
          if (late.isNotEmpty)
            Text('出られるのは${late.map(ClockTime.format).join('・')}ごろ',
                key: ValueKey('transportTripDeparture_$trip'),
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: AppColors.error)),
        ],
      ),
    );
  }

  // ── アクションバー（タブ内）─────────────────────────────────

  Widget _buildActionBar(
      TransportType type, List<TransportVehicleRoute> routes) {
    final isPickup = type == TransportType.pickup;
    // お迎えは「お迎えなし」を数に入れない
    final count =
        isPickup ? _pickupTargets.length : _scheduledCustomers.length;
    return Container(
      color: AppColors.background,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: Row(
        children: [
          // 利用予定者数バッジ
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: count > 0
                  ? AppColors.primary.withValues(alpha: 0.12)
                  : AppColors.onSurfaceVariant.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.people_outline,
                  size: 14,
                  color: count > 0
                      ? AppColors.primary
                      : AppColors.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Text(
                  isPickup ? 'お迎え $count 名' : '利用予定 $count 名',
                  key: Key('transportCount_${type.name}'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: count > 0
                        ? AppColors.primary
                        : AppColors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // テーマの最小サイズは「横幅いっぱい」（Size.fromHeight）なので、
          // 幅の決まらない並びの中では描けない。最小サイズを 48×48 に指定し、
          // 狭い幅では右寄せのまま次の段へ折り返す
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 4,
              children: [
                // このタブのみ自動グループ分け
                AppOutlinedButton.icon(
                  key: Key('transportAutoGroup_${type.name}'),
                  onPressed: _isLoading ? null : () => _autoGroup(type),
                  icon: const Icon(Icons.auto_awesome, size: 16),
                  label: const Text('自動グループ分け'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.primary,
                    side: const BorderSide(color: AppColors.primary),
                    minimumSize: const Size(48, 48),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    textStyle: const TextStyle(fontSize: 12),
                  ),
                ),
                if (routes.isNotEmpty)
                  AppOutlinedButton.icon(
                    key: Key('transportOptimizeAll_${type.name}'),
                    onPressed:
                        _isLoading ? null : () => _optimizeAllRoutes(routes),
                    icon: const Icon(Icons.route, size: 16),
                    label: const Text('全最適化'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.secondary,
                      side: const BorderSide(color: AppColors.secondary),
                      minimumSize: const Size(48, 48),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      textStyle: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _optimizeAllRoutes(List<TransportVehicleRoute> routes) async {
    if ((_jsApiKey ?? '').isEmpty) {
      _showSnack('APIキーが設定されていません', isError: true);
      return;
    }

    // 最新の設定を再読込み
    final latestSettings = SettingsService.instance.getSettings();
    final facilityLat = latestSettings.facilityLat;
    final facilityLng = latestSettings.facilityLng;
    final facilityAddress = latestSettings.facilityAddress.isNotEmpty
        ? latestSettings.facilityAddress
        : _facilityAddress;

    debugPrint('[TransportScreen] _optimizeAllRoutes facilityLatLng='
        '${(facilityLat != null && facilityLng != null) ? "${facilityLat.toStringAsFixed(7)},${facilityLng.toStringAsFixed(7)}" : "null"}');

    if (facilityLat == null || facilityLng == null) {
      _showSnack(
        '事業所位置が未設定です。設定画面で住所確認後、位置を保存してください。',
        isError: true,
      );
      return;
    }

    setState(() => _isLoading = true);
    bool hasFallback = false;
    try {
      for (final r in routes) {
        if (r.stops.isNotEmpty) {
          try {
            await TransportPlanService.instance
                .optimizeRoute(r, facilityAddress);
          } on DirectionsFallbackException catch (e) {
            // 個別ルートで Directions 失敗 → フォールバック適用
            // 他のルートの処理は続行する
            hasFallback = true;
            debugPrint(
                '[TransportScreen] DirectionsFallback (${r.vehicleName}): ${e.message}');
          }
        }
      }
      await _loadRoutes();
      if (hasFallback) {
        _showSnack(
          '⚠ 一部ルートで経路計算に失敗しました。直線距離で概算表示しています。',
          isError: false,
        );
      } else {
        _showSnack('全ルートを最適化しました');
      }
    } catch (e) {
      setState(() => _isLoading = false);
      _showSnack('最適化エラー: $e', isError: true);
    }
  }

  // ── 空状態UI（利用予定数 + 大ボタン）────────────────────────

  Widget _buildEmptyState(String label) {
    final count = _scheduledCustomers.length;
    final weekdays = ['月', '火', '水', '木', '金', '土', '日'];
    final wd = weekdays[_selectedDate.weekday - 1];
    final dateStr = '${_selectedDate.month}月${_selectedDate.day}日（$wd）';

    return EmptyState(
      icon: Icons.directions_car_outlined,
      title: '$label ルートがありません',
      message: count > 0 ? null : '$dateStrの週間計画にデータがありません\n週間利用計画を先に作成してください',
      actions: [
        if (count > 0) ...[
          // 利用予定数の表示
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: AppColors.primary.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(AppTheme.pillBorderRadius),
              border:
                  Border.all(color: AppColors.primary.withValues(alpha: 0.3)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.people, size: 16, color: AppColors.primary),
                const SizedBox(width: 6),
                Text(
                  '$dateStrの利用予定: $count名',
                  style: const TextStyle(
                    fontSize: 13,
                    color: AppColors.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          // 自動グループ分け 大ボタン
          AppElevatedButton.icon(
            onPressed: _isLoading ? null : _showAutoAssignMenu,
            icon: const Icon(Icons.auto_awesome, size: 20),
            label: const Text(
              '自動グループ分け',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
            ),
          ),
        ],
      ],
    );
  }

  /// 空状態の大ボタンから呼ぶ自動グループ分けメニュー
  void _showAutoAssignMenu() {
    showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ハンドル
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.onSurfaceVariant.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                '自動グループ分けモード',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                _dropoff
                    ? '${_scheduledCustomers.length}名をお迎え・お送り両方に割り当てます'
                    : '${_pickupTargets.length}名をお迎えに割り当てます',
                style: const TextStyle(
                    fontSize: 13, color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              _autoAssignTile(
                icon: Icons.shuffle,
                title: '簡易（定員均等）',
                subtitle: 'APIキー不要。利用者を均等に振り分けます',
                color: AppColors.secondary,
                onTap: () {
                  Navigator.pop(ctx);
                  _runAutoAssignSimple();
                },
              ),
              const SizedBox(height: 8),
              _autoAssignTile(
                icon: Icons.route,
                title: 'AI実道路距離',
                subtitle: 'Google Maps APIを使って地理的に最適化します',
                color: AppColors.primary,
                onTap: () {
                  Navigator.pop(ctx);
                  _runAutoAssignDistance();
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _autoAssignTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required Color color,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withValues(alpha: 0.3)),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: Colors.white, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: color)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      style: const TextStyle(
                          fontSize: 12, color: AppColors.onSurfaceVariant)),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: color),
          ],
        ),
      ),
    );
  }

  // ── 車両カード ───────────────────────────────────────────────

  Widget _buildRouteCard(TransportVehicleRoute route) {
    // だれも乗っていないお迎えの車は、名前と「0名」だけの 1 行に畳む（2026-12-04）。
    // 移す先としては今までどおり選べる（「移す」の一覧はルートから作る）
    if (route.transportType == TransportType.pickup && route.stops.isEmpty) {
      return _buildEmptyRouteRow(route);
    }
    return PressableScale(
      child: _buildRouteCardBody(route),
    );
  }

  /// だれも乗っていない車の 1 行（停留所の枠と最適化などのボタンは出さない）。
  /// 削除だけはメニューから（戻し方の手順で、2 便からのルートを消すため）
  Widget _buildEmptyRouteRow(TransportVehicleRoute route) {
    return Card(
      key: ValueKey('${route.id}_empty'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      elevation: 0,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius),
          side: const BorderSide(color: AppColors.divider)),
      child: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Row(
          children: [
            const Icon(Icons.directions_car_outlined,
                size: 18, color: AppColors.onSurfaceVariant),
            const SizedBox(width: 8),
            // 名前と「0名」で残りの幅を使い、メニューは右端に置く
            Expanded(
              child: Row(children: [
                Flexible(
                  child: Text(
                    route.vehicleName,
                    key: ValueKey('${route.id}_title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.onSurfaceVariant),
                  ),
                ),
                const SizedBox(width: 8),
                Text('0名',
                    key: ValueKey('${route.id}_emptyCount'),
                    style: const TextStyle(
                        fontSize: 13, color: AppColors.onSurfaceVariant)),
              ]),
            ),
            PopupMenuButton<String>(
              key: ValueKey('${route.id}_menu'),
              tooltip: '${route.vehicleName}のメニュー',
              icon: const Icon(Icons.more_vert,
                  color: AppColors.onSurfaceVariant),
              onSelected: (v) => _onCardMenuSelected(v, route),
              itemBuilder: (_) => const [
                PopupMenuItem(
                    value: 'delete',
                    child: Row(children: [
                      Icon(Icons.delete_outline,
                          size: 18, color: AppColors.error),
                      SizedBox(width: 8),
                      Text('削除', style: TextStyle(color: AppColors.error)),
                    ])),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRouteCardBody(TransportVehicleRoute route) {
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius)),
      elevation: 2,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildRouteCardHeader(route),
          // ルートを作ったあとでお迎え先が変わった（狭い幅でも切れないよう、印とは別の行で説明）
          if (_staleOf(route).isNotEmpty)
            Padding(
              key: ValueKey('${route.id}_staleNote'),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: const Text(
                'ルートを作ったあとで、お迎え先が変わった児童がいます。'
                '自動グループ分けか、停留所の除外・並べ替えでルートを直してください'
                '（自動では組み直しません）。',
                style: TextStyle(
                    fontSize: 12,
                    color: AppColors.error,
                    fontWeight: FontWeight.w600),
              ),
            ),
          // 時刻と順番の食い違いの説明（狭い幅でも切れないよう、印とは別の行で）
          if (_timingOf(route) != null)
            Padding(
              key: ValueKey('${route.id}_timingNote'),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                _timingOf(route)!
                    .note(SettingsService.instance.getSettings().maxWaitMinutes),
                style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.error,
                    fontWeight: FontWeight.w600),
              ),
            ),
          if (route.stops.isNotEmpty) _buildStopsList(route),
          _buildRouteCardFooter(route),
        ],
      ),
    );
  }

  Widget _buildRouteCardHeader(TransportVehicleRoute route) {
    final load = _loadOf(route);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: AppColors.primary.withValues(alpha: 0.08),
        borderRadius: const BorderRadius.vertical(
            top: Radius.circular(AppTheme.cardBorderRadius)),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: AppColors.primary,
              borderRadius: BorderRadius.circular(10),
            ),
            child:
                const Icon(Icons.directions_car, color: Colors.white, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 狭い幅でもはみ出さないよう、入りきらない印は次の行へ
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 2),
                      child: Text(
                        route.vehicleName,
                        key: ValueKey('${route.id}_title'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: AppColors.onSurface,
                        ),
                      ),
                    ),
                    if (route.transportType == TransportType.pickup)
                      KeyedSubtree(
                        key: ValueKey('${route.id}_trip'),
                        child: _buildBadge(route.tripLabel, AppColors.secondaryDark),
                      ),
                    _buildCapacityBadge(route, load),
                    // その便の時刻の範囲（例: 14:40〜15:00）
                    if (route.transportType == TransportType.pickup &&
                        _routeTimeRange(route) != null)
                      KeyedSubtree(
                        key: ValueKey('${route.id}_timeRange'),
                        child: _buildBadge(
                            _routeTimeRange(route)!, AppColors.primary),
                      ),
                    // 戻ってから出るので児童の時刻より遅れる（出られる時刻と、待たせすぎの人数）
                    if (_departureOf(route) case final dep?) ...[
                      KeyedSubtree(
                        key: ValueKey('${route.id}_departure'),
                        child: _buildBadge(dep.label, AppColors.error),
                      ),
                      if (dep.badge != null)
                        _buildStrongBadge(dep.badge!,
                            key: ValueKey('${route.id}_longWait')),
                    ],
                    // 定員を超えているときは「満員」ではなく、超えた人数を強い色で出す
                    // お休みの児童がルートに残っていれば、その人数（乗る人数には入れない）
                    if (load.absent > 0)
                      KeyedSubtree(
                        key: ValueKey('${route.id}_absent'),
                        child: _buildBadge(
                            'お休み ${load.absent}名', AppColors.onSurfaceVariant),
                      ),
                    if (load.noPickup > 0)
                      KeyedSubtree(
                        key: ValueKey('${route.id}_noPickup'),
                        child: _buildBadge('お迎えなし ${load.noPickup}名',
                            AppColors.onSurfaceVariant),
                      ),
                    if (load.overLabel != null)
                      _buildStrongBadge(load.overLabel!,
                          key: ValueKey('${route.id}_over'))
                    else if (load.full)
                      _buildBadge('満員', AppColors.error),
                    // 時刻と停留所の順番が食い違う・待ち時間が長い（自動では並べ替えない）
                    if (_timingOf(route) != null)
                      _buildStrongBadge(_timingOf(route)!.badge,
                          key: ValueKey('${route.id}_timing')),
                    // ルートを作ったあとでお迎え先が変わった（自動では組み直さない）
                    if (_staleOf(route).isNotEmpty)
                      _buildStrongBadge('お迎え先が変わりました',
                          key: ValueKey('${route.id}_stale')),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    if (route.totalDistanceLabel != '—') ...[
                      const Icon(Icons.straighten,
                          size: 13, color: AppColors.onSurfaceVariant),
                      const SizedBox(width: 3),
                      Text(route.totalDistanceLabel,
                          style: const TextStyle(
                              fontSize: 12, color: AppColors.onSurfaceVariant)),
                      const SizedBox(width: 10),
                    ],
                    if (route.totalDurationLabel != '—') ...[
                      const Icon(Icons.timer_outlined,
                          size: 13, color: AppColors.onSurfaceVariant),
                      const SizedBox(width: 3),
                      Text(route.totalDurationLabel,
                          style: const TextStyle(
                              fontSize: 12, color: AppColors.onSurfaceVariant)),
                    ],
                    if (route.optimizedAt != null) ...[
                      const SizedBox(width: 8),
                      const Icon(Icons.check_circle,
                          size: 13, color: AppColors.success),
                      const SizedBox(width: 3),
                      const Text('最適化済',
                          style: TextStyle(
                              fontSize: 12, color: AppColors.success)),
                    ],
                  ],
                ),
              ],
            ),
          ),
          PopupMenuButton<String>(
            icon:
                const Icon(Icons.more_vert, color: AppColors.onSurfaceVariant),
            onSelected: (v) => _onCardMenuSelected(v, route),
            itemBuilder: (_) => const [
              PopupMenuItem(
                  value: 'optimize',
                  child: Row(children: [
                    Icon(Icons.route, size: 18),
                    SizedBox(width: 8),
                    Text('ルート最適化'),
                  ])),
              PopupMenuItem(
                  value: 'map',
                  child: Row(children: [
                    Icon(Icons.map, size: 18),
                    SizedBox(width: 8),
                    Text('地図を見る'),
                  ])),
              PopupMenuItem(
                  value: 'gmaps',
                  child: Row(children: [
                    Icon(Icons.open_in_new, size: 18),
                    SizedBox(width: 8),
                    Text('Google マップで開く'),
                  ])),
              PopupMenuDivider(),
              PopupMenuItem(
                  value: 'delete',
                  child: Row(children: [
                    Icon(Icons.delete_outline,
                        size: 18, color: AppColors.error),
                    SizedBox(width: 8),
                    Text('削除', style: TextStyle(color: AppColors.error)),
                  ])),
            ],
          ),
        ],
      ),
    );
  }

  void _onCardMenuSelected(String value, TransportVehicleRoute route) {
    switch (value) {
      case 'optimize':
        _optimizeRoute(route);
      case 'map':
        _openMap(route);
      case 'gmaps':
        _openGoogleMaps(route);
      case 'delete':
        _deleteRoute(route);
    }
  }

  /// 車の乗車状況（表示用）。お休みと「お迎えなし」は乗る人数に入れない
  RouteLoad _loadOf(TransportVehicleRoute route) =>
      RouteLoad.of(route, absentIds: _absentIds(), noPickupIds: _noPickupIds());

  /// タブの人数: お休みを除いた人数と、含まれているお休みの人数
  String _tabCount(List<TransportVehicleRoute> routes) {
    final absent = _absentIds();
    final noPickup = _noPickupIds();
    final loads = [
      for (final r in routes)
        RouteLoad.of(r, absentIds: absent, noPickupIds: noPickup)
    ];
    final riding = loads.fold(0, (s, l) => s + l.riding);
    final off = loads.fold(0, (s, l) => s + l.absent);
    return off > 0 ? '（$riding名・お休み$off）' : '（$riding名）';
  }

  Widget _buildCapacityBadge(TransportVehicleRoute route, RouteLoad load) {
    return KeyedSubtree(
      key: ValueKey('${route.id}_count'),
      child: _buildBadge(
        load.countLabel,
        load.over > 0 || load.full ? AppColors.error : AppColors.secondary,
      ),
    );
  }

  /// 強い色の印（赤地に白の太字）
  Widget _buildStrongBadge(String text, {Key? key}) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.error,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.warning_amber_rounded, size: 13, color: Colors.white),
        const SizedBox(width: 3),
        Text(text,
            style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: Colors.white)),
      ]),
    );
  }

  /// どの便にも乗れていない児童（画面の上。「車が足りません」と同じ扱い）
  /// 当日の中止（段3-C）。今日を開いているときだけ出す
  Widget _buildDayCancelBanner() {
    final svc = PickupConfirmService.instance;
    final d = _selectedDate;
    final t = svc.today;
    if (d.year != t.year || d.month != t.month || d.day != t.day) return const SizedBox.shrink();
    final list = svc.cancelledToday;
    if (list.isEmpty) return const SizedBox.shrink();
    return Material(
      key: const Key('transportDayCancel'),
      color: const Color(0xFFB71C1C),
      child: InkWell(
        onTap: () => Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (_) => const PickupConfirmScreen())),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.event_busy, color: Colors.white, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '当日の中止 ${list.length}名（${list.map((c) => c.customerName).join('、')}）。'
                    'ルートからは自動で外していません。組み直してください',
                    key: const Key('transportDayCancelText'),
                    style: const TextStyle(
                        color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
                const Icon(Icons.chevron_right, color: Colors.white),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNotRidingBanner() {
    final list = _notRiding();
    if (list.isEmpty) return const SizedBox.shrink();
    return Container(
      key: const Key('transportNotRiding'),
      width: double.infinity,
      color: AppColors.error,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.warning_amber_rounded, color: Colors.white, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'お迎え：乗れていない児童 ${list.length}名（${list.map((c) => c.name).join('、')}）。'
              '便を足して移すか、設定の「お迎えの便」を見直してください',
              key: const Key('transportNotRidingText'),
              style: const TextStyle(
                  color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  /// 待たせてよい時間を超えて待たせる児童（画面の上。2026-12-04）
  Widget _buildLongWaitBanner() {
    final waits = _longWaits();
    if (waits.isEmpty) return const SizedBox.shrink();
    final most = waits.values.reduce((a, b) => a > b ? a : b);
    final maxWait = SettingsService.instance.getSettings().maxWaitMinutes;
    return Container(
      key: const Key('transportLongWait'),
      width: double.infinity,
      color: AppColors.error,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.schedule, color: Colors.white, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'お迎え：待たせる児童 ${waits.length}名（最大$most分）。'
              '車が戻ってから出られる時刻が、お迎えの時刻より「待たせてよい時間」（$maxWait分）を超えて遅れます。'
              '便・車を移すか、設定の「お迎えの便」を見直してください',
              key: const Key('transportLongWaitText'),
              style: const TextStyle(
                  color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  /// 車が足りない・定員を超えている車があるときの注意（画面の上）
  Widget _buildShortageBanner() {
    final notes = TransportShortage.notes(_shownRoutes,
        absentIds: _absentIds(),
        noPickupIds: _noPickupIds(),
        types: TransportPdfService.typesFor(_dropoff));
    if (notes.isEmpty) return const SizedBox.shrink();
    return Container(
      key: const Key('transportShortage'),
      width: double.infinity,
      color: AppColors.error,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.warning_amber_rounded,
              color: Colors.white, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              notes.join('\n'),
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBadge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  // ── 停留所リスト ─────────────────────────────────────────────

  Widget _buildStopsList(TransportVehicleRoute route) {
    return Column(
      children: [
        _buildFacilityTile(
          route.transportType == TransportType.pickup ? null : _facilityAddress,
          isStart: true,
          type: route.transportType,
        ),
        ReorderableListView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: route.stops.length,
          onReorder: (oldIndex, newIndex) =>
              _reorderStop(route, oldIndex, newIndex),
          itemBuilder: (ctx, i) {
            final stop = route.stops[i];
            return _buildStopTile(stop, i, route);
          },
        ),
        _buildFacilityTile(
          route.transportType == TransportType.dropoff
              ? null
              : _facilityAddress,
          isStart: false,
          type: route.transportType,
        ),
      ],
    );
  }

  Widget _buildFacilityTile(String? address,
      {required bool isStart, required TransportType type}) {
    final isPickup = type == TransportType.pickup;
    final isFacility = (isPickup && !isStart) || (!isPickup && isStart);
    if (!isFacility) return const SizedBox.shrink();

    return ListTile(
      leading: const SizedBox(
        width: 32,
        height: 32,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: AppColors.primary,
            borderRadius: BorderRadius.all(Radius.circular(8)),
          ),
          child: Icon(Icons.home, color: Colors.white, size: 18),
        ),
      ),
      title: const Text(
        '事業所',
        style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
      ),
      subtitle: Text(
        _facilityAddress,
        style: const TextStyle(fontSize: 11, color: AppColors.onSurfaceVariant),
        overflow: TextOverflow.ellipsis,
      ),
      dense: true,
    );
  }

  /// 並べ替えの一覧（ReorderableListView）が既定のつまみを出す環境か。
  /// Flutter は PC ではつまみ、スマートフォンでは行の長押しで並べ替える。
  static bool _listShowsOwnDragHandle(TargetPlatform p) {
    switch (p) {
      case TargetPlatform.linux:
      case TargetPlatform.windows:
      case TargetPlatform.macOS:
        return true;
      case TargetPlatform.android:
      case TargetPlatform.iOS:
      case TargetPlatform.fuchsia:
        return false;
    }
  }

  /// 停留所の行（2026-12-04 に低くした）。1 段の行に、番号・名前とお迎え先（2 行）・時刻・
  /// 移す・除外を並べる。ボタンの押せる範囲は 48 のまま、行の高さは 48 ほど
  Widget _buildStopTile(
      TransportStop stop, int index, TransportVehicleRoute route) {
    final isPickup = route.transportType == TransportType.pickup;
    final stale = isPickup ? _staleOf(route)[stop.customerId] : null;
    final wait = isPickup ? _departureOf(route)?.tooLong[stop.customerId] : null;
    // 名前の右の印（入りきらなければ少し小さくする。折り返さない）
    Widget mark(String key, String text) => Flexible(
          child: Padding(
            padding: const EdgeInsets.only(left: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Container(
                key: ValueKey('${route.id}_stop_${index}_$key'),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: AppColors.error.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(text,
                    maxLines: 1,
                    style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.error,
                        fontWeight: FontWeight.w700)),
              ),
            ),
          ),
        );
    final legInfo = [
      if (stop.durationLabel.isNotEmpty) stop.durationLabel,
      if (stop.distanceLabel.isNotEmpty) stop.distanceLabel,
    ].join('・');
    // 1 行目: 名前と印。2 行目: お迎え先（と前の停留所からの道のり）
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Flexible(
            flex: 3,
            child: Text(
              stop.customerName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          // お休みになった児童は分かるようにする（自動では外さない。外すときは「除外」）
          if (_isAbsent(stop.customerId)) mark('absent', 'お休み'),
          // お迎えの時刻が未設定（自動グループ分けでは空きのある車に入れた児童）
          if (isPickup && _stopTimeOf(stop) == null) mark('untimed', '時刻未設定'),
          // 車が出られる時刻まで、待たせてよい時間を超えて待たせる
          if (wait != null) mark('wait', '$wait分待ち'),
          // ルートを作ったあとでお迎え先が変わった・お迎えなしになった
          if (stale != null)
            mark('pickupChanged',
                stale == PickupStopState.noPickup ? PickupChoice.noneLabel : 'お迎え先変更'),
        ]),
        Row(children: [
          if (isPickup) ...[
            const Icon(Icons.edit_location_alt_outlined,
                size: 13, color: AppColors.primary),
            const SizedBox(width: 2),
          ],
          Flexible(flex: 3, child: _stopPlaceText(stop, route, index)),
          if (legInfo.isNotEmpty) ...[
            const SizedBox(width: 6),
            Flexible(
              child: Text(legInfo,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 11, color: AppColors.onSurfaceVariant)),
            ),
          ],
        ]),
      ],
    );
    return Material(
      key: ValueKey('${route.id}_stop_$index'),
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 1, 4, 1),
        child: Row(
          children: [
            Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: AppColors.secondary.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(7),
                border:
                    Border.all(color: AppColors.secondary.withValues(alpha: 0.4)),
              ),
              child: Center(
                child: Text(
                  '${index + 1}',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.secondary,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // お迎えのルートでは、名前とお迎え先を押してお迎え先を選び直す（押せる範囲 48）
            Expanded(
              child: isPickup
                  ? Semantics(
                      container: true,
                      button: true,
                      label: '${stop.customerName}さんのお迎え先を変える。いまは'
                          '${PickupPlan.stopPlaceText(stop)}',
                      excludeSemantics: true,
                      child: InkWell(
                        key: ValueKey('${route.id}_stop_${index}_pickup'),
                        onTap: () => _choosePickup(stop),
                        borderRadius: BorderRadius.circular(6),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Align(alignment: Alignment.centerLeft, child: text),
                        ),
                      ),
                    )
                  : ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Align(alignment: Alignment.centerLeft, child: text),
                    ),
            ),
            if (isPickup) ...[
              const SizedBox(width: 2),
              _stopTimeButton(stop, route, index),
            ],
            // 別の便・車へ移す（押せる範囲 48）
            IconButton(
              key: ValueKey('${route.id}_stop_${index}_move'),
              icon: const Icon(Icons.swap_vert, size: 18, color: AppColors.primary),
              onPressed: () => _moveStop(route, index),
              tooltip: '別の便・車へ移す',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            ),
            // 印の大きさはそのまま、押せる範囲を 48 にする
            IconButton(
              key: ValueKey('${route.id}_stop_${index}_remove'),
              icon: const Icon(Icons.close, size: 18, color: AppColors.error),
              onPressed: () => _removeStop(route, index),
              tooltip: '除外',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            ),
            // 並べ替えのつまみと押し間違えないように間を空ける
            const SizedBox(width: 12),
            // PC（Windows・Mac・Linux）では並べ替えの一覧が右端につまみを自分で
            // 出すので、ここでは同じ幅を空けるだけにする（印が 2 つ重ならない）。
            // スマートフォンは長押しで並べ替えるので、目印としてここに出す。
            if (_listShowsOwnDragHandle(Theme.of(context).platform))
              const SizedBox(width: 24)
            else
              const Icon(Icons.drag_handle,
                  size: 20, color: AppColors.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  /// 停留所のお迎えの時刻（押して直す。押せる範囲 48。未設定は赤で「時刻」）
  Widget _stopTimeButton(
      TransportStop stop, TransportVehicleRoute route, int index) {
    final t = _pickupTimeOf(stop.customerId);
    return Semantics(
      container: true,
      button: true,
      label: '${stop.customerName}さんのお迎えの時刻を変える。いまは${t.label}',
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('${route.id}_stop_${index}_time'),
        onTap: () => _choosePickupTime(stop),
        borderRadius: BorderRadius.circular(6),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48, minWidth: 64),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.alarm,
                size: 16,
                color: t.time == null ? AppColors.error : AppColors.primary),
            const SizedBox(width: 2),
            Text(
              t.time ?? '時刻',
              key: ValueKey('${route.id}_stop_${index}_timeText'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.time == null ? AppColors.error : AppColors.onSurface,
              ),
            ),
          ]),
        ),
      ),
    );
  }

  /// 停留所のお迎え先（呼び名と住所。住所が無ければ赤で「住所未登録」）
  Widget _stopPlaceText(
          TransportStop stop, TransportVehicleRoute route, int index) =>
      Text(
        PickupPlan.stopPlaceText(stop),
        key: ValueKey('${route.id}_stop_${index}_place'),
        style: TextStyle(
          fontSize: 11,
          color: stop.address.isNotEmpty
              ? AppColors.onSurfaceVariant
              : AppColors.error,
        ),
        overflow: TextOverflow.ellipsis,
      );

  // ── カードフッター ───────────────────────────────────────────

  Widget _buildRouteCardFooter(TransportVehicleRoute route) {
    // 運転日誌（2026-12-13）: 使う設定のときだけ「この便の日誌」を出す
    if (!SettingsService.instance.getSettings().drivingLogEnabled) {
      return _buildRouteCardFooterRow(route);
    }
    final id = TransportPlanService.docIdOf(
        route.dateKey, route.vehicleIndex, route.transportType,
        trip: route.trip);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildRouteCardFooterRow(route),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: OutlinedButton.icon(
            key: Key('transportDrivingLog_${route.id}'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => DrivingLogScreen(
                initialDate: DateTime.tryParse(route.dateKey),
                focusId: id,
              ),
            )),
            icon: const Icon(Icons.speed, size: 18),
            label: const Text('この便の日誌（出発・帰社）'),
          ),
        ),
      ],
    );
  }

  Widget _buildRouteCardFooterRow(TransportVehicleRoute route) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Row(
        children: [
          _footerButton(
            icon: Icons.route,
            label: '最適化',
            onTap: () => _optimizeRoute(route),
            color: AppColors.secondary,
          ),
          const SizedBox(width: 8),
          _footerButton(
            icon: Icons.map_outlined,
            label: '地図',
            onTap: () => _openMap(route),
            color: AppColors.success,
          ),
          const SizedBox(width: 8),
          _footerButton(
            icon: Icons.open_in_new,
            label: 'G-Maps',
            onTap: () => _openGoogleMaps(route),
            color: AppColors.info,
          ),
          const Spacer(),
          if (route.optimizedAt != null)
            Text(
              '最適化: ${_formatDateTime(route.optimizedAt!)}',
              style: const TextStyle(
                  fontSize: 10, color: AppColors.onSurfaceVariant),
            ),
        ],
      ),
    );
  }

  Widget _footerButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    required Color color,
  }) {
    return InkWell(
      key: Key('transportFooter_$label'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      // 押せる範囲は高さ 48（見た目の枠は変えない）
      child: Container(
        constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: color.withValues(alpha: 0.3)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
              Text(label,
                  style: TextStyle(
                      fontSize: 12, color: color, fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDateTime(DateTime dt) {
    return '${dt.month}/${dt.day} '
        '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}';
  }
}
