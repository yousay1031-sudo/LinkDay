import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/fs_values.dart';
import '../models/app_settings.dart';
import '../models/shift.dart';
import '../services/app_version.dart';
import 'school_times_screen.dart';
import 'holiday_settings_screen.dart';
import 'line_automation_screen.dart';
import 'pickup_confirm_screen.dart';
import 'weekly_approval_screen.dart';
import 'weekly_submission_screen.dart';
import '../services/line_service.dart';
import '../verify/verify_config.dart';
import '../verify/verify_faults.dart';
import '../data/staff_session.dart';
import '../services/settings_service.dart';
import '../theme/app_theme.dart';
import '../services/school_service.dart';
import '../widgets/fold_section.dart';
import '../widgets/journal_activity_options_section.dart';
import '../widgets/unfocus_offscreen_text_field.dart';
import '../widgets/motion/app_buttons.dart';
import '../widgets/motion/skeleton_gate.dart';
import '../widgets/motion/success_feedback.dart';
import '../widgets/skeletons/screen_skeletons.dart';
import '../widgets/draggable_marker_map.dart';
import '../widgets/motion/app_spinner.dart';

/// 設定のアプリ情報に出す Flutter の版。
/// flutter build / run / test がビルド時に自動で埋める FlutterVersion を使う
/// （以前は手で書いた「Flutter 3.35.4」のままで、実際の版とずれていた）。
/// 埋まっていないビルド（独自の組み込み等）では「不明」。
const String frameworkVersionLabel =
    'Flutter ${FlutterVersion.version ?? '（不明）'}';

// ════════════════════════════════════════════════════════════════
// SettingsScreen
// ════════════════════════════════════════════════════════════════
class SettingsScreen extends StatefulWidget {
  /// テスト用: APIキーの読込処理を差し替える（読込失敗の再現用）。
  /// 本番では常に null（SettingsService.loadJsApiKey を使う）。
  @visibleForTesting
  final Future<String?> Function()? debugLoadJsApiKey;

  const SettingsScreen({super.key, this.debugLoadJsApiKey});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  // ── コントローラー ────────────────────────────────────────────
  final _facilityNameCtrl = TextEditingController();

  /// Day 15: 管理者 LINE userId の入力欄
  final _adminLineUserIdCtrl = TextEditingController();
  String? _adminLineUserIdError;
  final _facilityAddressCtrl = TextEditingController();
  // 2キー方式
  final _jsApiKeyCtrl = TextEditingController(); // 共通 API キー（1つに統一）
  final _maxStudentsCtrl = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  // ── 状態 ─────────────────────────────────────────────────────
  bool _jsApiKeyVisible = false;
  ApiKeyStatus _jsApiKeyStatus = ApiKeyStatus.notSet;
  bool _testingJsKey = false;
  bool _geocoding = false;
  int _vehicleCount = 2;
  final List<TextEditingController> _vehicleNameCtrls = [];
  final List<TextEditingController> _vehicleCapCtrls = [];
  TimeOfDay _pickupStart = const TimeOfDay(hour: 8, minute: 30);
  TimeOfDay _dropoffEnd = const TimeOfDay(hour: 16, minute: 30);

  /// 欄の開閉（はじめはすべて閉じる。開いた欄はこの端末に覚えておく。2026-12-11）
  final FoldState _fold = FoldState(storageKey: 'ui.settings.openSections');

  /// 欄の見出しと、開閉を覚えるときの名前
  static const _sectionIds = <String, String>{
    '事業所情報': 'facility',
    '車両管理': 'vehicles',
    '運営時間': 'hours',
    '送迎': 'dropoff',
    'お迎えの便': 'trips',
    '運転日誌': 'drivingLog',
    '出勤簿': 'timeClock',
    'シフトと事業所の暦': 'shift',
    '学校の下校時刻': 'schoolTimes',
    '業務日誌の内容の選択肢': 'journal',
    'LINE応募の受付時間': 'slotTtl',
    '管理者のLINE通知': 'adminLine',
    '保護者への LINE の自動送信': 'lineAuto',
    'Google Maps API': 'apiKey',
    'アプリ情報': 'appInfo',
  };

  /// 保存されている API キー（入力欄と違えば「保存していない変更あり」）
  String _savedJsKey = '';

  /// Day 14: 空き枠の応募受付時間（時間）
  int _slotTtlHours = AppSettings.defaultSlotTtlHours;

  // ── 地図プレビュー状態 ─────────────────────────────────────────
  /// geocode 後に表示する事業所座標（マーカー位置・地図中心）
  double? _previewLat;
  double? _previewLng;

  /// 現在のマーカー位置（ドラッグ後に更新）
  LatLng? _markerLatLng;
  bool _savingPosition = false;

  /// API キー（非同期取得）の読込中。ここだけ骨格を出す
  bool _apiKeyLoading = true;
  String? _apiKeyLoadError;

  /// APIキーが「読めている」状態（読込中でも読込失敗でもない）。
  /// false の間は、読めていない値を空値で上書き・削除しないよう
  /// APIキーの保存・テスト・クリアを行わない。他の設定項目には影響しない。
  bool get _apiKeyReady => !_apiKeyLoading && _apiKeyLoadError == null;

  @override
  void initState() {
    super.initState();
    debugPrint('[SettingsScreen] initState start');
    // 初回 build で _vehicleNameCtrls[i] が範囲外にならないよう、
    // 同期で取得できる設定値はここで即時反映する。
    // （従来は postFrameCallback で遅延していたため、初回 build で
    //   車両コントローラが空のまま TextFormField を構築し NullError になっていた）
    final settings = SettingsService.instance.getSettings();
    _applySettingsSync(settings);
    debugPrint('[SettingsScreen] initState end: vehicleCount=$_vehicleCount, '
        'nameCtrls=${_vehicleNameCtrls.length}, capCtrls=${_vehicleCapCtrls.length}');
    // API キーは非同期読み込みのため後続フレームで反映
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadSettings());
    SettingsService.instance.addListener(_onSettingsChanged);
  }

  /// 画面に反映した設定（保存していない入力があるかの判定に使う）
  AppSettings? _applied;

  /// 入力欄の内容が [s] と同じか（保存していない入力が無いか）
  bool _formMatches(AppSettings s) {
    final names = _vehicleNameCtrls.map((c) => c.text.trim()).toList();
    final caps =
        _vehicleCapCtrls.map((c) => int.tryParse(c.text) ?? 5).toList();
    return _facilityNameCtrl.text.trim() == s.facilityName &&
        _facilityAddressCtrl.text.trim() == s.facilityAddress &&
        (int.tryParse(_maxStudentsCtrl.text) ?? -1) == s.maxStudentsPerDay &&
        _vehicleCount == s.vehicleCount.clamp(1, 5) &&
        listEquals(names, s.vehicleNames.take(_vehicleCount).toList()) &&
        listEquals(caps, s.vehicleCapacities.take(_vehicleCount).toList()) &&
        _formatTime(_pickupStart) == s.defaultPickupStart &&
        _formatTime(_dropoffEnd) == s.defaultDropoffEnd &&
        _adminLineUserIdCtrl.text.trim() == (s.adminLineUserId ?? '');
  }

  /// 他の端末（またはこの画面の保存）で設定が変わった
  void _onSettingsChanged() {
    if (!mounted) return;
    final latest = SettingsService.instance.getSettings();
    if (_formMatches(latest)) {
      // この画面で保存した内容の反映など: 入力欄はそのまま
      _applied = latest;
      setState(() =>
          _slotTtlHours = AppSettings.clampSlotTtlHours(latest.slotTtlHours));
      return;
    }
    final prev = _applied;
    // 業務日誌の選択肢だけが変わった（この画面の入力欄とは関係ない。その欄は
    // 自分で保存と表示をする）: 入力中の内容を残したまま、知らせも出さない
    if (prev != null && _onlyJournalOptionsChanged(prev, latest)) {
      _applied = latest;
      return;
    }
    if (prev == null || _formMatches(prev)) {
      // 保存していない入力は無い → 開き直さずに最新の内容を表示する
      setState(() => _applySettingsSync(latest));
      return;
    }
    // 入力中の内容は消さない（保存すると、その項目は入力した内容になる）
    _showSnack(
        '他の端末で設定が変更されました。保存していない入力があるため、画面には反映していません。', AppColors.warning);
  }

  static bool _onlyJournalOptionsChanged(AppSettings a, AppSettings b) {
    final x = a.toFirestoreData()..remove('journalActivityOptions');
    final y = b.toFirestoreData()..remove('journalActivityOptions');
    return fsChangedFields(x, y).isEmpty && fsChangedFields(y, x).isEmpty;
  }

  /// 担当者の選択を閉じたら保存しない（true = 保存した）
  Future<bool> _saveWithStaff(Future<void> Function() save) async {
    try {
      await save();
      return true;
    } on StaffNotSelectedException {
      return false;
    }
  }

  /// 同期取得できる設定値をコントローラ・状態に反映する（setState なし）
  void _applySettingsSync(AppSettings settings) {
    _applied = settings;
    _facilityNameCtrl.text = settings.facilityName;
    _facilityAddressCtrl.text = settings.facilityAddress;
    _maxStudentsCtrl.text = settings.maxStudentsPerDay.toString();
    _vehicleCount = settings.vehicleCount.clamp(1, 5);
    _pickupStart = _parseTime(settings.defaultPickupStart);
    _dropoffEnd = _parseTime(settings.defaultDropoffEnd);
    _slotTtlHours = AppSettings.clampSlotTtlHours(settings.slotTtlHours);
    _adminLineUserIdCtrl.text = settings.adminLineUserId ?? '';
    _rebuildVehicleControllers(
        settings.vehicleNames, settings.vehicleCapacities);

    // 既存の geocode 済み座標があれば地図プレビューを初期表示
    final lat = settings.facilityLat;
    final lng = settings.facilityLng;
    if (lat != null && lng != null) {
      _previewLat = lat;
      _previewLng = lng;
      _markerLatLng = LatLng(lat, lng);
    }
  }

  @override
  void dispose() {
    SettingsService.instance.removeListener(_onSettingsChanged);
    _fold.dispose();
    _facilityNameCtrl.dispose();
    _adminLineUserIdCtrl.dispose();
    _facilityAddressCtrl.dispose();
    _jsApiKeyCtrl.dispose();
    _maxStudentsCtrl.dispose();
    for (final c in _vehicleNameCtrls) {
      c.dispose();
    }
    for (final c in _vehicleCapCtrls) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadSettings({bool reapplySettings = true}) async {
    final settings = SettingsService.instance.getSettings();
    String? jsKey;
    try {
      if (VerifyConfig.enabled) {
        await VerifyFaults.apply(VerifyFaults.settings);
      }
      jsKey = await (widget.debugLoadJsApiKey ??
          SettingsService.instance.loadJsApiKey)();
    } catch (e) {
      debugPrint('[SettingsScreen] loadJsApiKey failed: $e');
      if (!mounted) return;
      // 骨格のまま放置しない: 入力欄を出して再読込できるようにする
      setState(() {
        _apiKeyLoading = false;
        _apiKeyLoadError = 'APIキーを読み込めませんでした';
      });
      return;
    }
    if (!mounted) return;

    debugPrint(
        '[SettingsScreen] _loadSettings: apiKey=${jsKey == null || jsKey.isEmpty ? "未設定" : "設定済み"}, '
        'facilityLatLng=${settings.hasGeocode ? "あり" : "未設定"}, '
        'vehicleCount=${settings.vehicleCount}');

    setState(() {
      // 再試行時は、読込失敗中に編集された他の設定項目を上書きしない
      if (reapplySettings) _applySettingsSync(settings);
      _jsApiKeyCtrl.text = jsKey ?? '';
      _savedJsKey = jsKey ?? '';
      _jsApiKeyStatus = (jsKey != null && jsKey.isNotEmpty)
          ? ApiKeyStatus.valid
          : ApiKeyStatus.notSet;
      _apiKeyLoading = false;
      _apiKeyLoadError = null;
    });
  }

  void _retryLoadSettings() {
    setState(() {
      _apiKeyLoading = true;
      _apiKeyLoadError = null;
    });
    _loadSettings(reapplySettings: false);
  }

  void _rebuildVehicleControllers(List<String> names, List<int> caps) {
    for (final c in _vehicleNameCtrls) {
      c.dispose();
    }
    for (final c in _vehicleCapCtrls) {
      c.dispose();
    }
    _vehicleNameCtrls.clear();
    _vehicleCapCtrls.clear();

    for (int i = 0; i < _vehicleCount; i++) {
      _vehicleNameCtrls.add(TextEditingController(
        text: i < names.length ? names[i] : '車両${String.fromCharCode(65 + i)}',
      ));
      _vehicleCapCtrls.add(TextEditingController(
        text: (i < caps.length ? caps[i] : 5).toString(),
      ));
    }
  }

  // ── 保存処理 ─────────────────────────────────────────────────

  Future<void> _saveFacility() async {
    if (!(_formKey.currentState?.validate() ?? false)) {
      // 閉じた欄の入力が正しくないときも、どこが悪いか見えるように開く
      _fold.reveal([
        'facility',
        for (final id in const ['vehicles', 'hours'])
          if (_dirty(id)) id,
      ]);
      return;
    }
    final newAddress = _facilityAddressCtrl.text.trim();
    final prevSettings = SettingsService.instance.getSettings();
    final addressChanged = prevSettings.facilityAddress != newAddress;

    final saved =
        await _saveWithStaff(() => SettingsService.instance.updateFacility(
              _facilityNameCtrl.text.trim(),
              newAddress,
            ));
    if (!saved || !mounted) return;
    _showSnack('事業所情報を保存しました', AppColors.success);

    // 住所が変更された場合は自動でジオコーディングを実行
    if (addressChanged && newAddress.isNotEmpty) {
      final jsKey = _jsApiKeyCtrl.text.trim();
      if (!_apiKeyReady) {
        // APIキーが読めていない間は「未設定」と断定しない
        await Future.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        _showSnack(
          '住所を変更しました。APIキーを読み込めていないため、緯度経度の自動取得は行っていません。',
          AppColors.warning,
        );
      } else if (jsKey.isNotEmpty) {
        // 少し遅延させてスナックバーが表示されてから実行
        await Future.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        await _geocodeFacility();
      } else {
        // API キー未設定の場合はヒントを表示
        await Future.delayed(const Duration(milliseconds: 300));
        if (!mounted) return;
        _showSnack(
          '住所を変更しました。APIキーを設定すると緯度経度を自動取得できます。',
          AppColors.warning,
        );
      }
    }
  }

  Future<void> _saveVehicles() async {
    final names = _vehicleNameCtrls.map((c) => c.text.trim()).toList();
    final caps =
        _vehicleCapCtrls.map((c) => int.tryParse(c.text) ?? 5).toList();
    final saved = await _saveWithStaff(() =>
        SettingsService.instance.updateVehicles(_vehicleCount, names, caps));
    if (!saved || !mounted) return;
    _showSnack('車両設定を保存しました', AppColors.success);
  }

  Future<void> _saveOperatingHours() async {
    final maxStudents = int.tryParse(_maxStudentsCtrl.text) ?? 10;
    final saved = await _saveWithStaff(
        () => SettingsService.instance.updateOperatingHours(
              _formatTime(_pickupStart),
              _formatTime(_dropoffEnd),
              maxStudents,
            ));
    if (!saved || !mounted) return;
    _showSnack('運営時間を保存しました', AppColors.success);
  }

  Future<void> _saveSlotTtl(int hours) async {
    final v = AppSettings.clampSlotTtlHours(hours);
    setState(() => _slotTtlHours = v);
    final saved = await _saveWithStaff(
        () => SettingsService.instance.updateSlotTtlHours(v));
    if (!mounted) return;
    if (!saved) {
      // 担当者の選択を閉じた → 表示を保存先の値に戻す
      setState(() => _slotTtlHours = AppSettings.clampSlotTtlHours(
          SettingsService.instance.getSettings().slotTtlHours));
      return;
    }
    _showSnack('LINE応募の受付時間を$v時間に変更しました（次回の通知から有効）', AppColors.success);
  }

  /// Day 15: 管理者 LINE userId を保存する。
  /// 空欄は「未設定に戻す」、形式不正は保存せずエラー表示。
  Future<void> _saveAdminLineUserId() async {
    final text = _adminLineUserIdCtrl.text.trim();
    if (text.isNotEmpty && !AppSettings.isValidLineUserId(text)) {
      setState(() =>
          _adminLineUserIdError = 'userId の形式が正しくありません（U + 英数字32桁、計33文字）');
      return;
    }
    setState(() => _adminLineUserIdError = null);
    bool? ok;
    final saved = await _saveWithStaff(() async {
      ok = await SettingsService.instance.updateAdminLineUserId(text);
    });
    if (!saved || !mounted) return;
    if (ok != true) {
      _showSnack('管理者 userId を保存できませんでした', AppColors.error);
      return;
    }
    _showSnack(
      text.isEmpty ? '管理者通知を解除しました' : '管理者 userId を保存しました（次回の通知から有効）',
      AppColors.success,
    );
  }

  // ── API キー操作（1キー方式） ─────────────────────────────

  Future<void> _saveJsApiKey() async {
    if (!_apiKeyReady) return; // 読込中・読込失敗中は既存値に触れない
    final key = _jsApiKeyCtrl.text.trim();
    if (key.isEmpty) {
      _showSnack('Google Maps API キーを入力してください', AppColors.error);
      return;
    }
    await SettingsService.instance.saveJsApiKey(key);
    if (!mounted) return;
    setState(() {
      _jsApiKeyStatus = ApiKeyStatus.valid;
      _savedJsKey = key;
    });
    _showSnack('API キーを保存しました', AppColors.success);
  }

  Future<void> _testJsApiKey() async {
    if (!_apiKeyReady) return;
    final key = _jsApiKeyCtrl.text.trim();
    if (key.isEmpty) {
      _showSnack('Google Maps API キーを入力してください', AppColors.error);
      return;
    }
    setState(() => _testingJsKey = true);
    try {
      final status = await SettingsService.instance.testJsApiKey(key);
      if (!mounted) return;
      setState(() => _jsApiKeyStatus = status);
      switch (status) {
        case ApiKeyStatus.valid:
          _showSnack(
              '✅ API キー有効（地図表示・ルート計算・ジオコーディングが動作します）', AppColors.success);
          break;
        case ApiKeyStatus.invalid:
          _showSnack('❌ API キーが無効です。キーの制限設定または権限を確認してください。', AppColors.error);
          break;
        case ApiKeyStatus.notSet:
          _showSnack('⚠️ API キーが未設定です', AppColors.warning);
          break;
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _jsApiKeyStatus = ApiKeyStatus.invalid);
      _showSnack('テスト失敗: $e', AppColors.error);
    } finally {
      if (mounted) setState(() => _testingJsKey = false);
    }
  }

  Future<void> _clearJsApiKey() async {
    if (!_apiKeyReady) return; // 読めていないキーを削除しない
    final confirmed = await _confirmClear('Google Maps API キー');
    if (confirmed != true || !mounted) return;
    await SettingsService.instance.clearJsApiKey();
    if (!mounted) return;
    setState(() {
      _jsApiKeyCtrl.clear();
      _savedJsKey = '';
      _jsApiKeyStatus = ApiKeyStatus.notSet;
    });
    _showSnack('API キーを削除しました', AppColors.warning);
  }

  Future<bool?> _confirmClear(String target) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('APIキーをクリア'),
        content: Text('$target を削除しますか？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('キャンセル'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.error),
            child: const Text('削除'),
          ),
        ],
      ),
    );
  }

  Future<void> _geocodeFacility() async {
    setState(() => _geocoding = true);
    try {
      // 現在の住所欄テキストで geocode（保存前でも最新の入力を使う）
      final address = _facilityAddressCtrl.text.trim();
      final result = await SettingsService.instance.geocodeFacility(
        address: address.isNotEmpty ? address : null,
      );
      if (!mounted) return;

      final latLng = LatLng(result.lat, result.lng);
      setState(() {
        _previewLat = result.lat;
        _previewLng = result.lng;
        _markerLatLng = latLng;
      });

      // カメラ移動は DraggableMarkerMap.didUpdateWidget が initialPosition 変化で行う

      _showSnack(
        '座標取得成功: ${result.lat.toStringAsFixed(7)}, ${result.lng.toStringAsFixed(7)}\n'
        '地図上でマーカーを確認・微調整してください',
        AppColors.success,
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('取得失敗: $e', AppColors.error);
    } finally {
      if (mounted) {
        setState(() => _geocoding = false);
      }
    }
  }

  /// マーカーをドラッグした後に呼ばれる（地図プレビュー内）
  void _onMarkerDragged(LatLng newPosition) {
    setState(() {
      _markerLatLng = newPosition;
      _previewLat = newPosition.latitude;
      _previewLng = newPosition.longitude;
    });
    debugPrint('[SettingsScreen] marker dragged: '
        '${newPosition.latitude.toStringAsFixed(7)}, '
        '${newPosition.longitude.toStringAsFixed(7)}');
  }

  /// 「この位置を事業所に設定」ボタン
  Future<void> _saveMarkerPosition() async {
    final pos = _markerLatLng;
    if (pos == null) return;
    setState(() => _savingPosition = true);
    try {
      await SettingsService.instance.saveFacilityLatLng(
        pos.latitude,
        pos.longitude,
      );
      if (!mounted) return;
      _showSnack(
        '事業所位置を保存しました\n'
        '緯度: ${pos.latitude.toStringAsFixed(7)}\n'
        '経度: ${pos.longitude.toStringAsFixed(7)}',
        AppColors.success,
      );
    } catch (e) {
      if (!mounted) return;
      _showSnack('保存失敗: $e', AppColors.error);
    } finally {
      if (mounted) setState(() => _savingPosition = false);
    }
  }

  /// Google Maps 検索で住所を別タブで確認（修正7）
  Future<void> _openInGoogleMaps() async {
    final address = _facilityAddressCtrl.text.trim();
    if (address.isEmpty) {
      _showSnack('住所を入力してください', AppColors.error);
      return;
    }
    final normalized = SettingsService.normalizeAddressForGeocode(address);
    final encoded = Uri.encodeComponent(normalized);
    final url = 'https://www.google.com/maps/search/?api=1&query=$encoded';
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else {
      if (mounted) _showSnack('Google Maps を開けませんでした', AppColors.error);
    }
  }

  // ── TimePicker ───────────────────────────────────────────────

  Future<void> _pickTime({
    required TimeOfDay initial,
    required void Function(TimeOfDay) onSelected,
    required String helpText,
  }) async {
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
      helpText: helpText,
      builder: (ctx, child) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true),
        child: child ?? const SizedBox.shrink(),
      ),
    );
    if (picked != null && mounted) {
      setState(() => onSelected(picked));
    }
  }

  // ── ユーティリティ ────────────────────────────────────────────

  TimeOfDay _parseTime(String s) {
    final parts = s.split(':');
    return TimeOfDay(
      hour: int.tryParse(parts[0]) ?? 8,
      minute: int.tryParse(parts.length > 1 ? parts[1] : '0') ?? 0,
    );
  }

  String _formatTime(TimeOfDay t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  void _showSnack(String message, Color color) {
    // 成功（緑）はチェックマーク付き。文言は呼び出し元のまま
    if (color == AppColors.success) {
      showSuccessSnack(context, message);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: color,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.controlBorderRadius)),
      ),
    );
  }

  // ── 欄の見出し（閉じているときの今の値・保存していない変更） ──────

  /// 見出しを作り直すきっかけ（入力欄・保存先の設定）
  Listenable _headListenable() => Listenable.merge([
        _facilityNameCtrl,
        _facilityAddressCtrl,
        _maxStudentsCtrl,
        _adminLineUserIdCtrl,
        _jsApiKeyCtrl,
        ..._vehicleNameCtrls,
        ..._vehicleCapCtrls,
        SettingsService.instance,
        LineService.instance,
        SchoolService.instance,
      ]);

  /// 保存ボタンのある欄で、入力が保存されている値と違うか
  bool _dirty(String id) {
    final s = SettingsService.instance.getSettings();
    switch (id) {
      case 'facility':
        return _facilityNameCtrl.text.trim() != s.facilityName ||
            _facilityAddressCtrl.text.trim() != s.facilityAddress;
      case 'vehicles':
        final names = _vehicleNameCtrls.map((c) => c.text.trim()).toList();
        final caps =
            _vehicleCapCtrls.map((c) => int.tryParse(c.text) ?? 5).toList();
        return _vehicleCount != s.vehicleCount.clamp(1, 5) ||
            !listEquals(names, s.vehicleNames.take(_vehicleCount).toList()) ||
            !listEquals(caps, s.vehicleCapacities.take(_vehicleCount).toList());
      case 'hours':
        return _formatTime(_pickupStart) != s.defaultPickupStart ||
            _formatTime(_dropoffEnd) != s.defaultDropoffEnd ||
            (int.tryParse(_maxStudentsCtrl.text) ?? -1) != s.maxStudentsPerDay;
      case 'adminLine':
        return _adminLineUserIdCtrl.text.trim() != (s.adminLineUserId ?? '');
      case 'apiKey':
        return _apiKeyReady && _jsApiKeyCtrl.text.trim() != _savedJsKey.trim();
    }
    return false;
  }

  /// 閉じているときに見出しの下へ出す、今の値（入力中の値を含む）
  String? _summary(String id) {
    final s = SettingsService.instance.getSettings();
    switch (id) {
      case 'facility':
        final name = _facilityNameCtrl.text.trim();
        return '${name.isEmpty ? '事業所名 未入力' : name}'
            '・地図の位置 ${s.hasGeocode ? 'あり' : 'なし'}';
      case 'vehicles':
        return '$_vehicleCount台（'
            '${[
              for (var i = 0; i < _vehicleNameCtrls.length; i++)
                '${_vehicleNameCtrls[i].text.trim()} ${_vehicleCapCtrls[i].text.trim()}人',
            ].join('・')}）';
      case 'hours':
        return 'お迎え開始 ${_formatTime(_pickupStart)}・お送り終了 ${_formatTime(_dropoffEnd)}'
            '・1日の最大利用者数 ${_maxStudentsCtrl.text.trim()}名';
      case 'dropoff':
        return '帰りのお送り：${s.dropoffEnabled ? '行う' : '行わない'}';
      case 'trips':
        return 'まとめる幅 ${s.tripWindowMinutes}分・待たせてよい ${s.maxWaitMinutes}分'
            '・次に出るまで ${s.vehicleTurnaroundMinutes}分・1台 ${s.maxTripsPerVehicle}便まで';
      case 'drivingLog':
        return s.drivingLogEnabled
            ? '運転日誌：使う（確かめる差 ${s.odometerJumpKm}km）'
            : '運転日誌：使わない';
      case 'timeClock':
        return s.timeClockEnabled
            ? '出勤簿：使う（いつもの休憩 ${s.defaultBreakMinutes}分・'
                '${s.pressBreaks ? '休憩は押して記録' : '休憩は退勤のときに分で入れる'}）'
            : '出勤簿：使わない';
      case 'shift':
        final open = [for (final d in s.openWeekdays) weekdayLabels[d - 1]].join('');
        return s.shiftEnabled
            ? 'シフト：使う（開所 ${open.isEmpty ? 'なし' : open}'
                '・祝日は${s.holidayClosed ? '休業' : '曜日のとおり'}）'
            : 'シフト：使わない';
      case 'schoolTimes':
        return '学校 ${SchoolService.instance.allSchoolNames().length}校';
      case 'journal':
        return '選択肢 ${s.journalActivityOptions.length}件';
      case 'slotTtl':
        return '通知から $_slotTtlHours時間で締め切り';
      case 'adminLine':
        // userId そのものは出さない
        return _adminLineUserIdCtrl.text.trim().isEmpty
            ? '通知先：未設定（通知しない）'
            : '通知先：設定済み';
      case 'lineAuto':
        final a = LineService.instance.automation;
        if (!a.enabled) return '自動送信：使わない';
        return '自動送信：使う（週の依頼：${a.weeklyEnabled ? '使う' : '使わない'}'
            '・当日の確認：${a.dayConfirmEnabled ? '使う' : '使わない'}）';
      case 'apiKey':
        if (_apiKeyLoading) return 'キー：読み込み中';
        if (_apiKeyLoadError != null) return 'キー：読み込めていません';
        // キーそのものは出さない
        return _jsApiKeyCtrl.text.trim().isEmpty ? 'キー：未設定' : 'キー：設定済み';
      case 'appInfo':
        return 'データストレージ：インターネット上（事業所で共有）';
    }
    return null;
  }

  FoldHeadInfo _headInfo(String id) => (summary: _summary(id), dirty: _dirty(id));

  // ════════════════════════════════════════════════════════════════
  // BUILD
  // ════════════════════════════════════════════════════════════════

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('設定'),
        actions: const [SizedBox(width: 8)],
      ),
      body: SafeArea(
        child: Form(
          key: _formKey,
          // 入力中の欄が画面の外に出たらフォーカスを外す（ブラウザで読み上げが
          // 有効なとき、戻ってきた入力欄の保存前の入力が消えるのを防ぐ）
          child: UnfocusOffscreenTextField(
            // 一度に全部を作る（ListView は画面外の部品を作り直すため、職員の名前など
            // 部品が自分で持つ入力欄の保存前の入力が、スクロールで消えていた）
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 欄はすべて閉じた状態から。見出しを押すと開く（2026-12-11）
                  FoldAllButtons(
                    fold: _fold,
                    ids: _sectionIds.values.toList(),
                    keyPrefix: 'settings',
                  ),
                  const SizedBox(height: 4),
                  _buildFacilitySection(),
                  const SizedBox(height: 16),
                  _buildVehicleSection(),
                  const SizedBox(height: 16),
                  _buildOperatingHoursSection(),
                  const SizedBox(height: 16),
                  _buildDropoffSection(),
                  const SizedBox(height: 16),
                  _buildPickupTripsSection(),
                  const SizedBox(height: 16),
                  _buildDrivingLogSection(),
                  const SizedBox(height: 16),
                  _buildTimeClockSection(),
                  const SizedBox(height: 16),
                  _buildShiftSection(),
                  const SizedBox(height: 16),
                  _buildSchoolTimesSection(),
                  const SizedBox(height: 16),
                  // ステップ3: 業務日誌「その日の内容」の選択肢（その場で保存する）
                  _SectionCard(
                    fold: _fold,
                    title: '業務日誌の内容の選択肢',
                    icon: Icons.description_outlined,
                    child: const JournalActivityOptionsSection(),
                  ),
                  const SizedBox(height: 16),
                  _buildSlotTtlSection(),
                  const SizedBox(height: 16),
                  _buildAdminLineUserIdSection(),
                  const SizedBox(height: 16),
                  _buildLineAutomationSection(),
                  const SizedBox(height: 16),
                  _buildApiKeySection(),
                  const SizedBox(height: 16),
                  _buildAppInfoSection(),
                  const SizedBox(height: 32),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── セクション: 事業所情報 ────────────────────────────────────

  Widget _buildFacilitySection() {
    return _SectionCard(
      fold: _fold,
      title: '事業所情報',
      icon: Icons.business,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            controller: _facilityNameCtrl,
            decoration: const InputDecoration(
              labelText: '事業所名',
              prefixIcon: Icon(Icons.store),
            ),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? '事業所名は必須です' : null,
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _facilityAddressCtrl,
            maxLines: 2,
            decoration: const InputDecoration(
              labelText: '事業所住所',
              prefixIcon: Icon(Icons.location_on),
              helperText: '「2階」などの階数・「〒」郵便番号は自動除去して座標検索します',
              helperMaxLines: 2,
            ),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? '住所は必須です' : null,
          ),
          const SizedBox(height: 10),
          // 操作ボタン行: 座標取得 / G-Maps確認 / 保存
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              AppOutlinedButton.icon(
                onPressed: _geocoding ? null : _geocodeFacility,
                icon: _geocoding
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: AppSpinner(strokeWidth: 2),
                      )
                    : const Icon(Icons.gps_fixed, size: 16),
                label: Text(_geocoding ? '取得中...' : '座標を取得',
                    style: const TextStyle(fontSize: 13)),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.primary,
                  side: const BorderSide(color: AppColors.primary),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
              ),
              AppOutlinedButton.icon(
                onPressed: _openInGoogleMaps,
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('G-Mapsで確認', style: TextStyle(fontSize: 13)),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.info,
                  side: const BorderSide(color: AppColors.info),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
              ),
              AppElevatedButton.icon(
                onPressed: _saveFacility,
                icon: const Icon(Icons.save, size: 16),
                label: const Text('保存', style: TextStyle(fontSize: 13)),
                style: ElevatedButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
              ),
            ],
          ),
          // 地図プレビュー（geocode 成功後に表示）
          if (_previewLat != null && _previewLng != null) ...[
            const SizedBox(height: 16),
            _buildLocationMapPreview(),
          ],
        ],
      ),
    );
  }

  /// 事業所位置の地図プレビューウィジェット
  Widget _buildLocationMapPreview() {
    final lat = _previewLat;
    final lng = _previewLng;
    if (lat == null || lng == null) return const SizedBox.shrink();
    final center = LatLng(lat, lng);
    final marker = _markerLatLng ?? center;

    // 共通ウィジェット（送迎場所の微調整 UI と共有）
    return DraggableMarkerMap(
      initialPosition: marker,
      markerTitle:
          _facilityNameCtrl.text.isNotEmpty ? _facilityNameCtrl.text : '事業所',
      markerSnippet: _facilityAddressCtrl.text.trim(),
      hue: BitmapDescriptor.hueOrange,
      onPositionChanged: _onMarkerDragged,
      actionLabel: 'この位置を事業所に設定',
      actionIcon: Icons.place,
      actionBusy: _savingPosition,
      onAction: _saveMarkerPosition,
    );
  }

  // ── セクション: 車両管理 ─────────────────────────────────────

  Widget _buildVehicleSection() {
    return _SectionCard(
      fold: _fold,
      title: '車両管理',
      icon: Icons.directions_car,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('車両台数: ', style: TextStyle(fontSize: 14)),
              const SizedBox(width: 8),
              DropdownButton<int>(
                value: _vehicleCount,
                items: List.generate(5, (i) => i + 1)
                    .map((n) => DropdownMenuItem(value: n, child: Text('$n台')))
                    .toList(),
                onChanged: (n) {
                  if (n == null) return;
                  setState(() {
                    _vehicleCount = n;
                    final settings = SettingsService.instance.getSettings();
                    _rebuildVehicleControllers(
                      settings.vehicleNames,
                      settings.vehicleCapacities,
                    );
                  });
                },
              ),
            ],
          ),
          // 運転日誌を使っている間は、車の番号で前回のメーターの数字をつないでいる
          ListenableBuilder(
            listenable: SettingsService.instance,
            builder: (context, _) => SettingsService.instance
                    .getSettings()
                    .drivingLogEnabled
                ? const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      '運転日誌を使っている間は、車の並べ替えや、台数を減らすことはしないでください。'
                      '日誌は「何台目の車か」で前回のメーターの数字をつないでいるため、続きが崩れます。'
                      '名前を直すのはかまいません（直したあとの日誌から新しい名前になります）。',
                      key: Key('settingsVehicleOrderNote'),
                      style: TextStyle(fontSize: 12, color: AppColors.warning),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          const SizedBox(height: 12),
          // ガード: コントローラ数と _vehicleCount が一致しない瞬間があっても
          // 範囲外アクセスしないよう、実在するコントローラ数で生成する
          ...List.generate(
              _vehicleCount < _vehicleNameCtrls.length
                  ? _vehicleCount
                  : (_vehicleNameCtrls.length < _vehicleCapCtrls.length
                      ? _vehicleNameCtrls.length
                      : _vehicleCapCtrls.length), (i) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextFormField(
                      controller: _vehicleNameCtrls[i],
                      decoration: InputDecoration(
                        labelText: '車両${i + 1}の名前',
                        prefixIcon: const Icon(Icons.local_taxi, size: 18),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextFormField(
                      controller: _vehicleCapCtrls[i],
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        labelText: '定員（名）',
                        isDense: true,
                      ),
                      validator: (v) {
                        final n = int.tryParse(v ?? '');
                        if (n == null || n < 1 || n > 20) {
                          return '1〜20';
                        }
                        return null;
                      },
                    ),
                  ),
                ],
              ),
            );
          }),
          Align(
            alignment: Alignment.centerRight,
            child: AppElevatedButton.icon(
              key: const Key('saveVehiclesButton'),
              onPressed: _saveVehicles,
              icon: const Icon(Icons.save, size: 18),
              label: const Text('車両設定を保存'),
            ),
          ),
        ],
      ),
    );
  }

  // ── セクション: 運営時間 ─────────────────────────────────────

  Widget _buildOperatingHoursSection() {
    return _SectionCard(
      fold: _fold,
      title: '運営時間',
      icon: Icons.access_time,
      child: Column(
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.directions_bus, color: AppColors.primary),
            title: const Text('通常お迎え開始時刻'),
            trailing: Text(
              _formatTime(_pickupStart),
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: AppColors.primary,
              ),
            ),
            onTap: () => _pickTime(
              initial: _pickupStart,
              onSelected: (t) => _pickupStart = t,
              helpText: 'お迎え開始時刻',
            ),
          ),
          const Divider(height: 1),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.home, color: AppColors.secondary),
            title: const Text('通常お送り終了時刻'),
            trailing: Text(
              _formatTime(_dropoffEnd),
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: AppColors.secondary,
              ),
            ),
            onTap: () => _pickTime(
              initial: _dropoffEnd,
              onSelected: (t) => _dropoffEnd = t,
              helpText: 'お送り終了時刻',
            ),
          ),
          const Divider(height: 1),
          const SizedBox(height: 8),
          TextFormField(
            controller: _maxStudentsCtrl,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              labelText: '1日の最大利用者数',
              prefixIcon: Icon(Icons.people),
              suffixText: '名',
            ),
            validator: (v) {
              final n = int.tryParse(v ?? '');
              if (n == null || n < 1 || n > 100) return '1〜100名';
              return null;
            },
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: AppElevatedButton.icon(
              onPressed: _saveOperatingHours,
              icon: const Icon(Icons.save, size: 18),
              label: const Text('運営時間を保存'),
            ),
          ),
        ],
      ),
    );
  }

  // ── セクション: 帰りのお送り（2026-12-01）─────────────────────

  /// 「帰りのお送りも行う」。押した時点で保存する（担当者が必要）。
  /// 他の端末の変更も、この欄だけはそのまま表示に反映する（入力欄ではないため）
  Widget _buildDropoffSection() {
    return _SectionCard(
      fold: _fold,
      title: '送迎',
      icon: Icons.directions_car_outlined,
      child: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final on = SettingsService.instance.getSettings().dropoffEnabled;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                key: const Key('settingsDropoffEnabled'),
                contentPadding: EdgeInsets.zero,
                // 押せる範囲は高さ 48 以上
                visualDensity: VisualDensity.standard,
                title: const Text('帰りのお送りも行う'),
                subtitle: Text(on
                    ? '送迎計画・翌日予約選択・送迎ルート表に「お送り」を出します'
                    : '行わない（お迎えだけ。帰りは保護者のお迎え）'),
                value: on,
                onChanged: (v) => _saveDropoff(v),
              ),
              const Text(
                '「行わない」にしても、作ってあるお送りのルートは消しません。'
                '「行う」に戻すと、今までどおり表示されます。',
                style:
                    TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _saveDropoff(bool enabled) async {
    final saved = await _saveWithStaff(
        () => SettingsService.instance.updateDropoffEnabled(enabled));
    if (!saved || !mounted) return; // 担当者の選択を閉じた → 保存しない（表示は保存先のまま）
    _showSnack(enabled ? '帰りのお送りを「行う」にしました' : '帰りのお送りを「行わない」にしました',
        AppColors.success);
  }

  // ── セクション: お迎えの便（2026-12-02）──────────────────────

  /// お迎えの便の数字。押した時点で保存する（担当者が必要）。他の端末の変更も表示に反映する
  Widget _buildPickupTripsSection() {
    return _SectionCard(
      fold: _fold,
      title: 'お迎えの便',
      icon: Icons.departure_board_outlined,
      child: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final s = SettingsService.instance.getSettings();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '自動グループ分けで、お迎えの時刻から便を分けるときに使う数字です。'
                '現場に合わせて調整してください。',
                style:
                    TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              _tripNumberRow(
                id: 'tripWindow',
                title: '同じ便にまとめる時刻の幅',
                help: 'いちばん早い児童の時刻から、この幅に収まる児童を同じ便にまとめます',
                value: s.tripWindowMinutes,
                unit: '分',
                range: AppSettings.tripWindowRange,
                save: (v) => SettingsService.instance
                    .updatePickupTrips(tripWindowMinutes: v),
              ),
              _tripNumberRow(
                id: 'maxWait',
                title: '着いてから待たせてよい時間',
                help: '1 台の最初の児童から最後の児童まで、または児童の時刻から車が出られるまでがこれを超えると、印を出します',
                value: s.maxWaitMinutes,
                unit: '分',
                range: AppSettings.maxWaitRange,
                save: (v) =>
                    SettingsService.instance.updatePickupTrips(maxWaitMinutes: v),
              ),
              _tripNumberRow(
                id: 'turnaround',
                title: '車が戻ってから次に出られるまでの時間',
                help: 'その車が前の便で出た時刻（乗る児童のいちばん早い時刻）からこの時間がたつと、次の便に使えます',
                value: s.vehicleTurnaroundMinutes,
                unit: '分',
                range: AppSettings.turnaroundRange,
                save: (v) => SettingsService.instance
                    .updatePickupTrips(vehicleTurnaroundMinutes: v),
              ),
              _tripNumberRow(
                id: 'maxTrips',
                title: '車 1 台あたりの便の上限',
                help: 'この数を超えて同じ車を出しません。乗りきれない児童は「乗れていない児童」に出ます',
                value: s.maxTripsPerVehicle,
                unit: '便',
                range: AppSettings.maxTripsRange,
                save: (v) => SettingsService.instance
                    .updatePickupTrips(maxTripsPerVehicle: v),
              ),
              // 次の便に回した児童の待ち時間が長すぎるとき（2026-12-04。最初は乗せて印を出す）
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SwitchListTile(
                  key: const Key('settingsTripDropLongWait'),
                  contentPadding: EdgeInsets.zero,
                  value: s.dropLongWaitTrips,
                  title: const Text('待ち時間が長すぎる児童は乗せない',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                  subtitle: const Text(
                    '次の便に回した児童を「待たせてよい時間」を超えて待たせるとき、乗せずに'
                    '「乗れていない児童」に出します（切っているときは乗せて、印を出します）',
                    key: Key('settingsTripHelp_dropLongWait'),
                    style: TextStyle(
                        fontSize: 12, color: AppColors.onSurfaceVariant),
                  ),
                  onChanged: (v) async {
                    final ok = await _saveWithStaff(() => SettingsService.instance
                        .updatePickupTrips(dropLongWaitTrips: v));
                    if (!ok || !mounted) return;
                    _showSnack(
                        v ? '待ち時間が長すぎる児童は乗せないようにしました' : '待ち時間が長くても乗せて、印を出すようにしました',
                        AppColors.success);
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  // ── セクション: 学校の下校時刻（段2。2026-12-05）──────────────

  Widget _buildSchoolTimesSection() {
    return _SectionCard(
      fold: _fold,
      title: '学校の下校時刻',
      icon: Icons.school_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '学校ごとに、下校の型（4時間・5時間・6時間など）と時刻を入れます。'
            '時間割の入力で型を選ぶと、お迎えの時刻（下校時刻 + 迎えに行くまでの分）が入ります。',
            style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('settingsSchoolTimes'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
            icon: const Icon(Icons.schedule),
            label: const Text('学校の下校時刻を開く'),
            onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SchoolTimesScreen())),
          ),
        ],
      ),
    );
  }

  Widget _tripNumberRow({
    required String id,
    required String title,
    required String help,
    required int value,
    required String unit,
    required ({int min, int max, int step}) range,
    required Future<void> Function(int) save,
  }) {
    Future<void> change(int v) async {
      final ok = await _saveWithStaff(() => save(v));
      if (!ok || !mounted) return;
      _showSnack('$title を $v$unit にしました', AppColors.success);
    }

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          Text(help,
              key: Key('settingsTripHelp_$id'),
              style: const TextStyle(
                  fontSize: 12, color: AppColors.onSurfaceVariant)),
          Row(children: [
            IconButton(
              key: Key('settingsTripMinus_$id'),
              icon: const Icon(Icons.remove_circle_outline),
              tooltip: '${range.step}$unit 減らす',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: value - range.step >= range.min
                  ? () => change(value - range.step)
                  : null,
            ),
            Text('$value $unit',
                key: Key('settingsTripValue_$id'),
                style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: AppColors.primary)),
            IconButton(
              key: Key('settingsTripPlus_$id'),
              icon: const Icon(Icons.add_circle_outline),
              tooltip: '${range.step}$unit 増やす',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: value + range.step <= range.max
                  ? () => change(value + range.step)
                  : null,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text('（${range.min}〜${range.max}$unit）',
                  style: const TextStyle(
                      fontSize: 11, color: AppColors.onSurfaceVariant)),
            ),
          ]),
        ],
      ),
    );
  }

  // ── セクション: 運転日誌（2026-12-13）──────────────────────────

  /// 使うか（ホームの入口・送迎計画の「この便の日誌」を出す）と、メーターの差の目安。押した時点で保存する
  Widget _buildDrivingLogSection() {
    return _SectionCard(
      fold: _fold,
      title: '運転日誌',
      icon: Icons.speed,
      child: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final s = SettingsService.instance.getSettings();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                key: const Key('settingsDrivingLogEnabled'),
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                title: const Text('運転日誌を使う'),
                subtitle: Text(s.drivingLogEnabled
                    ? 'ホームと送迎計画のルートに、運転日誌の入口を出します'
                    : '使わない（ホームにも送迎計画にも入口を出しません）'),
                value: s.drivingLogEnabled,
                onChanged: (v) async {
                  final ok = await _saveWithStaff(
                      () => SettingsService.instance.updateDrivingLog(enabled: v));
                  if (!ok || !mounted) return;
                  _showSnack(v ? '運転日誌を「使う」にしました' : '運転日誌を「使わない」にしました',
                      AppColors.success);
                },
              ),
              _tripNumberRow(
                id: 'odometerJump',
                title: '前回からの差がこれを超えたら確かめる',
                help: '帰社のときに入れたメーターの数字が、前回からこれより大きく増えていたら、'
                    '数字を確かめる画面を出します（保存はできます）',
                value: s.odometerJumpKm,
                unit: 'km',
                range: AppSettings.odometerJumpRange,
                save: (v) => SettingsService.instance.updateDrivingLog(odometerJumpKm: v),
              ),
              const SizedBox(height: 8),
              const Text(
                '「使わない」にしても、記録した日誌は消しません。'
                '車は「何台目の車か」で見分けるので、使っている間は車両管理で車の並べ替えをしないでください。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
            ],
          );
        },
      ),
    );
  }

  // ── セクション: 出勤簿（2026-12-14）──────────────────────────

  /// 使うか・休憩の入れ方・いつもの休憩の分・ずれの目安・退勤なしとみなす時間・祝日。押した時点で保存する
  Widget _buildTimeClockSection() {
    return _SectionCard(
      fold: _fold,
      title: '出勤簿',
      icon: Icons.punch_clock_outlined,
      child: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final s = SettingsService.instance.getSettings();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                key: const Key('settingsTimeClockEnabled'),
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                title: const Text('出勤簿を使う'),
                subtitle: Text(s.timeClockEnabled
                    ? 'ホームに「出勤簿」を出します。職員が出勤・退勤を押して記録します'
                    : '使わない（ホームに出勤簿を出しません）'),
                value: s.timeClockEnabled,
                onChanged: (v) async {
                  final ok = await _saveWithStaff(
                      () => SettingsService.instance.updateTimeClock(enabled: v));
                  if (!ok || !mounted) return;
                  _showSnack(v ? '出勤簿を「使う」にしました' : '出勤簿を「使わない」にしました',
                      AppColors.success);
                },
              ),
              const SizedBox(height: 4),
              const Text('休憩の入れ方', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              SegmentedButton<String>(
                key: const Key('settingsBreakMode'),
                segments: const [
                  ButtonSegment(
                      value: AppSettings.breakModeMinutes, label: Text('退勤のときに分で入れる')),
                  ButtonSegment(value: AppSettings.breakModePress, label: Text('押して記録する')),
                ],
                selected: {s.breakInputMode},
                onSelectionChanged: (v) => _saveWithStaff(() =>
                    SettingsService.instance.updateTimeClock(breakInputMode: v.first)),
              ),
              const SizedBox(height: 4),
              Text(
                s.pressBreaks
                    ? '出勤中の画面に「休憩に入る」「休憩から戻る」を出します'
                    : '退勤を押すときに、休憩の分を入れる欄を出します（いつもの分が最初から入っています）',
                style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              _tripNumberRow(
                id: 'defaultBreak',
                title: 'いつもの休憩',
                help: '退勤のときに最初から入っている休憩の分です。違う日だけ直します',
                value: s.defaultBreakMinutes,
                unit: '分',
                range: AppSettings.defaultBreakRange,
                save: (v) => SettingsService.instance.updateTimeClock(defaultBreakMinutes: v),
              ),
              _tripNumberRow(
                id: 'clockSkew',
                title: '時刻のずれの目安',
                help: '押した時刻と、記録が届いた時刻がこれ以上ずれたら、月の出勤簿に印を出します'
                    '（電波が無くてあとで届いた・端末の時計がずれている）',
                value: s.clockSkewMinutes,
                unit: '分',
                range: AppSettings.clockSkewRange,
                save: (v) => SettingsService.instance.updateTimeClock(clockSkewMinutes: v),
              ),
              _tripNumberRow(
                id: 'noOutHours',
                title: '退勤なしとみなす時間',
                help: '出勤からこの時間たっても退勤が押されていなければ「退勤なし」にします',
                value: s.noOutHours,
                unit: '時間',
                range: AppSettings.noOutHoursRange,
                save: (v) => SettingsService.instance.updateTimeClock(noOutHours: v),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const Key('settingsHolidays'),
                  icon: const Icon(Icons.event_busy_outlined),
                  label: Text('祝日（足した ${s.holidaysAdded.length}日・外した ${s.holidaysRemoved.length}日）'),
                  onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const HolidaySettingsScreen())),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '「使わない」にしても、記録した出勤簿は消しません。'
                '残業・休憩の長さ・有休の日数の決まりの判定はしません（記録と集計だけです）。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
            ],
          );
        },
      ),
    );
  }

  // ── セクション: シフトと事業所の暦（2026-12-14 段B0・B1）──────────────

  Widget _buildShiftSection() {
    return _SectionCard(
      fold: _fold,
      title: 'シフトと事業所の暦',
      icon: Icons.calendar_view_month_outlined,
      child: ListenableBuilder(
        listenable: SettingsService.instance,
        builder: (context, _) {
          final s = SettingsService.instance.getSettings();
          final svc = SettingsService.instance;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                key: const Key('settingsShiftEnabled'),
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                title: const Text('シフトを使う'),
                subtitle: Text(s.shiftEnabled
                    ? 'ホームに「シフト」を出します。作る・直すのは管理者、職員は全員分を見られます'
                    : '使わない（ホームにシフトを出しません）'),
                value: s.shiftEnabled,
                onChanged: (v) async {
                  final ok = await _saveWithStaff(() => svc.updateShift(enabled: v));
                  if (!ok || !mounted) return;
                  _showSnack(v ? 'シフトを「使う」にしました' : 'シフトを「使わない」にしました',
                      AppColors.success);
                },
              ),
              const SizedBox(height: 4),
              const Text('ふだんの開所の曜日', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (var d = 1; d <= 7; d++)
                  FilterChip(
                    key: Key('settingsOpenWeekday_$d'),
                    label: Text(weekdayLabels[d - 1]),
                    selected: s.openWeekdays.contains(d),
                    onSelected: (on) => _saveWithStaff(() => svc.updateShift(
                        openWeekdays: on
                            ? [...s.openWeekdays, d]
                            : [for (final x in s.openWeekdays) if (x != d) x])),
                  ),
              ]),
              const SizedBox(height: 4),
              const Text(
                '月の暦はこの曜日から下書きします。日ごとの開所・休業の切り替えと行事は、シフトの表の上の行で直します'
                '（どの曜日でも開所にできます）。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              SwitchListTile(
                key: const Key('settingsHolidayClosed'),
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.standard,
                title: const Text('祝日は休業日にする'),
                subtitle: Text(s.holidayClosed
                    ? '祝日は休業日として下書きします（日ごとに開所にもできます）'
                    : '祝日も曜日のとおりに開所・休業を決めます（祝日は表に「祝」と出します）'),
                value: s.holidayClosed,
                onChanged: (v) => _saveWithStaff(() => svc.updateShift(holidayClosed: v)),
              ),
              const SizedBox(height: 8),
              const Text('マスに入れる種類', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              const Text(
                '開所日のマスに何も入れなければ出勤です。「出勤として数える」種類は、日ごとの出勤の人数に入ります。'
                'キーは、パソコンの表でその種類を選ぶ文字です。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 6),
              for (final k in ShiftKind.builtIns)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(k.label),
                  subtitle: Text('キー ${k.key}・${k.countsAsWork ? '出勤として数える' : '出勤として数えない'}'
                      '（最初からある種類）'),
                ),
              for (final k in s.shiftKinds)
                _ShiftKindRow(
                  key: Key('settingsShiftKind_${k.code}'),
                  kind: k,
                  usedKeys: {
                    for (final x in effectiveShiftKinds(s.shiftKinds))
                      if (x.code != k.code && x.key.isNotEmpty) x.key
                  },
                  onChanged: (n) => _saveWithStaff(() => svc.updateShift(
                      kinds: [for (final x in s.shiftKinds) x.code == n.code ? n : x])),
                  onDelete: () => _saveWithStaff(() => svc.updateShift(
                      kinds: [for (final x in s.shiftKinds) if (x.code != k.code) x])),
                ),
              if (s.shiftKinds.length < AppSettings.maxShiftKinds - ShiftKind.builtIns.length)
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const Key('settingsShiftKindAdd'),
                    icon: const Icon(Icons.add),
                    label: const Text('種類を足す'),
                    onPressed: () => _addShiftKind(s),
                  ),
                ),
              const SizedBox(height: 8),
              const Text(
                '「使わない」にしても、作ったシフトと暦は消しません。今は、暦を使うのはシフトの表だけです'
                '（週間利用計画・翌日予約選択・保護者への週の依頼の動きは変わりません）。',
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _addShiftKind(AppSettings s) async {
    final name = await showDialog<String>(context: context, builder: (_) => const _ShiftKindNameDialog());
    if (name == null || name.isEmpty) return;
    final code = 'c${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
    await _saveWithStaff(() => SettingsService.instance.updateShift(kinds: [
          ...s.shiftKinds,
          ShiftKind(code: code, label: name, key: '', countsAsWork: false),
        ]));
  }

  // ── セクション: LINE応募の受付時間（Day 14）──────────────────

  Widget _buildSlotTtlSection() {
    return _SectionCard(
      fold: _fold,
      title: 'LINE応募の受付時間',
      icon: Icons.timer_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '空き枠のLINE通知を送ってから、何時間で応募を締め切るかを設定します。'
            '変更は次回以降の通知から有効で、送信済みの枠の期限は変わりません。',
            style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              IconButton(
                key: const Key('slotTtlMinus'),
                icon: const Icon(Icons.remove_circle_outline),
                tooltip: '1時間短くする',
                onPressed: _slotTtlHours > AppSettings.minSlotTtlHours
                    ? () => _saveSlotTtl(_slotTtlHours - 1)
                    : null,
              ),
              Text(
                '$_slotTtlHours 時間',
                key: const Key('slotTtlValue'),
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: AppColors.primary,
                ),
              ),
              IconButton(
                key: const Key('slotTtlPlus'),
                icon: const Icon(Icons.add_circle_outline),
                tooltip: '1時間長くする',
                onPressed: _slotTtlHours < AppSettings.maxSlotTtlHours
                    ? () => _saveSlotTtl(_slotTtlHours + 1)
                    : null,
              ),
              const SizedBox(width: 8),
              const Text(
                '（${AppSettings.minSlotTtlHours}〜${AppSettings.maxSlotTtlHours}時間）',
                style:
                    TextStyle(fontSize: 11, color: AppColors.onSurfaceVariant),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ── セクション: 管理者 LINE userId（Day 15）──────────────────

  // ── セクション: 保護者への LINE の自動送信（段3-0）──────────────
  Widget _buildLineAutomationSection() {
    return ListenableBuilder(
      listenable: LineService.instance,
      builder: (context, _) {
        final a = LineService.instance.automation;
        final u = LineService.instance.usage;
        return _SectionCard(
          fold: _fold,
          title: '保護者への LINE の自動送信',
          icon: Icons.schedule_send_outlined,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '週の入力の依頼・当日の確認を送る曜日と時刻、再送、期日、文面、月の通数の上限を決めます。'
                '（今は${a.enabled ? '使う' : '使わない'}設定・当日の確認は'
                '${a.enabled && a.dayConfirmEnabled ? '使う' : '使わない'}。'
                '今月 ${u?.count ?? 0}通 / 上限 ${u?.limit ?? a.monthlyLimit}通）',
                key: const Key('settingsLineAutomationSummary'),
                style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('settingsLineAutomation'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: const Icon(Icons.tune),
                label: const Text('LINE の自動送信を開く'),
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const LineAutomationScreen())),
              ),
              const SizedBox(height: 8),
              const Text(
                'ふだんは、週の提出状況と申請の承認は週間利用計画・ホームから、'
                '当日の確認はホーム・翌日予約選択・送迎計画から開けます。',
                key: Key('settingsEntriesHint'),
                style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('settingsPickupConfirm'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: const Icon(Icons.fact_check_outlined),
                label: const Text('今日の当日の確認の一覧を開く'),
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const PickupConfirmScreen())),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('settingsWeeklySubmissions'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: const Icon(Icons.date_range_outlined),
                label: const Text('週の提出状況を開く'),
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const WeeklySubmissionScreen())),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('settingsWeeklyApproval'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: const Icon(Icons.fact_check_outlined),
                label: const Text('週の申請の承認を開く'),
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const WeeklyApprovalScreen())),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildAdminLineUserIdSection() {
    return _SectionCard(
      fold: _fold,
      title: '管理者のLINE通知',
      icon: Icons.notifications_active_outlined,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '保護者がLINEで空き枠に応募（確定）または取り消したとき、'
            'ここに設定したLINEへ1通だけ通知します。'
            '事業所代表者が自分のLINEで公式アカウントを友だち追加・連携し、'
            'その userId を貼り付けてください。空欄で保存すると通知を止めます。',
            style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('adminLineUserIdField'),
            controller: _adminLineUserIdCtrl,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: '管理者 LINE userId',
              hintText: 'U1234567890abcdef1234567890abcdef',
              prefixIcon: const Icon(Icons.badge_outlined),
              errorText: _adminLineUserIdError,
            ),
            onChanged: (_) {
              if (_adminLineUserIdError != null) {
                setState(() => _adminLineUserIdError = null);
              }
            },
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: AppElevatedButton.icon(
              key: const Key('adminLineUserIdSave'),
              onPressed: _saveAdminLineUserId,
              icon: const Icon(Icons.save),
              label: const Text('管理者 userId を保存'),
            ),
          ),
        ],
      ),
    );
  }

  // ── セクション: Google Maps API（2キー方式）────────────────

  Widget _buildApiKeySection() {
    return _SectionCard(
      fold: _fold,
      title: 'Google Maps API',
      icon: Icons.map,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildApiKeyHelpBanner(),
          const SizedBox(height: 16),
          _buildKeySubHeader(
            icon: Icons.vpn_key,
            color: AppColors.primary,
            title: 'Google Maps API キー',
            subtitle: '地図表示・ジオコーディング・ルート計算すべてに利用 — HTTPリファラー制限 OK',
            status: _jsApiKeyStatus,
            loading: _apiKeyLoading,
            failed: _apiKeyLoadError != null,
          ),
          const SizedBox(height: 8),
          SkeletonGate(
            loading: _apiKeyLoading,
            fillParent: false,
            errorMessage: _apiKeyLoadError,
            onRetry: _retryLoadSettings,
            skeleton: const SettingsSkeleton(),
            builder: (_) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextFormField(
                  controller: _jsApiKeyCtrl,
                  obscureText: !_jsApiKeyVisible,
                  decoration: InputDecoration(
                    labelText: 'API キー (AIza...)',
                    prefixIcon: const Icon(Icons.vpn_key_outlined),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _jsApiKeyVisible
                            ? Icons.visibility_off
                            : Icons.visibility,
                      ),
                      onPressed: () =>
                          setState(() => _jsApiKeyVisible = !_jsApiKeyVisible),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Maps JavaScript API キーを入力してください。\n'
                  '地図表示・住所検索・ルート計算すべてに使用されます。\n'
                  '「HTTPリファラー」制限を付けてください。',
                  style: TextStyle(
                      fontSize: 11,
                      color: AppColors.onSurfaceVariant,
                      height: 1.5),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              AppElevatedButton.icon(
                key: const Key('apiKeySaveButton'),
                onPressed: _apiKeyReady ? _saveJsApiKey : null,
                icon: const Icon(Icons.save, size: 16),
                label: const Text('保存'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                ),
              ),
              AppOutlinedButton.icon(
                key: const Key('apiKeyTestButton'),
                onPressed:
                    (_testingJsKey || !_apiKeyReady) ? null : _testJsApiKey,
                icon: _testingJsKey
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: AppSpinner(strokeWidth: 2),
                      )
                    : const Icon(Icons.network_check, size: 16),
                label: Text(_testingJsKey ? 'テスト中...' : 'テスト'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.primary,
                  side: const BorderSide(color: AppColors.primary),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                ),
              ),
              TextButton.icon(
                key: const Key('apiKeyClearButton'),
                onPressed: _apiKeyReady ? _clearJsApiKey : null,
                // 無効時は赤のままにせず、ボタン既定の無効色に任せる
                icon: Icon(Icons.delete_outline,
                    size: 16, color: _apiKeyReady ? AppColors.error : null),
                label: Text('クリア',
                    style: _apiKeyReady
                        ? const TextStyle(color: AppColors.error)
                        : null),
                style: TextButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 8),
          const Text(
            'Google Cloud Console で有効にする API:\n'
            '• Maps JavaScript API\n'
            '• Geocoding API\n'
            '• Directions API',
            style: TextStyle(
              fontSize: 11,
              color: AppColors.onSurfaceVariant,
              height: 1.7,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildApiKeyHelpBanner() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.info.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.info.withValues(alpha: 0.3)),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.help_outline, size: 18, color: AppColors.info),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'JavaScript API 経由に統一しました。\n'
              'JSキー（1つ）で地図表示・住所検索・ルート計算すべてが動作します。\n'
              'CORSエラーなし、キーがURLに露出しない安全な構成です。',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.info,
                height: 1.55,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// キーのサブヘッダー（アイコン・タイトル・状態バッジ）
  Widget _buildKeySubHeader({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required ApiKeyStatus status,
    bool loading = false,
    bool failed = false,
  }) {
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 18, color: color),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 11,
                  color: AppColors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        _ApiKeyStatusBadge(status: status, loading: loading, failed: failed),
      ],
    );
  }

  // ── セクション: アプリ情報 ────────────────────────────────────

  Widget _buildAppInfoSection() {
    return _SectionCard(
      fold: _fold,
      title: 'アプリ情報',
      icon: Icons.info_outline,
      child: const Column(
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.tag, size: 20),
            title: Text('バージョン'),
            // pubspec.yaml の version（ビルド時に作られる version.json から読む。手で書かない）
            trailing: _AppVersionText(),
          ),
          Divider(height: 1),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.storage, size: 20),
            title: Text('データストレージ'),
            // 業務データは Firestore（事業所で共有。ステップ1で移行）
            trailing: Text('インターネット上（事業所で共有）',
                style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
          Divider(height: 1),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.code, size: 20),
            title: Text('フレームワーク'),
            // ビルドに使った Flutter の版（flutter build / run が自動で埋める。手で書かない）
            trailing: Text(frameworkVersionLabel,
                style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════
// _SectionCard
// ════════════════════════════════════════════════════════════════
class _SectionCard extends StatelessWidget {
  final FoldState fold;
  final String title;
  final IconData icon;
  final Widget child;

  const _SectionCard({
    required this.fold,
    required this.title,
    required this.icon,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final id = _SettingsScreenState._sectionIds[title] ?? title;
    final state = context.findAncestorStateOfType<_SettingsScreenState>();
    return FoldSection(
      fold: fold,
      id: id,
      title: title,
      icon: icon,
      info: state == null ? null : () => state._headInfo(id),
      listenable: state?._headListenable(),
      child: child,
    );
  }
}

// ════════════════════════════════════════════════════════════════
// _ApiKeyStatusBadge
// ════════════════════════════════════════════════════════════════
class _ApiKeyStatusBadge extends StatelessWidget {
  final ApiKeyStatus status;

  /// 読込中 / 読込失敗は「未設定」と区別して表示する
  final bool loading;
  final bool failed;
  const _ApiKeyStatusBadge({
    required this.status,
    this.loading = false,
    this.failed = false,
  });

  @override
  Widget build(BuildContext context) {
    late Color color;
    late IconData icon;
    late String label;

    if (failed) {
      return _buildBadge(AppColors.error, Icons.error_outline, '読込失敗');
    }
    if (loading) {
      return _buildBadge(
          AppColors.onSurfaceVariant, Icons.hourglass_empty, '読込中');
    }

    switch (status) {
      case ApiKeyStatus.valid:
        color = AppColors.success;
        icon = Icons.check_circle;
        label = '設定済み（有効）';
        break;
      case ApiKeyStatus.invalid:
        color = AppColors.error;
        icon = Icons.cancel;
        label = '無効なAPIキー';
        break;
      case ApiKeyStatus.notSet:
        color = AppColors.warning;
        icon = Icons.warning_amber;
        label = '未設定';
        break;
    }

    return _buildBadge(color, icon, label);
  }

  Widget _buildBadge(Color color, IconData icon, String label) {
    return Container(
      key: const Key('apiKeyStatusBadge'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 6),
          Text(
            'APIキー: $label',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

/// アプリの版（pubspec.yaml の version）。読めないときは「（不明）」
class _AppVersionText extends StatelessWidget {
  const _AppVersionText();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      future: AppVersion.load(),
      builder: (context, snap) => Text(
        snap.connectionState == ConnectionState.done
            ? (snap.data ?? '（不明）')
            : '…',
        key: const Key('appVersionText'),
        style: const TextStyle(color: AppColors.onSurfaceVariant),
      ),
    );
  }
}

/// シフトの種類を足すときの名前
class _ShiftKindNameDialog extends StatefulWidget {
  const _ShiftKindNameDialog();

  @override
  State<_ShiftKindNameDialog> createState() => _ShiftKindNameDialogState();
}

class _ShiftKindNameDialogState extends State<_ShiftKindNameDialog> {
  final TextEditingController _label = TextEditingController();

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('種類を足す'),
        content: TextField(
          key: const Key('settingsShiftKindLabel'),
          controller: _label,
          autofocus: true,
          maxLength: ShiftKind.maxLabelLength,
          decoration: const InputDecoration(labelText: '名前（例：研修・半休）'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
          FilledButton(
            key: const Key('settingsShiftKindAddSave'),
            onPressed: () => Navigator.pop(context, _label.text.trim()),
            child: const Text('足す'),
          ),
        ],
      );
}

/// 設定で足したシフトの種類の 1 行（名前・キー・出勤として数えるか・消す）
class _ShiftKindRow extends StatefulWidget {
  const _ShiftKindRow({
    super.key,
    required this.kind,
    required this.usedKeys,
    required this.onChanged,
    required this.onDelete,
  });

  final ShiftKind kind;
  final Set<String> usedKeys;
  final ValueChanged<ShiftKind> onChanged;
  final VoidCallback onDelete;

  @override
  State<_ShiftKindRow> createState() => _ShiftKindRowState();
}

class _ShiftKindRowState extends State<_ShiftKindRow> {
  late final TextEditingController _key = TextEditingController(text: widget.kind.key);
  String? _error;

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  void _saveKey(String v) {
    final k = ShiftKind.normalizeKey(v);
    if (v.trim().isNotEmpty && k.isEmpty) {
      setState(() => _error = '英字か数字の 1 文字');
      return;
    }
    if (k.isNotEmpty && widget.usedKeys.contains(k)) {
      setState(() => _error = 'ほかの種類で使っています');
      return;
    }
    setState(() => _error = null);
    if (k != widget.kind.key) widget.onChanged(widget.kind.copyWith(key: k));
  }

  @override
  Widget build(BuildContext context) {
    final k = widget.kind;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SizedBox(
              width: 110,
              child: Text(k.label, style: const TextStyle(fontWeight: FontWeight.w600))),
          SizedBox(
            width: 72,
            child: TextField(
              key: Key('settingsShiftKindKey_${k.code}'),
              controller: _key,
              maxLength: 1,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(labelText: 'キー', counterText: '', errorText: _error),
              onSubmitted: _saveKey,
              onTapOutside: (_) => _saveKey(_key.text),
            ),
          ),
          FilterChip(
            key: Key('settingsShiftKindCounts_${k.code}'),
            label: const Text('出勤として数える'),
            selected: k.countsAsWork,
            onSelected: (v) => widget.onChanged(k.copyWith(countsAsWork: v)),
          ),
          IconButton(
            key: Key('settingsShiftKindDelete_${k.code}'),
            tooltip: '消す',
            onPressed: widget.onDelete,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
    );
  }
}
