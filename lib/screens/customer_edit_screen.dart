import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/line_automation_settings.dart';
import '../services/customer_service.dart';
import '../services/line_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/maps_js_service.dart';
import '../services/monthly_usage_service.dart';
import '../services/settings_service.dart';
import '../services/transport_location_resolver.dart';
import '../services/vacancy_notification_service.dart';
import '../theme/app_theme.dart';
import '../utils/kana_util.dart';
import '../widgets/geocode_candidate_sheet.dart';
import '../widgets/monthly_usage_chip.dart';
import '../widgets/motion/app_buttons.dart';
import '../widgets/motion/skeleton_gate.dart';
import '../widgets/motion/success_feedback.dart';
import '../widgets/skeletons/screen_skeletons.dart';
import '../widgets/unfocus_offscreen_text_field.dart';
import '../widgets/vacancy_notice_dialog.dart'
    show kLineGreen, LinkingCodeDialog;
import '../widgets/motion/app_spinner.dart';
import '../widgets/select_chip.dart';

class CustomerEditScreen extends StatefulWidget {
  final Customer? customer;

  const CustomerEditScreen({super.key, this.customer});

  @override
  State<CustomerEditScreen> createState() => _CustomerEditScreenState();
}

class _CustomerEditScreenState extends State<CustomerEditScreen> {
  final _formKey = GlobalKey<FormState>();
  bool _isLoading = false;
  bool get _isEditing => widget.customer != null;

  // ── Day 11: LINE 連携操作の進捗 ──────────────────────────
  bool _isIssuingCode = false;

  // ── Day 8: 送迎場所 座標バッファ（保存時に Customer に反映）──
  // index 0..2 = 送迎場所1〜3。テキストが変更されたら該当 slot を未解決に戻す。
  final List<double?> _locLats = [null, null, null];
  final List<double?> _locLngs = [null, null, null];
  final List<String> _locStatus = [
    Customer.locUnresolved,
    Customer.locUnresolved,
    Customer.locUnresolved,
  ];
  final List<String> _locOriginalText = ['', '', ''];
  final List<bool> _locBusy = [false, false, false];
  // Day 8 修正: 採用根拠（formattedAddress / types）。誤採用検出に使う。
  final List<String?> _locFormatted = [null, null, null];
  final List<String?> _locTypes = [null, null, null];

  // ── コントローラー ──────────────────────────────────────────────────
  late final TextEditingController _nameCtrl;
  late final TextEditingController _nameKanaCtrl;
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _lineUserIdCtrl;
  late final TextEditingController _guardianNameCtrl;
  late final TextEditingController _guardianPhoneCtrl;
  late final TextEditingController _recipientCertNumberCtrl;
  late final TextEditingController _notesCtrl;

  /// 学校（登録済みの学校名から選ぶか、新しく打つ）・学年（2026-12-02）
  late final TextEditingController _schoolCtrl;
  String? _grade;

  /// 学年を自動で上げない・進学しても学校は変わらない（段2 の 3）
  bool _noAutoAdvance = false;
  bool _keepSchool = false;
  late final TextEditingController _transport1Ctrl;
  late final TextEditingController _transport2Ctrl;
  late final TextEditingController _transport3Ctrl;

  /// 送迎場所 1〜3 の呼び名（例: 自宅・五中・母職場。空でもよい）
  final List<TextEditingController> _labelCtrls =
      List.generate(3, (_) => TextEditingController());

  /// ふだんのお迎え先（入力欄の番号 0〜2、[_usualNone] = お迎えなし、null = 未設定）
  int? _usualPickup;
  static const int _usualNone = -1;

  // ── 状態 ───────────────────────────────────────────────────────────
  DateTime? _birthday;
  DateTime? _certExpiry;
  String? _gender;
  int _monthlyAvailableDays = 23;
  int _currentMonthUsedDays = 0;

  // ── Day 9: 月間利用状況（既存児童のみ。AttendanceRecord から動的集計）──
  MonthlyUsage? _usage;
  bool _usageLoading = false;
  List<int> _regularDays = [];

  @override
  void initState() {
    super.initState();
    final c = widget.customer;
    // Day 9: 既存児童は当月の利用状況を動的集計して表示する
    if (c != null) {
      _usageLoading = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadUsage(c.id));
    }
    _nameCtrl = TextEditingController(text: c?.name ?? '');
    _nameKanaCtrl = TextEditingController(text: c?.nameKana ?? '');
    _phoneCtrl = TextEditingController(text: c?.phone ?? '');
    _lineUserIdCtrl = TextEditingController(text: c?.lineUserId ?? '');
    _guardianNameCtrl = TextEditingController(text: c?.guardianName ?? '');
    _guardianPhoneCtrl = TextEditingController(text: c?.guardianPhone ?? '');
    _recipientCertNumberCtrl =
        TextEditingController(text: c?.recipientCertNumber ?? '');
    _notesCtrl = TextEditingController(text: c?.notes ?? '');
    _schoolCtrl = TextEditingController(text: c?.school ?? '');
    _grade = c?.grade;
    _noAutoAdvance = c?.noAutoAdvanceGrade ?? false;
    _keepSchool = c?.keepSchoolOnAdvance ?? false;
    _transport1Ctrl = TextEditingController(
        text: c != null && c.transportLocations.isNotEmpty
            ? c.transportLocations[0]
            : '');
    _transport2Ctrl = TextEditingController(
        text: c != null && c.transportLocations.length > 1
            ? c.transportLocations[1]
            : '');
    _transport3Ctrl = TextEditingController(
        text: c != null && c.transportLocations.length > 2
            ? c.transportLocations[2]
            : '');

    // Day 8: 採用済み座標を読み込み
    if (c != null) {
      for (int i = 0; i < 3 && i < c.transportLocations.length; i++) {
        final coord = c.transportCoord(i);
        _locLats[i] = coord?.lat;
        _locLngs[i] = coord?.lng;
        _locStatus[i] = c.transportStatus(i);
        _locFormatted[i] = c.transportFormatted(i);
        final t = c.transportTypes(i);
        _locTypes[i] = t.isEmpty ? null : t.join(',');
        _locOriginalText[i] = c.transportLocations[i];
      }
    }
    // テキスト変更 → 座標を無効化（別の場所になるため）
    for (int i = 0; i < 3; i++) {
      _transportCtrl(i).addListener(() => _onLocationTextChanged(i));
    }
    _birthday = c?.birthday;
    _certExpiry = c?.recipientCertExpiry;
    _gender = c?.gender;
    _monthlyAvailableDays = c?.monthlyAvailableDays ?? 23;
    _currentMonthUsedDays = c?.currentMonthUsedDays ?? 0;
    _regularDays = List.from(c?.regularDays ?? []);
    if (c != null) {
      for (int i = 0; i < 3 && i < c.transportLocations.length; i++) {
        _labelCtrls[i].text = c.transportLabel(i) ?? '';
      }
      final u = c.usualPickup;
      _usualPickup = u == null ? null : (u.isNone ? _usualNone : u.index);
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _nameKanaCtrl.dispose();
    _phoneCtrl.dispose();
    _lineUserIdCtrl.dispose();
    _guardianNameCtrl.dispose();
    _guardianPhoneCtrl.dispose();
    _recipientCertNumberCtrl.dispose();
    _notesCtrl.dispose();
    _schoolCtrl.dispose();
    _transport1Ctrl.dispose();
    _transport2Ctrl.dispose();
    _transport3Ctrl.dispose();
    for (final c in _labelCtrls) {
      c.dispose();
    }
    super.dispose();
  }

  // ── ふりがなカナ変換 ─────────────────────────────────────────────

  void _convertKana() {
    final converted = KanaUtil.normalizeKana(_nameKanaCtrl.text);
    setState(() {
      _nameKanaCtrl.text = converted;
      _nameKanaCtrl.selection = TextSelection.fromPosition(
        TextPosition(offset: converted.length),
      );
    });
  }

  // ── 日付ピッカー ────────────────────────────────────────────────────

  Future<void> _pickBirthday() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _birthday ?? DateTime(2015, 4, 1),
      firstDate: DateTime(2000),
      lastDate: DateTime.now(),
      helpText: '生年月日を選択',
      locale: const Locale('ja', 'JP'),
    );
    if (picked != null && mounted) {
      setState(() => _birthday = picked);
    }
  }

  Future<void> _pickCertExpiry() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _certExpiry ?? DateTime.now().add(const Duration(days: 180)),
      firstDate: DateTime(2020),
      lastDate: DateTime(2030, 12, 31),
      helpText: '受給者証有効期限を選択',
      locale: const Locale('ja', 'JP'),
    );
    if (picked != null && mounted) {
      setState(() => _certExpiry = picked);
    }
  }

  // ── Day 8: 送迎場所 座標操作 ───────────────────────────────────────

  TextEditingController _transportCtrl(int i) => switch (i) {
        0 => _transport1Ctrl,
        1 => _transport2Ctrl,
        _ => _transport3Ctrl,
      };

  void _onLocationTextChanged(int i) {
    if (!mounted) return;
    final now = _transportCtrl(i).text.trim();
    setState(() {
      if (now != _locOriginalText[i] &&
          _locStatus[i] != Customer.locUnresolved) {
        // 別の場所に書き換えられた → 座標を無効化
        _locLats[i] = null;
        _locLngs[i] = null;
        _locStatus[i] = Customer.locUnresolved;
        _locFormatted[i] = null;
        _locTypes[i] = null;
      } else if (now == _locOriginalText[i] && widget.customer != null) {
        // 元に戻した → 元の座標を復元
        final coord = widget.customer!.transportCoord(i);
        if (coord != null && _locLats[i] == null) {
          _locLats[i] = coord.lat;
          _locLngs[i] = coord.lng;
          _locStatus[i] = widget.customer!.transportStatus(i);
          _locFormatted[i] = widget.customer!.transportFormatted(i);
          final t = widget.customer!.transportTypes(i);
          _locTypes[i] = t.isEmpty ? null : t.join(',');
        }
      }
      // それ以外も再 build（チップ行の表示/非表示切替のため）
    });
  }

  ({double lat, double lng})? _locCoord(int i) {
    final lat = _locLats[i];
    final lng = _locLngs[i];
    return (lat != null && lng != null) ? (lat: lat, lng: lng) : null;
  }

  void _snack(String msg, Color color) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg), backgroundColor: color));
  }

  /// 「候補を取得」
  Future<void> _fetchCandidates(int i) async {
    final address = _transportCtrl(i).text.trim();
    if (!TransportLocationResolver.isResolvable(address)) {
      _snack('送迎場所${i + 1} が未入力です', AppColors.warning);
      return;
    }
    setState(() => _locBusy[i] = true);
    try {
      // Day 8 修正2: 短名クエリの自動補完（表示文字列は変更しない）
      final query = TransportLocationResolver.buildGeocodeQuery(address);
      if (query != address) {
        debugPrint('[CustomerEdit] query augment: "$address" → "$query"');
      }
      final result = await MapsJsService.instance.geocodeCandidates(query);
      if (!mounted) return;
      if (result.isEmpty) {
        setState(() {
          _locLats[i] = null;
          _locLngs[i] = null;
          _locStatus[i] = Customer.locFailed;
          _locFormatted[i] = null;
          _locTypes[i] = null;
        });
        _snack('「$address」に該当する地点が見つかりませんでした', AppColors.error);
        return;
      }
      // Day 8 修正1: 1 件ヒットでも帯広市外・粒度不足・部分一致なら自動採用しない
      final judgement = result.isSingle
          ? TransportLocationResolver.judgeAutoAdopt(result.candidates.first)
          : null;
      final blocked = judgement != null && !judgement.allowed;
      if (blocked) {
        debugPrint(
            '[Resolver] auto-adopt blocked: "$address" → ${judgement.reasonText}');
      }
      final picked = await showGeocodeCandidateSheet(
        context,
        address: address,
        candidates: result.sortedByPreference,
        title: '送迎場所${i + 1} の候補',
        autoAdopted: result.isSingle && !blocked,
        blockReasonText: blocked ? judgement.reasonText : null,
        query: query,
      );
      if (picked == null) {
        // キャンセル: 自動採用可な 1 件のみ保持。ブロック時は未解決のまま。
        if (result.isSingle && !blocked && _locCoord(i) == null) {
          final c = result.candidates.first;
          setState(() {
            _locLats[i] = c.lat;
            _locLngs[i] = c.lng;
            _locStatus[i] = Customer.locResolved;
            _locFormatted[i] = c.formattedAddress;
            _locTypes[i] = c.types.isEmpty ? null : c.types.join(',');
          });
        } else if (blocked) {
          _snack(
              '送迎場所${i + 1}: 自動採用不可（${judgement.reasonText}）。'
              '候補を選んで採用してください。',
              AppColors.warning);
        }
        return;
      }
      // 受け入れ基準5: 国レベル座標はどの経路でも保存しない
      if (!TransportLocationResolver.isStorableCandidate(picked)) {
        _snack(
            '「${picked.formattedAddress}」は国レベルの座標のため採用できません', AppColors.error);
        return;
      }
      setState(() {
        _locLats[i] = picked.lat;
        _locLngs[i] = picked.lng;
        _locStatus[i] = Customer.locManual;
        _locFormatted[i] = picked.formattedAddress;
        _locTypes[i] = picked.types.isEmpty ? null : picked.types.join(',');
      });
      _snack('送迎場所${i + 1}: ${picked.formattedAddress} を採用（保存で確定）',
          AppColors.success);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _locLats[i] = null;
        _locLngs[i] = null;
        _locStatus[i] = Customer.locFailed;
        _locFormatted[i] = null;
        _locTypes[i] = null;
      });
      _snack('候補取得に失敗: $e', AppColors.error);
    } finally {
      if (mounted) setState(() => _locBusy[i] = false);
    }
  }

  // ── 地図から直接ピン指定（最終手段 / Day 8 追加改修） ──────────

  /// 編集中バッファの座標から初期位置算出用の一時 Customer を組む
  ///
  /// 保存前の編集中状態（_locLats/_locLngs/_locStatus）を反映させるため、
  /// widget.customer ではなくバッファから作る。
  Customer _bufferAsCustomer() {
    final locs = <String>[];
    final lats = <double?>[];
    final lngs = <double?>[];
    final stat = <String>[];
    for (int k = 0; k < 3; k++) {
      // 空欄も index を保つためプレースホルダを入れる（座標の添字整合が重要）
      locs.add(_transportCtrl(k).text.trim());
      lats.add(_locLats[k]);
      lngs.add(_locLngs[k]);
      stat.add(_locStatus[k]);
    }
    return Customer(
      name: _nameCtrl.text.trim().isEmpty ? '（新規）' : _nameCtrl.text.trim(),
      nameKana: 'テンポラリ',
      transportLocations: locs,
      transportLocationLats: lats,
      transportLocationLngs: lngs,
      transportLocationStatus: stat,
    );
  }

  /// geocode 0 件・採用可能な候補なしでも位置を確定できる最終手段
  Future<void> _pickOnMap(int i) async {
    final settings = SettingsService.instance.getSettings();
    final initial = TransportLocationResolver.resolveInitialPinPosition(
      _bufferAsCustomer(),
      i,
      facilityLat: settings.facilityLat,
      facilityLng: settings.facilityLng,
    );
    final label = _transportCtrl(i).text.trim();
    debugPrint('[CustomerEdit] pickOnMap: [$i] initial=$initial');
    final picked = await showMapPinPickerDialog(
      context,
      initial: initial,
      title: '送迎場所${i + 1}',
      addressLabel: label.isEmpty ? null : label,
      reverseGeocode: (lat, lng) async {
        final r = await MapsJsService.instance.reverseGeocode(lat, lng);
        return r.ok ? r.formattedAddress : null;
      },
    );
    if (picked == null || !mounted) return;
    setState(() {
      _locLats[i] = picked.lat;
      _locLngs[i] = picked.lng;
      _locStatus[i] = Customer.locManual;
      // 逆ジオコードが「日本」等を返した場合も「手動指定地点」に置き換える
      // （sanitizeCoords による誤破棄を防ぐ）
      _locFormatted[i] = TransportLocationResolver.sanitizeManualLabel(
          picked.formattedAddress);
      _locTypes[i] = TransportLocationResolver.manualPinTypes.join(',');
    });
    _snack('送迎場所${i + 1}: ${_locFormatted[i]} を手動指定（保存で確定）', AppColors.success);
  }

  /// 「地図で微調整」
  Future<void> _adjustOnMap(int i) async {
    final coord = _locCoord(i);
    // 座標がなければ事業所座標（または帯広中心）から開始
    final start = coord != null
        ? LatLng(coord.lat, coord.lng)
        : const LatLng(42.9238, 143.1966);
    final picked = await showAdjustCoordDialog(
      context,
      initial: start,
      title: '送迎場所${i + 1}',
      snippet: _transportCtrl(i).text.trim(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _locLats[i] = picked.latitude;
      _locLngs[i] = picked.longitude;
      _locStatus[i] = Customer.locManual;
      _locFormatted[i] = '地図で指定';
      _locTypes[i] = 'premise';
    });
  }

  void _clearCoord(int i) {
    setState(() {
      _locLats[i] = null;
      _locLngs[i] = null;
      _locStatus[i] = Customer.locUnresolved;
      _locFormatted[i] = null;
      _locTypes[i] = null;
    });
  }

  // ── 保存 ────────────────────────────────────────────────────────────

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('入力内容を確認してください'),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    setState(() => _isLoading = true);

    try {
      // Day 8: 空欄を詰めつつ座標・ステータスも同じ順序で揃える
      final transportLocations = <String>[];
      final locLats = <double?>[];
      final locLngs = <double?>[];
      final locStatus = <String>[];
      final locFormatted = <String?>[];
      final locTypes = <String?>[];
      final locLabels = <String?>[];
      for (int i = 0; i < 3; i++) {
        final t = _transportCtrl(i).text.trim();
        if (t.isEmpty) continue;
        transportLocations.add(t);
        final label = _labelCtrls[i].text.trim();
        locLabels.add(label.isEmpty ? null : label);
        locLats.add(_locLats[i]);
        locLngs.add(_locLngs[i]);
        locStatus.add(_locStatus[i]);
        locFormatted.add(_locFormatted[i]);
        locTypes.add(_locTypes[i]);
      }
      // ふだんのお迎え先: 空欄を詰めたあとの番号に直す（空欄を選んでいたら未設定）
      final usualNone = _usualPickup == _usualNone;
      final usualIndex = usualNone
          ? null
          : Customer.compactedIndex(
              [for (int i = 0; i < 3; i++) _transportCtrl(i).text],
              _usualPickup);

      if (_isEditing) {
        final updated = Customer(
          id: widget.customer!.id,
          name: _nameCtrl.text.trim(),
          nameKana: KanaUtil.normalizeKana(_nameKanaCtrl.text.trim()),
          birthday: _birthday,
          gender: _gender,
          phone: _phoneCtrl.text.trim().isEmpty ? null : _phoneCtrl.text.trim(),
          lineUserId: _lineUserIdCtrl.text.trim().isEmpty
              ? null
              : _lineUserIdCtrl.text.trim(),
          guardianName: _guardianNameCtrl.text.trim().isEmpty
              ? null
              : _guardianNameCtrl.text.trim(),
          guardianPhone: _guardianPhoneCtrl.text.trim().isEmpty
              ? null
              : _guardianPhoneCtrl.text.trim(),
          recipientCertNumber: _recipientCertNumberCtrl.text.trim().isEmpty
              ? null
              : _recipientCertNumberCtrl.text.trim(),
          recipientCertExpiry: _certExpiry,
          monthlyAvailableDays: _monthlyAvailableDays,
          currentMonthUsedDays: _currentMonthUsedDays,
          regularDays: List.from(_regularDays),
          transportLocations: transportLocations,
          notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
          createdAt: widget.customer!.createdAt,
          isActive: widget.customer!.isActive,
          transportLocationLats: locLats,
          transportLocationLngs: locLngs,
          transportLocationStatus: locStatus,
          transportLocationFormatted: locFormatted,
          transportLocationTypes: locTypes,
          transportLocationLabels: locLabels,
          usualPickupIndex: usualIndex,
          usualNoPickup: usualNone,
          // 学校も学年も変えていなければ保存の値のまま（進学で学校の確認が要る印を消さない）。
          // 変えたときは今の年度の学年として保存する（段2 の 3）
          school: _schoolGradeUnchanged ? widget.customer!.storedSchool : _schoolOrNull,
          grade: _schoolGradeUnchanged ? widget.customer!.storedGrade : _grade,
          gradeYear: _schoolGradeUnchanged ? widget.customer!.gradeYear : null,
          noAutoAdvanceGrade: _noAutoAdvance,
          keepSchoolOnAdvance: _keepSchool,
        );
        await CustomerService.instance.updateCustomer(updated);
      } else {
        final customer = Customer(
          name: _nameCtrl.text.trim(),
          nameKana: KanaUtil.normalizeKana(_nameKanaCtrl.text.trim()),
          birthday: _birthday,
          gender: _gender,
          phone: _phoneCtrl.text.trim().isEmpty ? null : _phoneCtrl.text.trim(),
          lineUserId: _lineUserIdCtrl.text.trim().isEmpty
              ? null
              : _lineUserIdCtrl.text.trim(),
          guardianName: _guardianNameCtrl.text.trim().isEmpty
              ? null
              : _guardianNameCtrl.text.trim(),
          guardianPhone: _guardianPhoneCtrl.text.trim().isEmpty
              ? null
              : _guardianPhoneCtrl.text.trim(),
          recipientCertNumber: _recipientCertNumberCtrl.text.trim().isEmpty
              ? null
              : _recipientCertNumberCtrl.text.trim(),
          recipientCertExpiry: _certExpiry,
          monthlyAvailableDays: _monthlyAvailableDays,
          currentMonthUsedDays: _currentMonthUsedDays,
          regularDays: List.from(_regularDays),
          transportLocations: transportLocations,
          notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
          transportLocationLats: locLats,
          transportLocationLngs: locLngs,
          transportLocationStatus: locStatus,
          transportLocationFormatted: locFormatted,
          transportLocationTypes: locTypes,
          transportLocationLabels: locLabels,
          usualPickupIndex: usualIndex,
          usualNoPickup: usualNone,
          school: _schoolOrNull,
          grade: _grade,
          noAutoAdvanceGrade: _noAutoAdvance,
          keepSchoolOnAdvance: _keepSchool,
        );
        await CustomerService.instance.addCustomer(customer);
      }

      if (!mounted) return;
      // 保存成功: チェックマーク付きスナックバー（文言は従来どおり）
      showSuccessSnack(context, _isEditing ? '顧客情報を保存しました' : '顧客を登録しました');
      Navigator.of(context).pop(true);
    } on StaffNotSelectedException {
      // 担当者の選択を閉じた → 保存しない（入力内容は画面に残る）
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('保存に失敗しました: $e'),
          backgroundColor: AppColors.error,
        ),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // ── 削除 ────────────────────────────────────────────────────────────

  Future<void> _confirmDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: AppColors.error, size: 22),
            SizedBox(width: 8),
            Text('在籍終了にしますか？'),
          ],
        ),
        content: Text(
          '「${widget.customer!.name}」を在籍終了にします。\n'
          'データは削除されず、顧客一覧から非表示になります。\n\n'
          '顧客管理の「在籍終了の顧客」から、いつでも在籍に戻せます。',
          style: const TextStyle(height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('キャンセル'),
          ),
          AppElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.error,
            ),
            child: const Text('在籍終了にする'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        await CustomerService.instance.deleteCustomer(widget.customer!.id);
      } on StaffNotSelectedException {
        return; // 担当者の選択を閉じた → 何もしない
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('「${widget.customer!.name}」を在籍終了にしました'),
          backgroundColor: AppColors.warning,
        ),
      );
      Navigator.of(context).pop(true);
    }
  }

  // ── ビルド ──────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_isEditing ? '顧客情報の編集' : '新規登録'),
        actions: [
          if (_isEditing && widget.customer!.isActive)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: '在籍終了にする',
              color: Colors.white,
              onPressed: _confirmDelete,
            ),
          const SizedBox(width: 4),
        ],
      ),
      body: UnfocusOffscreenTextField(
        child: Form(
          key: _formKey,
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 100),
            child: Column(
              children: [
                _buildSection('基本情報', _buildBasicInfo()),
                _buildSection('学校・学年', _buildSchoolInfo()),
                _buildSection('保護者情報', _buildGuardianInfo()),
                _buildSection('受給者証', _buildCertInfo()),
                _buildSection('定期利用', _buildRegularInfo()),
                if (_isEditing)
                  _buildSection('今月の利用状況', _buildMonthlyUsageInfo()),
                _buildSection('送迎場所', _buildTransportInfo()),
                _buildSection('備考', _buildNotesInfo()),
              ],
            ),
          ),
        ),
      ),
      // ── 画面下固定の保存ボタン ─────────────────────────────────────
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: SizedBox(
            height: 56,
            child: AppElevatedButton(
              onPressed: _isLoading ? null : _save,
              child: _isLoading
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: AppSpinner(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Text(
                      _isEditing ? '保存する' : '登録する',
                      style: const TextStyle(fontSize: 16),
                    ),
            ),
          ),
        ),
      ),
    );
  }

  // ── セクション共通ラッパー ───────────────────────────────────────────

  Widget _buildSection(String title, Widget child) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Text(
              title,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AppColors.primary,
                letterSpacing: 0.5,
              ),
            ),
          ),
          const Divider(height: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: child,
          ),
        ],
      ),
    );
  }

  // ── セクション1: 基本情報 ────────────────────────────────────────────

  Widget _buildBasicInfo() {
    return Column(
      children: [
        // 氏名
        TextFormField(
          controller: _nameCtrl,
          decoration: const InputDecoration(
            labelText: '氏名 *',
            hintText: '例: 山田 太郎',
          ),
          validator: (v) => (v == null || v.trim().isEmpty) ? '氏名は必須です' : null,
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        // ふりがな
        TextFormField(
          controller: _nameKanaCtrl,
          decoration: InputDecoration(
            labelText: 'ふりがな *',
            hintText: '例: ヤマダ タロウ',
            suffixIcon: TextButton.icon(
              onPressed: _convertKana,
              icon: const Icon(Icons.autorenew, size: 16),
              label: const Text('カナ変換', style: TextStyle(fontSize: 12)),
            ),
          ),
          validator: (v) =>
              (v == null || v.trim().isEmpty) ? 'ふりがなは必須です' : null,
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        // 生年月日
        InkWell(
          onTap: _pickBirthday,
          borderRadius: BorderRadius.circular(8),
          child: InputDecorator(
            decoration: const InputDecoration(
              labelText: '生年月日',
              suffixIcon: Icon(Icons.calendar_today, size: 18),
            ),
            child: Text(
              _birthday != null
                  ? DateFormat('yyyy年M月d日').format(_birthday!)
                  : '未設定',
              style: TextStyle(
                color: _birthday != null
                    ? AppColors.onSurface
                    : AppColors.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        // 性別
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '性別',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: ['男児', '女児'].map((g) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: SelectChip(
                    label: g,
                    selected: _gender == g,
                    onSelected: (selected) {
                      setState(() => _gender = selected ? g : null);
                    },
                  ),
                );
              }).toList(),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // 電話番号
        TextFormField(
          controller: _phoneCtrl,
          decoration: const InputDecoration(
            labelText: '電話番号',
            hintText: '例: 090-1234-5678',
            prefixIcon: Icon(Icons.phone, size: 18),
          ),
          keyboardType: TextInputType.phone,
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[\d\-\(\)\+]')),
          ],
          textInputAction: TextInputAction.next,
        ),
      ],
    );
  }

  // ── セクション: 学校・学年（2026-12-02）─────────────────────────────

  /// 編集で学校・学年を変えていない
  bool get _schoolGradeUnchanged {
    final c = widget.customer;
    return c != null && _schoolOrNull == c.school && _grade == c.grade;
  }

  String? get _schoolOrNull {
    final s = _schoolCtrl.text.trim();
    return s.isEmpty ? null : s;
  }

  /// 登録済みの学校名（在籍中の児童のもの。五十音の順）
  List<String> _registeredSchools() {
    final set = <String>{
      for (final c in CustomerService.instance.getAllCustomers())
        if ((c.school ?? '').trim().isNotEmpty) c.school!.trim(),
    };
    return set.toList()..sort();
  }

  Future<void> _pickSchool() async {
    final schools = _registeredSchools();
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('登録済みの学校から選ぶ'),
        children: [
          if (schools.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Text('まだ登録された学校がありません。学校名を打って入れてください。'),
            ),
          for (final s in schools)
            SimpleDialogOption(
              key: ValueKey('schoolOption_$s'),
              onPressed: () => Navigator.of(ctx).pop(s),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Align(alignment: Alignment.centerLeft, child: Text(s)),
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _schoolCtrl.text = picked);
  }

  Widget _buildSchoolInfo() {
    final c = widget.customer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 4 月の進級（段2 の 3）
        if (c != null && c.needsSchoolCheck && _schoolGradeUnchanged)
          _gradeNote(
            const Key('customerSchoolCheckNote'),
            '学校の確認が必要です（${c.grade} に進学。前の学校: ${c.previousSchool ?? 'なし'}）。'
            '新しい学校を入れてください。お迎え先も見直してください。',
          ),
        if (c != null && c.isGraduated && _schoolGradeUnchanged)
          _gradeNote(
            const Key('customerGraduatedNote'),
            '高3 の次の年度になりました（卒業）。利用が続くか確かめてください。'
            '続けるときは学年を選び直してください（「その他」も選べます）。',
          ),
        TextFormField(
          key: const Key('customerSchoolField'),
          controller: _schoolCtrl,
          decoration: InputDecoration(
            labelText: '学校',
            hintText: '登録済みの学校から選ぶか、新しく打つ',
            suffixIcon: IconButton(
              key: const Key('customerSchoolPick'),
              icon: const Icon(Icons.list_alt),
              tooltip: '登録済みの学校から選ぶ',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: _pickSchool,
            ),
          ),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        const Text(
          '学年',
          style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final g in Customer.kGrades)
              SelectChip(
                key: ValueKey('customerGrade_$g'),
                label: g,
                selected: _grade == g,
                onSelected: (sel) => setState(() => _grade = sel ? g : null),
              ),
          ],
        ),
        const SizedBox(height: 8),
        // 白いカードの上でも押したときの波紋が見えるよう、透明の Material を挟む
        Material(
          type: MaterialType.transparency,
          child: Column(children: [
        CheckboxListTile(
          key: const Key('customerNoAutoAdvance'),
          visualDensity: VisualDensity.standard,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _noAutoAdvance,
          title: const Text('学年を自動で上げない'),
          subtitle: const Text('4 月 1 日に学年を上げません（学年はこの画面で直します）',
              style: TextStyle(fontSize: 12)),
          onChanged: (v) => setState(() => _noAutoAdvance = v ?? false),
        ),
        CheckboxListTile(
          key: const Key('customerKeepSchool'),
          visualDensity: VisualDensity.standard,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _keepSchool,
          title: const Text('進学しても学校は変わらない'),
          subtitle: const Text('義務教育学校など。小6 → 中1、中3 → 高1 でも学校をそのままにします',
              style: TextStyle(fontSize: 12)),
          onChanged: (v) => setState(() {
            _keepSchool = v ?? false;
            // 学校の確認が要る児童: 前の学校をそのまま入れる
            final prev = widget.customer?.previousSchool;
            if (_keepSchool && _schoolCtrl.text.trim().isEmpty && prev != null) {
              _schoolCtrl.text = prev;
            }
          }),
        ),
          ]),
        ),
      ],
    );
  }

  Widget _gradeNote(Key key, String text) => Container(
        key: key,
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppColors.warning.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.warning.withValues(alpha: 0.5)),
        ),
        child: Text(text, style: const TextStyle(fontSize: 13)),
      );

  // ── セクション2: 保護者情報 ──────────────────────────────────────────

  Widget _buildGuardianInfo() {
    return Column(
      children: [
        TextFormField(
          controller: _guardianNameCtrl,
          decoration: const InputDecoration(
            labelText: '保護者氏名',
            hintText: '例: 山田 花子',
          ),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        TextFormField(
          controller: _guardianPhoneCtrl,
          decoration: const InputDecoration(
            labelText: '保護者電話番号',
            hintText: '例: 080-9876-5432',
            prefixIcon: Icon(Icons.phone, size: 18),
          ),
          keyboardType: TextInputType.phone,
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[\d\-\(\)\+]')),
          ],
          textInputAction: TextInputAction.next,
        ),
        // 段3-0: LINE の ID は手で入れない（保護者が連携コードを送るとつながる）。
        // 古い形の連携の値（_lineUserIdCtrl）は、保存でそのまま引き継ぐ
        const SizedBox(height: 14),
        ListenableBuilder(
          listenable: Listenable.merge([LineService.instance, PickupConfirmService.instance]),
          builder: (context, _) => _buildLineLinkageSection(),
        ),
      ],
    );
  }

  // ── LINE 連携セクション（段3-0: 保護者ごとのつながり）──────────────────

  /// 当日の確認を送る保護者（段3-C）。保護者が 2 人以上（ブロックしていない）ときだけ出す。
  /// 選んでいなければ、最初に連携した保護者に送る。
  Widget _buildConfirmTarget(String customerId, List<LineLinkContact> contacts) {
    final dateFmt = DateFormat('M/d');
    final active = <(int, LineLinkContact)>[
      for (var i = 0; i < contacts.length; i++)
        if (!contacts[i].blocked) (i, contacts[i]),
    ];
    final byLinked = [...active]..sort((a, b) => (a.$2.linkedAt ?? DateTime(2000))
        .compareTo(b.$2.linkedAt ?? DateTime(2000)));
    final chosen = PickupConfirmService.instance.confirmTargetOf(customerId);
    final value = active.any((x) => x.$2.contactId == chosen)
        ? chosen!
        : byLinked.first.$2.contactId;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          const Text('当日の確認を送る保護者', style: TextStyle(fontSize: 12)),
          DropdownButton<String>(
            key: const Key('customerLineConfirmTarget'),
            value: value,
            itemHeight: 48,
            items: [
              for (final (i, c) in active)
                DropdownMenuItem(
                  value: c.contactId,
                  child: Text(
                    '保護者 ${i + 1}'
                    '${c.linkedAt == null ? '' : '（${dateFmt.format(c.linkedAt!)} 連携）'}'
                    '${c.contactId == byLinked.first.$2.contactId ? '・最初に連携' : ''}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
            onChanged: (v) async {
              if (v == null || v == value) return;
              try {
                await PickupConfirmService.instance.setConfirmTarget(customerId, v);
              } on StaffNotSelectedException {
                // 担当者を選ばなかった（変えない）
              }
            },
          ),
        ],
      ),
    );
  }

  /// 連携コードの発行・連携状況（保護者ごと）の表示・解除。
  /// 連携状況は facilities/{f}/lineLinkStatus（Functions が書く）を表示する。生の LINE の ID は出さない。
  /// 古い形の連携（段3-0 より前の連携・取り込みの LINE の ID）は「古い形」と出す（送信には使える）。
  Widget _buildLineLinkageSection() {
    final customer = widget.customer;
    final legacyId = _lineUserIdCtrl.text.trim();
    final hasLegacy = VacancyNotificationService.isValidLineUserId(legacyId);
    final status = customer == null ? null : LineService.instance.statusOf(customer.id);
    final contacts = status?.contacts ?? const <LineLinkContact>[];
    final active = contacts.where((c) => !c.blocked).length;
    final linked = active > 0 || hasLegacy;
    final badge = active > 0
        ? (active >= 2 ? '連携済み（保護者 $active人）' : '連携済み')
        : hasLegacy
            ? '連携済み（古い形）'
            : contacts.isNotEmpty
                ? 'ブロック中'
                : '未連携';
    final dateFmt = DateFormat('M/d');
    const buttonSize = Size(48, 48);

    return Container(
      key: const Key('customerLineSection'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: kLineGreen.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: kLineGreen.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.chat_bubble_outline, size: 17, color: kLineGreen),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('LINE連携（保護者）',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
              ),
              Container(
                key: const Key('customerLineBadge'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: linked
                      ? kLineGreen
                      : AppColors.onSurfaceVariant.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(badge,
                    style: TextStyle(
                        fontSize: 10,
                        color: linked ? Colors.white : AppColors.onSurfaceVariant,
                        fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            !linked && contacts.isNotEmpty
                ? '保護者が公式アカウントをブロックしているため、LINE でお知らせできません。'
                    'ブロックを解除してもらうと、また送れるようになります（連携し直す必要はありません）。'
                : linked
                ? '欠席で空きが出た際に、LINE でお知らせできます。'
                    '保護者が 2 人いる場合は、それぞれ連携コードを送ってもらえます（上書きしません）。'
                : '未連携です。「連携コード発行」で6桁のコードを発行し、'
                    '保護者に公式アカウントへ送信してもらってください。'
                    'きょうだいは、児童ごとのコードを同じ LINE から送ってもらえます。',
            style: const TextStyle(fontSize: 11, height: 1.5, color: AppColors.onSurfaceVariant),
          ),
          for (var i = 0; i < contacts.length; i++)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                key: ValueKey('customerLineContact_$i'),
                children: [
                  Icon(contacts[i].blocked ? Icons.block : Icons.person_outline,
                      size: 16,
                      color: contacts[i].blocked ? AppColors.error : AppColors.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '保護者 ${i + 1}'
                      '${contacts[i].linkedAt == null ? '' : '（${dateFmt.format(contacts[i].linkedAt!)} 連携）'}'
                      '${contacts[i].blocked ? '・ブロック中（送れません）' : ''}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  TextButton(
                    key: ValueKey('customerLineUnlinkOne_$i'),
                    style: TextButton.styleFrom(
                      minimumSize: buttonSize,
                      visualDensity: VisualDensity.standard,
                      foregroundColor: AppColors.error,
                    ),
                    onPressed: () => _unlinkLine(contactId: contacts[i].contactId),
                    child: const Text('外す', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          if (customer != null && active >= 2) _buildConfirmTarget(customer.id, contacts),
          if (hasLegacy)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text(
                '古い形の連携があります（段3-0 より前の連携・取り込み）。'
                'このままでも送れますが、連携コードで連携し直すと保護者ごとに管理できます。',
                key: Key('customerLineLegacyNote'),
                style: TextStyle(fontSize: 11, height: 1.5, color: AppColors.onSurfaceVariant),
              ),
            ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const Key('customerLineIssueCode'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: kLineGreen,
                  side: BorderSide(color: kLineGreen.withValues(alpha: 0.6)),
                  minimumSize: buttonSize,
                  visualDensity: VisualDensity.standard,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                icon: _isIssuingCode
                    ? const SizedBox(width: 13, height: 13, child: AppSpinner(strokeWidth: 2))
                    : const Icon(Icons.qr_code_2, size: 15),
                label: const Text('LINE連携コード発行', style: TextStyle(fontSize: 12)),
                onPressed: _isIssuingCode ? null : _issueLinkingCode,
              ),
              if (contacts.isNotEmpty || hasLegacy)
                OutlinedButton.icon(
                  key: const Key('customerLineUnlinkAll'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.error,
                    side: BorderSide(color: AppColors.error.withValues(alpha: 0.5)),
                    minimumSize: buttonSize,
                    visualDensity: VisualDensity.standard,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  icon: const Icon(Icons.link_off, size: 15),
                  label: const Text('連携をすべて解除', style: TextStyle(fontSize: 12)),
                  onPressed: () => _unlinkLine(),
                ),
            ],
          ),
          if (!_isEditing) ...[
            const SizedBox(height: 8),
            const Text(
              '※連携コードの発行は、先に児童を保存してから行ってください。',
              style: TextStyle(fontSize: 10, color: AppColors.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }

  /// 連携コードを発行して表示する
  Future<void> _issueLinkingCode() async {
    final customer = widget.customer;
    if (customer == null) {
      _showSnack('先に児童を保存してから連携コードを発行してください。', isError: true);
      return;
    }
    final name =
        _nameCtrl.text.trim().isEmpty ? customer.name : _nameCtrl.text.trim();

    setState(() => _isIssuingCode = true);
    try {
      final code = await VacancyNotificationService.instance.issueLinkingCode(
        customerId: customer.id,
        childName: name,
      );
      if (!mounted) return;
      setState(() => _isIssuingCode = false);
      await LinkingCodeDialog.show(
        context,
        code: code,
        childName: name,
        expiresAt:
            DateTime.now().add(VacancyNotificationService.linkingCodeTtl),
      );
    } on VacancyLinkageException catch (e) {
      if (!mounted) return;
      setState(() => _isIssuingCode = false);
      _showSnack(e.message, isError: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _isIssuingCode = false);
      _showSnack('連携コードの発行に失敗しました。通信状況を確認してください。', isError: true);
    }
  }

  /// 連携を解除する（[contactId] を指定すればその保護者だけ）
  Future<void> _unlinkLine({String? contactId}) async {
    final customer = widget.customer;
    if (customer == null) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(contactId == null ? 'LINE連携をすべて解除しますか？' : 'この保護者の連携を外しますか？'),
        content: Text(
          contactId == null
              ? '解除すると、このご家庭には LINE のお知らせが送れなくなります。\n'
                  '再連携するには新しい連携コードの発行が必要です。'
              : 'この保護者には、この児童についての LINE のお知らせが届かなくなります。\n'
                  'ほかの保護者の連携はそのままです。',
          style: const TextStyle(fontSize: 12, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.error),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('解除する'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await VacancyNotificationService.instance.unlink(customer.id, contactId: contactId);
      if (!mounted) return;
      if (contactId == null) setState(() => _lineUserIdCtrl.text = '');
      _showSnack(contactId == null ? 'LINE連携を解除しました' : '保護者の連携を外しました');
    } on VacancyLinkageException catch (e) {
      if (!mounted) return;
      _showSnack(e.message, isError: true);
    }
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? AppColors.error : AppColors.success,
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: isError ? 4 : 3),
      ),
    );
  }

  // ── セクション3: 受給者証 ─────────────────────────────────────────────

  Widget _buildCertInfo() {
    return Column(
      children: [
        TextFormField(
          controller: _recipientCertNumberCtrl,
          decoration: const InputDecoration(
            labelText: '受給者証番号',
            hintText: '例: 1234567890',
            prefixIcon: Icon(Icons.badge_outlined, size: 18),
          ),
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        // 受給者証有効期限
        InkWell(
          onTap: _pickCertExpiry,
          borderRadius: BorderRadius.circular(8),
          child: InputDecorator(
            decoration: const InputDecoration(
              labelText: '受給者証有効期限',
              suffixIcon: Icon(Icons.calendar_today, size: 18),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _certExpiry != null
                        ? DateFormat('yyyy年M月d日').format(_certExpiry!)
                        : '未設定',
                    style: TextStyle(
                      color: _certExpiry != null
                          ? (_certExpiry!.isBefore(
                                  DateTime.now().add(const Duration(days: 30)))
                              ? AppColors.error
                              : AppColors.onSurface)
                          : AppColors.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_certExpiry != null)
                  GestureDetector(
                    onTap: () => setState(() => _certExpiry = null),
                    child: const Icon(Icons.clear,
                        size: 16, color: AppColors.onSurfaceVariant),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // 月間支給量
        Row(
          children: [
            const Expanded(
              child: Text(
                '月間支給量（日）',
                style: TextStyle(color: AppColors.onSurface),
              ),
            ),
            _buildNumberInput(
              value: _monthlyAvailableDays,
              min: 1,
              max: 31,
              onChanged: (v) => setState(() => _monthlyAvailableDays = v),
            ),
          ],
        ),
      ],
    );
  }

  // ── セクション4: 定期利用 ─────────────────────────────────────────────

  Widget _buildRegularInfo() {
    // 2026-12-01: 日曜も選べる（日曜を含む児童が見えて、選び直せるように）
    const dayLabels = {1: '月', 2: '火', 3: '水', 4: '木', 5: '金', 6: '土', 7: '日'};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '定期利用曜日',
          style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          children: dayLabels.entries.map((entry) {
            final isSelected = _regularDays.contains(entry.key);
            return SelectChip(
              label: entry.value,
              selected: isSelected,
              onSelected: (selected) {
                setState(() {
                  if (selected) {
                    _regularDays.add(entry.key);
                    _regularDays.sort();
                  } else {
                    _regularDays.remove(entry.key);
                  }
                });
              },
            );
          }).toList(),
        ),
        if (_isEditing) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              const Expanded(
                child: Text(
                  '当月利用日数',
                  style: TextStyle(color: AppColors.onSurface),
                ),
              ),
              _buildNumberInput(
                value: _currentMonthUsedDays,
                min: 0,
                max: _monthlyAvailableDays,
                onChanged: (v) => setState(() => _currentMonthUsedDays = v),
              ),
            ],
          ),
        ],
      ],
    );
  }

  // ── セクション: 今月の利用状況（Day 9）─────────────────────────────

  /// 当月の利用状況を読み込む
  ///
  /// 正は AttendanceRecord の動的集計（MonthlyUsageService）。
  /// 取得後は画面の「当月利用日数」入力も実績値に合わせて同期する。
  Future<void> _loadUsage(String customerId) async {
    try {
      final u = await MonthlyUsageService.instance
          .getUsage(customerId, DateTime.now());
      if (!mounted) return;
      setState(() {
        _usage = u;
        _usageLoading = false;
        // キャッシュ入力値を実績に合わせる（保存時の巻き戻りを防ぐ）
        _currentMonthUsedDays = u.usedActual;
      });
    } catch (e) {
      debugPrint('[CustomerEditScreen] usage load failed: $e');
      if (!mounted) return;
      // 骨格のまま放置しない（エラー表示＋再試行へ）
      setState(() => _usageLoading = false);
    }
  }

  void _retryLoadUsage() {
    final c = widget.customer;
    if (c == null) return;
    setState(() => _usageLoading = true);
    _loadUsage(c.id);
  }

  Widget _buildMonthlyUsageInfo() {
    final u = _usage;
    // 読込中は最終レイアウトと同構造の骨格 → 完了でクロスフェード。
    // 失敗時は骨格のまま放置せず、メッセージ＋再試行を出す。
    return SkeletonGate(
      loading: _usageLoading,
      fillParent: false,
      errorMessage: u == null ? '利用状況を取得できませんでした' : null,
      onRetry: _retryLoadUsage,
      skeleton: const MonthlyUsageSkeleton(),
      builder: (_) => _buildMonthlyUsageBody(u!),
    );
  }

  Widget _buildMonthlyUsageBody(MonthlyUsage u) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('${u.month.year}年${u.month.month}月',
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            const Spacer(),
            MonthlyUsageChip(usage: u),
          ],
        ),
        const SizedBox(height: 12),
        MonthlyUsageStats(usage: u),
        const SizedBox(height: 12),
        if (u.isOverProjected) ...[
          OverProjectedBanner(usage: u),
          const SizedBox(height: 12),
        ],
        MonthlyUsageCalendar(usage: u, today: DateTime.now()),
        const SizedBox(height: 10),
        const Text(
          '※ 実績は出席記録（在室・退室）から自動集計しています。'
          '欠席・未出席の予定は実績に含まれません。',
          style: TextStyle(fontSize: 11, color: AppColors.onSurfaceVariant),
        ),
      ],
    );
  }

  // ── セクション5: 送迎場所 ─────────────────────────────────────────────

  Widget _buildTransportInfo() {
    const hints = ['例: 〇〇小学校', '例: ○○公民館', '例: 自宅'];
    const icons = [
      Icons.directions_car,
      Icons.directions_car,
      Icons.home_outlined
    ];
    return Column(
      children: [
        for (int i = 0; i < 3; i++) ...[
          if (i > 0) const SizedBox(height: 14),
          TextFormField(
            controller: _transportCtrl(i),
            decoration: InputDecoration(
              labelText: '送迎場所${i + 1}',
              hintText: hints[i],
              prefixIcon: Icon(icons[i], size: 18),
            ),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 8),
          // お迎え先の呼び名（空でもよい）
          TextFormField(
            key: Key('customerLocLabel_$i'),
            controller: _labelCtrls[i],
            maxLength: 20,
            decoration: InputDecoration(
              labelText: '送迎場所${i + 1}の呼び名',
              hintText: const ['例: 自宅', '例: 五中', '例: 母職場'][i],
              prefixIcon: const Icon(Icons.label_outline, size: 18),
              counterText: '',
            ),
            onChanged: (_) => setState(() {}),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 6),
          _buildLocationCoordRow(i),
        ],
        const SizedBox(height: 14),
        _buildUsualPickup(),
        const SizedBox(height: 6),
        const Text(
          '※ 座標は送迎ルート最適化で使用します。未解決のままでも保存できます'
          '（送迎計画実行時に自動ジオコーディングされます）。',
          style: TextStyle(fontSize: 11, color: AppColors.onSurfaceVariant),
        ),
      ],
    );
  }

  /// ふだんのお迎え先（送迎場所 1〜3 のうち住所のある欄、または「お迎えなし」）。
  /// 計画では、前回の予定で選んだお迎え先が無いときにこの値が最初から選ばれる。
  Widget _buildUsualPickup() {
    String name(int i) {
      final l = _labelCtrls[i].text.trim();
      return l.isEmpty ? '送迎場所${i + 1}' : l;
    }

    final options = <(int?, String)>[
      (null, '未設定（送迎場所1）'),
      for (int i = 0; i < 3; i++)
        if (_transportCtrl(i).text.trim().isNotEmpty) (i, name(i)),
      (_usualNone, PickupChoice.noneLabel),
    ];
    // 住所を消した欄が選ばれていたら未設定として表示する
    final value =
        options.any((o) => o.$1 == _usualPickup) ? _usualPickup : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'ふだんのお迎え先',
          style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
        ),
        const SizedBox(height: 6),
        Wrap(
          key: const Key('customerUsualPickup'),
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (v, label) in options)
              SelectChip(
                key: Key('customerUsualPickup_${v ?? 'unset'}'),
                label: label,
                selected: value == v,
                onSelected: (_) => setState(() => _usualPickup = v),
              ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          '※ 計画では、前回の予定で選んだお迎え先が最初から選ばれます。'
          '前回が無いときにこの値を使います。',
          style: TextStyle(fontSize: 11, color: AppColors.onSurfaceVariant),
        ),
      ],
    );
  }

  /// 送迎場所 i の状態チップ + 操作ボタン行
  Widget _buildLocationCoordRow(int i) {
    final text = _transportCtrl(i).text.trim();
    if (!TransportLocationResolver.isResolvable(text)) {
      return const SizedBox.shrink();
    }
    final coord = _locCoord(i);
    final busy = _locBusy[i];
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TransportLocationStatusChip(status: _locStatus[i], coord: coord),
          if (coord != null)
            Text(
              '${coord.lat.toStringAsFixed(5)}, ${coord.lng.toStringAsFixed(5)}',
              style: const TextStyle(
                  fontSize: 10.5,
                  color: AppColors.onSurfaceVariant,
                  fontFamily: 'monospace'),
            ),
          _smallAction(
            icon: Icons.search,
            label: _locStatus[i] == Customer.locFailed ? 'リトライ' : '候補を取得',
            busy: busy,
            onTap: busy ? null : () => _fetchCandidates(i),
          ),
          // 最終手段: geocode 0 件・候補なしでも常に押下可能
          _smallAction(
            icon: Icons.add_location_alt_outlined,
            label: '地図から直接指定',
            onTap: busy ? null : () => _pickOnMap(i),
          ),
          _smallAction(
            icon: Icons.edit_location_alt_outlined,
            label: '地図で微調整',
            onTap: busy ? null : () => _adjustOnMap(i),
          ),
          if (coord != null || _locStatus[i] != Customer.locUnresolved)
            _smallAction(
              icon: Icons.clear,
              label: 'クリア',
              color: AppColors.onSurfaceVariant,
              onTap: busy ? null : () => _clearCoord(i),
            ),
        ],
      ),
    );
  }

  Widget _smallAction({
    required IconData icon,
    required String label,
    VoidCallback? onTap,
    bool busy = false,
    Color color = AppColors.primary,
  }) {
    return TextButton.icon(
      onPressed: onTap,
      style: TextButton.styleFrom(
        foregroundColor: color,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 11.5),
      ),
      icon: busy
          ? const SizedBox(
              width: 12, height: 12, child: AppSpinner(strokeWidth: 2))
          : Icon(icon, size: 14),
      label: Text(label),
    );
  }

  // ── セクション6: 備考 ─────────────────────────────────────────────────

  Widget _buildNotesInfo() {
    return TextFormField(
      controller: _notesCtrl,
      decoration: const InputDecoration(
        labelText: '備考',
        hintText: '例: アレルギー情報、特記事項など',
        alignLabelWithHint: true,
      ),
      maxLines: 3,
      textInputAction: TextInputAction.newline,
    );
  }

  // ── 数値入力ウィジェット ────────────────────────────────────────────

  Widget _buildNumberInput({
    required int value,
    required int min,
    required int max,
    required ValueChanged<int> onChanged,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: const Icon(Icons.remove_circle_outline),
          color: AppColors.primary,
          onPressed: value > min ? () => onChanged(value - 1) : null,
          iconSize: 24,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
        ),
        SizedBox(
          width: 40,
          child: Text(
            '$value',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: AppColors.onSurface,
            ),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          color: AppColors.primary,
          onPressed: value < max ? () => onChanged(value + 1) : null,
          iconSize: 24,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
        ),
      ],
    );
  }
}
