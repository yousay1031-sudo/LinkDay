import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/attendance_service.dart';
import '../services/monthly_usage_service.dart';
import '../services/customer_service.dart';
import '../services/settings_service.dart';
import '../services/support_plan_service.dart';
import '../services/day_confirmation_service.dart';
import '../services/next_day_service.dart';
import '../services/weekly_schedule_service.dart';
import '../data/day_ticker.dart';
import '../models/support_plan_alerts.dart';
import '../models/app_settings.dart';
import '../theme/app_theme.dart';
import 'attendance_screen.dart';
import 'grade_check_screen.dart';
import 'line_automation_screen.dart';
import '../services/line_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/weekly_submission_service.dart';
import 'pickup_confirm_screen.dart';
import 'weekly_approval_screen.dart';
import 'weekly_submission_screen.dart';
import 'daily_journal_screen.dart';
import 'next_day_booking_screen.dart';
import 'customer_management_screen.dart';
import 'settings_screen.dart';
import 'staff_management_screen.dart';
import 'support_plan_list_screen.dart';
import 'transport_screen.dart';
import 'weekly_schedule_screen.dart';
import '../widgets/motion/app_spinner.dart';
import '../widgets/motion/press_scale.dart';
import '../widgets/motion/staggered.dart';
import '../widgets/logout_flow.dart';

/// メニュー項目データクラス
class _MenuItem {
  final String title;
  final IconData icon;
  final Color color;
  final String route;

  const _MenuItem({
    required this.title,
    required this.icon,
    required this.color,
    required this.route,
  });
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  /// 上のバーに出す事業所名。設定の事業所名が空なら「事業所名 未設定」
  static String facilityLabel(AppSettings s) => s.facilityLabel;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _expiringCount = 0;
  int _attendanceUnprocessedCount = 0;

  /// Day 9: 支給超過見込みの児童（残が少ない順）
  List<MonthlyUsage> _overProjected = [];

  @override
  void initState() {
    super.initState();
    _loadCounts();
    CustomerService.instance.addListener(_onCustomersChanged);
    AttendanceService.instance.addListener(_onAttendanceChanged);
    SettingsService.instance.addListener(_onSettingsChanged);
    // 個別支援計画の知らせ（他の端末の保存・日付が変わったときも計算し直す）
    SupportPlanService.instance.addListener(_onSettingsChanged);
    DayTicker.instance.ensureStarted();
    DayTicker.instance.addListener(_onSettingsChanged);
    // 翌日予約選択の「未確認」（予定・確認の記録・日付が変わったら確かめ直す）
    WeeklyScheduleService.instance.addListener(_scheduleNextDayCheck);
    DayConfirmationService.instance.addListener(_scheduleNextDayCheck);
    DayTicker.instance.addListener(_scheduleNextDayCheck);
    CustomerService.instance.addListener(_scheduleNextDayCheck);
    _checkNextDay();
  }

  /// 翌日予約選択がまだ確認されていないか（対象の日に予定があり、確認の記録が無い）
  bool _nextDayUnconfirmed = false;
  Timer? _nextDayDebounce;

  void _scheduleNextDayCheck() {
    _nextDayDebounce?.cancel();
    _nextDayDebounce =
        Timer(const Duration(milliseconds: 300), () => _checkNextDay());
  }

  /// 対象の日は翌日予約選択と同じ決め方（予定の無い日は飛ばす）。ホームでは週を作らない
  Future<void> _checkNextDay() async {
    try {
      final d = await NextDayService.findTargetDate(DayTicker.instance.today,
          createWeeks: false);
      final has = await NextDayService.hasAnyEntry(d, createWeeks: false);
      await DayConfirmationService.instance.ensure(d);
      final un = has && DayConfirmationService.instance.get(d) == null;
      if (mounted && un != _nextDayUnconfirmed) {
        setState(() => _nextDayUnconfirmed = un);
      }
    } catch (e) {
      debugPrint('[HomeScreen] next day check failed: $e');
    }
  }

  /// 個別支援計画の更新時期の知らせ（在籍中の児童だけ。今日の日付で計算する）
  List<PlanAlert> get _planAlerts => PlanAlert.compute(
        activeCustomers: CustomerService.instance.getAllCustomers(),
        plansOf: SupportPlanService.instance.plansOf,
        today: DayTicker.instance.today,
      );

  void _openPlans(BuildContext context) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SupportPlanListScreen()),
    );
  }

  /// 設定が変わった（他の端末を含む）: 事業所名を開き直さずに更新する
  void _onSettingsChanged() {
    if (mounted) setState(() {});
  }

  /// 出席が変わった（他の端末を含む）: 未処理の件数を開き直さずに更新する
  void _onAttendanceChanged() {
    if (!mounted) return;
    setState(() {
      _attendanceUnprocessedCount =
          AttendanceService.instance.getUnprocessedCount(DateTime.now());
    });
  }

  Timer? _usageDebounce;

  @override
  void dispose() {
    CustomerService.instance.removeListener(_onCustomersChanged);
    AttendanceService.instance.removeListener(_onAttendanceChanged);
    SettingsService.instance.removeListener(_onSettingsChanged);
    SupportPlanService.instance.removeListener(_onSettingsChanged);
    DayTicker.instance.removeListener(_onSettingsChanged);
    WeeklyScheduleService.instance.removeListener(_scheduleNextDayCheck);
    DayConfirmationService.instance.removeListener(_scheduleNextDayCheck);
    DayTicker.instance.removeListener(_scheduleNextDayCheck);
    CustomerService.instance.removeListener(_scheduleNextDayCheck);
    _nextDayDebounce?.cancel();
    _usageDebounce?.cancel();
    super.dispose();
  }

  /// 顧客が変わった（他の端末を含む）: 期限警告・超過見込みの件数を開き直さずに更新する。
  /// ここからの再集計では利用日数の自動補正（書き込み）をしない。
  void _onCustomersChanged() {
    if (!mounted) return;
    setState(() {
      _expiringCount =
          CustomerService.instance.getExpiringCertCustomers().length;
    });
    _usageDebounce?.cancel();
    _usageDebounce = Timer(const Duration(milliseconds: 400), () {
      if (mounted) _loadOverProjected(reconcile: false);
    });
  }

  void _loadCounts() {
    final expiring = CustomerService.instance.getExpiringCertCustomers();
    final unprocessed =
        AttendanceService.instance.getUnprocessedCount(DateTime.now());
    debugPrint('[HomeScreen] _loadCounts: expiring=${expiring.length}, '
        'unprocessed=$unprocessed');
    if (!mounted) return;
    setState(() {
      _expiringCount = expiring.length;
      _attendanceUnprocessedCount = unprocessed;
    });
    // Day 9: 支給超過見込みは非同期集計（同じ _loadCounts 系列に乗せる）
    _loadOverProjected();
  }

  /// 支給超過見込みの児童を集計する（Day 9）
  Future<void> _loadOverProjected({bool reconcile = true}) async {
    final over = await MonthlyUsageService.instance
        .getOverProjected(DateTime.now(), reconcileCache: reconcile);
    debugPrint('[HomeScreen] _loadCounts: overProjected=${over.length}');
    if (!mounted) return;
    setState(() => _overProjected = over);
  }

  /// メニュー一覧
  static const List<_MenuItem> _menuItems = [
    _MenuItem(
      title: '顧客管理',
      icon: Icons.people,
      color: Color(0xFF1976D2),
      route: '/customers',
    ),
    _MenuItem(
      title: '週間利用計画',
      icon: Icons.calendar_view_week,
      color: Color(0xFF388E3C),
      route: '/weekly-plan',
    ),
    _MenuItem(
      title: '翌日予約選択',
      icon: Icons.event_available,
      color: Color(0xFF7B1FA2),
      route: '/next-day-booking',
    ),
    _MenuItem(
      title: '送迎計画',
      icon: Icons.directions_car,
      color: Color(0xFFF57C00),
      route: '/transport',
    ),
    _MenuItem(
      title: '出席管理',
      icon: Icons.check_circle,
      color: Color(0xFF00838F),
      route: '/attendance',
    ),
    _MenuItem(
      title: '業務日誌',
      icon: Icons.description,
      color: Color(0xFF5D4037),
      route: '/daily-journal',
    ),
    _MenuItem(
      title: '個別支援計画',
      icon: Icons.assignment,
      color: Color(0xFFC62828),
      route: '/support-plan',
    ),
    _MenuItem(
      title: '職員管理',
      icon: Icons.badge,
      color: Color(0xFF37474F),
      route: '/staff',
    ),
  ];

  /// 画面幅に応じたグリッド列数を返す
  int _getColumnCount(double width) {
    if (width >= 1280) return 4;
    if (width >= 900) return 3;
    if (width >= 600) return 2;
    return 1;
  }

  void _onMenuTapped(BuildContext context, _MenuItem item) {
    // 顧客管理
    if (item.route == '/customers') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const CustomerManagementScreen(),
        ),
      ).then((_) => _loadCounts());
      return;
    }
    // 出席管理
    if (item.route == '/attendance') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const AttendanceScreen(),
        ),
      ).then((_) => _loadCounts());
      return;
    }
    // 週間利用計画
    if (item.route == '/weekly-plan') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const WeeklyScheduleScreen(),
        ),
      ).then((_) => _loadCounts());
      return;
    }
    // 送迎計画
    if (item.route == '/transport') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => const TransportScreen(),
        ),
      ).then((_) => _loadCounts());
      return;
    }
    // 翌日予約選択（ステップ4）
    if (item.route == '/next-day-booking') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const NextDayBookingScreen()),
      );
      return;
    }
    // 業務日誌（ステップ3）
    if (item.route == '/daily-journal') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const DailyJournalScreen()),
      );
      return;
    }
    // 個別支援計画（ステップ3）
    if (item.route == '/support-plan') {
      _openPlans(context);
      return;
    }
    // 職員管理
    if (item.route == '/staff') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const StaffManagementScreen()),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Icon(item.icon, color: Colors.white, size: 20),
            const SizedBox(width: 12),
            Text(
              '「${item.title}」は準備中です',
              style: const TextStyle(fontSize: 14),
            ),
          ],
        ),
        backgroundColor: item.color,
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────
  // [開発専用] Service Worker キャッシュクリア
  // kDebugMode = true のビルド（flutter run / flutter build --debug）のみ表示。
  // --release ビルドでは完全に除去される。
  // ─────────────────────────────────────────────

  /// Web の Service Worker を全 unregister してページをリロードする
  void _onClearCache(BuildContext context) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.cleaning_services, color: AppColors.warning, size: 22),
            SizedBox(width: 8),
            Text('キャッシュクリア'),
          ],
        ),
        content: const Text(
          'Service Worker を unregister して\nページをリロードします。\n\n'
          '（開発者向け機能 / DEBUG ビルドのみ）',
          style: TextStyle(height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('キャンセル'),
          ),
          ElevatedButton.icon(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              // unawaited: Future は即時開始し、完了を待たない
              // （ダイアログを閉じてから非同期処理を走らせる）
              _executeCacheClear(context); // ignore: discarded_futures
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.warning,
            ),
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('クリア & リロード'),
          ),
        ],
      ),
    );
  }

  /// 実際のキャッシュクリア処理
  /// index.html の ?nocache=1 ハンドラと連携して SW を全 unregister する。
  /// Web 以外では SnackBar で案内するだけ。
  Future<void> _executeCacheClear(BuildContext context) async {
    if (!kIsWeb) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('キャッシュクリアは Web プラットフォームのみ対応しています'),
        ),
      );
      return;
    }

    // ?nocache=1 クエリ付き URL を構築
    // index.html 側で全 SW unregister → クリーンリロードを処理する
    final currentUri = Uri.base;
    final existingParams = Map<String, String>.from(currentUri.queryParameters)
      ..remove('nocache');
    final clearUri = currentUri.replace(
      queryParameters: {...existingParams, 'nocache': '1'},
    );
    debugPrint('[DevTool] キャッシュクリア → $clearUri');

    // SnackBar で通知
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: AppSpinner(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
              SizedBox(width: 12),
              Text('Service Worker をクリアしてリロードします...'),
            ],
          ),
          backgroundColor: AppColors.warning,
          duration: Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }

    // url_launcher で ?nocache=1 付き URL に遷移
    // Flutter Web では launchUrl が現在タブで同一オリジン URL を開く
    await Future.delayed(const Duration(seconds: 1));
    if (!context.mounted) return;

    try {
      final launched = await launchUrl(
        clearUri,
        mode: LaunchMode.platformDefault,
      );
      if (!launched && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '手動で以下の URL へ移動してください:\n${clearUri.toString()}',
              style: const TextStyle(fontSize: 12),
            ),
            backgroundColor: AppColors.secondary,
            duration: const Duration(seconds: 15),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('[DevTool] キャッシュクリアエラー: $e');
    }
  }

  void _onLogout(BuildContext context) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.logout, color: AppColors.error, size: 22),
            SizedBox(width: 8),
            Text('ログアウト'),
          ],
        ),
        content: const Text(
          'ログアウトしますか？\nログイン画面に戻ります。',
          style: TextStyle(height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('キャンセル'),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              // 未送信の記録を確認 → キャッシュ消去 → サインアウト（logout_flow.dart）。
              // 未送信が残っていれば警告してログアウトを止める。
              if (!context.mounted) return;
              await runLogout(context);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.error,
            ),
            child: const Text('ログアウト'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _buildAppBar(context, _expiringCount),
      body: SafeArea(
        child: _buildBody(context),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(BuildContext context, int expiringCount) {
    return AppBar(
      title: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Icon(
              Icons.child_care,
              color: Colors.white,
              size: 20,
            ),
          ),
          const SizedBox(width: 10),
          // 狭い幅で右の事業所名・アイコンと重ならないよう縮める
          const Flexible(
            child: Text('LinkDay', maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      actions: [
        // 事業所名（設定の事業所名。未設定なら「事業所名 未設定」）
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Center(
            child: ConstrainedBox(
              // 狭い幅では右のアイコンを押し出さないよう短く切る
              constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width < 600 ? 110 : 240),
              child: Text(
                HomeScreen.facilityLabel(
                    SettingsService.instance.getSettings()),
                key: const Key('homeFacilityName'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 13,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        // 受給者証期限アラートバッジ
        if (expiringCount > 0)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Stack(
              alignment: Alignment.topRight,
              children: [
                IconButton(
                  icon: const Icon(Icons.notifications_outlined),
                  tooltip: '受給者証期限アラート',
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const CustomerManagementScreen(),
                      ),
                    ).then((_) => _loadCounts());
                  },
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: const BoxDecoration(
                      color: AppColors.error,
                      shape: BoxShape.circle,
                    ),
                    child: Center(
                      child: Text(
                        expiringCount > 9 ? '9+' : '$expiringCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

        // 個別支援計画の更新時期の知らせ（受給者証の知らせと同じ作り）
        if (_planAlerts.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Stack(
              alignment: Alignment.topRight,
              children: [
                IconButton(
                  key: const Key('homePlanAlertButton'),
                  icon: const Icon(Icons.assignment_late_outlined),
                  tooltip: '個別支援計画の知らせ',
                  onPressed: () => _openPlans(context),
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  child: _countDot(_planAlerts.length,
                      strong: _planAlerts.any((a) => a.strong)),
                ),
              ],
            ),
          ),

        // 出席管理 未処理バッジ
        if (_attendanceUnprocessedCount > 0)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Stack(
              alignment: Alignment.topRight,
              children: [
                IconButton(
                  icon: const Icon(Icons.check_circle_outline),
                  tooltip: '出席未処理あり',
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const AttendanceScreen(),
                      ),
                    ).then((_) => _loadCounts());
                  },
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: const BoxDecoration(
                      color: Color(0xFF2E7D32),
                      shape: BoxShape.circle,
                    ),
                    child: Center(
                      child: Text(
                        _attendanceUnprocessedCount > 9
                            ? '9+'
                            : '$_attendanceUnprocessedCount',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

        // ── [DEBUG ONLY] キャッシュクリアボタン ──────────────────────
        // kDebugMode == true のビルドのみ表示
        // flutter build web --release では tree-shaking により完全除去される
        if (kDebugMode)
          IconButton(
            icon: const Icon(Icons.cleaning_services_outlined),
            tooltip: '[DEV] キャッシュクリア',
            onPressed: () => _onClearCache(context),
          ),

        // 設定アイコン
        IconButton(
          icon: const Icon(Icons.settings_outlined),
          tooltip: '設定',
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const SettingsScreen(),
              ),
            ).then((_) => _loadCounts());
          },
        ),
        IconButton(
          icon: const Icon(Icons.logout),
          tooltip: 'ログアウト',
          onPressed: () => _onLogout(context),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _buildBody(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columnCount = _getColumnCount(constraints.maxWidth);
        final padding = constraints.maxWidth >= 900 ? 24.0 : 16.0;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ヘッダーエリア
            _buildHeader(context),

            // Day 9: 支給超過見込みサマリー
            if (_overProjected.isNotEmpty)
              _buildOverProjectedCard(context, padding),

            // 段2 の 3: 4 月の進級（0 名のときは出さない）
            _buildGradeChecks(context, padding),

            // 段3-0: LINE の月の通数が上限に近い・止めた（そのときだけ出す）
            ListenableBuilder(
              listenable: LineService.instance,
              builder: (context, _) => _buildLineQuota(context, padding),
            ),

            // 段3-C: 当日の確認（電話待ち・当日の中止の人数）。使う設定か、記録があるときだけ出す
            ListenableBuilder(
              listenable: Listenable.merge(
                  [PickupConfirmService.instance, LineService.instance]),
              builder: (context, _) => _buildPickupConfirm(context, padding),
            ),

            // 段3-A: 週の入力の未提出（最後の再送のあと・期日のあとも未提出のとき。LINE では職員に送らない）
            ListenableBuilder(
              listenable: Listenable.merge([
                WeeklySubmissionService.instance,
                LineService.instance,
                CustomerService.instance,
              ]),
              builder: (context, _) => _buildWeeklyUnsubmitted(context, padding),
            ),

            // 段3-B: 週の申請の承認待ち（いるときだけ）
            ListenableBuilder(
              listenable: Listenable.merge([
                WeeklySubmissionService.instance,
                LineService.instance,
                CustomerService.instance,
              ]),
              builder: (context, _) => _buildWeeklyPendingApproval(context, padding),
            ),

            // グリッドメニュー
            // 入場スタガーは画面を開いた最初の 1 回だけ（StaggerScope の窓）。
            // 画面幅の変更・バッジ更新などの再ビルドでは再生しない
            Expanded(
              child: StaggerScope(
                child: GridView.builder(
                  padding: EdgeInsets.all(padding),
                  // 縦の長さは中身に合わせた固定値（幅に比例させると広い画面・狭い画面で
                  // 空白が大きくなるため）。1 列: アイコン 56 + 上下 12。複数列: アイコン 64 +
                  // 文字 + 上下 16。どちらも押す場所は 48 以上。
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columnCount,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    mainAxisExtent: columnCount == 1 ? 80 : 132,
                  ),
                  itemCount: _menuItems.length,
                  itemBuilder: (context, index) {
                    return StaggeredItem(
                      index: index,
                      total: _menuItems.length,
                      child: _buildMenuCard(
                          context, _menuItems[index], columnCount),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// LINE の月の通数（段3-0）。上限の 9 割を超えた・上限で止めたときだけ出す
  Widget _buildLineQuota(BuildContext context, double padding) {
    final u = LineService.instance.usage;
    if (u == null || !u.needsAttention) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      // 狭い幅でも切れないよう、折り返せる帯にする（押せる高さは 48 以上）
      child: Material(
        color: AppColors.error.withValues(alpha: 0.08),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: AppColors.error.withValues(alpha: 0.45)),
        ),
        child: InkWell(
          key: const Key('homeLineQuota'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => Navigator.push(context,
              MaterialPageRoute<void>(builder: (_) => const LineAutomationScreen())),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                const Icon(Icons.warning_amber_rounded, size: 18, color: AppColors.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    u.stopped
                        ? 'LINE の月の上限に達したため送っていません（${u.count}/${u.limit}通）'
                        : 'LINE の月の通数が上限に近づいています（${u.count}/${u.limit}通）',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                const Icon(Icons.chevron_right, color: AppColors.error),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// 週の申請（段3-B）: 「承認待ち N名」。押すと承認の画面。0 名なら出さない
  Widget _buildWeeklyPendingApproval(BuildContext context, double padding) {
    final svc = WeeklySubmissionService.instance;
    final n = svc.weekKey == svc.targetWeekKey ? svc.pendingApprovalCount : 0;
    if (n == 0) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      child: Material(
        color: AppColors.info.withValues(alpha: 0.06),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: AppColors.info.withValues(alpha: 0.4)),
        ),
        child: InkWell(
          key: const Key('homeWeeklyPendingApproval'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => Navigator.push(context,
              MaterialPageRoute<void>(builder: (_) => const WeeklyApprovalScreen())),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                const Icon(Icons.fact_check_outlined, size: 18, color: AppColors.info),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('来週の予定の申請 承認待ち $n名',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                const Icon(Icons.chevron_right, color: AppColors.info),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// 週の入力（段3-A）: 「来週の予定 未提出 N名」。押すと週の提出状況。0 名・出す時期でなければ出さない
  Widget _buildWeeklyUnsubmitted(BuildContext context, double padding) {
    final n = WeeklySubmissionService.instance.homeUnsubmittedCount;
    if (n == 0) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      child: Material(
        color: AppColors.error.withValues(alpha: 0.06),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: AppColors.error.withValues(alpha: 0.4)),
        ),
        child: InkWell(
          key: const Key('homeWeeklyUnsubmitted'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => Navigator.push(context,
              MaterialPageRoute<void>(builder: (_) => const WeeklySubmissionScreen())),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                const Icon(Icons.date_range_outlined, size: 18, color: AppColors.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('来週の予定 未提出 $n名',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                const Icon(Icons.chevron_right, color: AppColors.error),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// 当日の確認（段3-C）: 「電話待ち N名」「当日の中止 N名」。押すと当日の確認の一覧
  Widget _buildPickupConfirm(BuildContext context, double padding) {
    final svc = PickupConfirmService.instance;
    final wait = svc.phoneWaitCount;
    final cancelled = svc.cancelledCount;
    if (!svc.enabled && wait == 0 && cancelled == 0) return const SizedBox.shrink();
    final alert = wait > 0 || cancelled > 0;
    final color = alert ? AppColors.error : AppColors.info;
    Widget mark(String keyName, String text, bool on) => Container(
          key: Key(keyName),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: on ? AppColors.error.withValues(alpha: 0.12) : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
                color: (on ? AppColors.error : AppColors.onSurfaceVariant)
                    .withValues(alpha: 0.5)),
          ),
          child: Text(text,
              style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: on ? AppColors.error : AppColors.onSurfaceVariant)),
        );
    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      child: Material(
        color: color.withValues(alpha: 0.06),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: color.withValues(alpha: 0.4)),
        ),
        child: InkWell(
          key: const Key('homePickupConfirm'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => Navigator.push(context,
              MaterialPageRoute<void>(builder: (_) => const PickupConfirmScreen())),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                Icon(Icons.fact_check_outlined, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Text('当日の確認', style: TextStyle(fontWeight: FontWeight.w700)),
                      mark('homePhoneWait', '電話待ち $wait名', wait > 0),
                      mark('homeDayCancel', '当日の中止 $cancelled名', cancelled > 0),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, color: color),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// 4 月の進級で確かめる児童（学校の確認が必要・卒業の学年）。0 名のときは何も出さない
  Widget _buildGradeChecks(BuildContext context, double padding) {
    final check = GradeCheckScreen.schoolCheck().length;
    final grads = GradeCheckScreen.graduates().length;
    if (check == 0 && grads == 0) return const SizedBox.shrink();
    void open() => Navigator.push(
        context, MaterialPageRoute<void>(builder: (_) => const GradeCheckScreen()));
    Widget chip(Key key, String text) => ActionChip(
          key: key,
          materialTapTargetSize: MaterialTapTargetSize.padded,
          visualDensity: VisualDensity.standard,
          avatar: const Icon(Icons.school_outlined, size: 18, color: AppColors.primaryDark),
          label: Text(text, style: const TextStyle(fontWeight: FontWeight.w700)),
          backgroundColor: AppColors.warning.withValues(alpha: 0.12),
          side: BorderSide(color: AppColors.warning.withValues(alpha: 0.5)),
          onPressed: open,
        );
    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      child: Wrap(spacing: 8, runSpacing: 4, children: [
        if (check > 0) chip(const Key('homeSchoolCheck'), '学校の確認が必要 $check名'),
        if (grads > 0) chip(const Key('homeGraduates'), '卒業の学年 $grads名'),
      ]),
    );
  }

  /// Day 9: 支給超過見込みサマリーカード（タップで顧客一覧へ）
  Widget _buildOverProjectedCard(BuildContext context, double padding) {
    final count = _overProjected.length;
    final names = _overProjected.take(3).map((u) => u.customerName).join('、');
    final more = count > 3 ? ' ほか${count - 3}名' : '';

    return Padding(
      padding: EdgeInsets.fromLTRB(padding, 0, padding, 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const CustomerManagementScreen()),
          ).then((_) => _loadCounts());
        },
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.error.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.error.withValues(alpha: 0.35)),
          ),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: AppColors.error.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.warning_amber_rounded,
                    color: AppColors.error, size: 21),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text('支給超過見込み $count 名',
                            style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: AppColors.error)),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$names$more',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 11.5, color: AppColors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 2),
                    const Text(
                      '今月の支給日数を超過する見込みです。超過分は利用者負担となる可能性があります',
                      style: TextStyle(fontSize: 10.5, color: AppColors.error),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right,
                  color: AppColors.onSurfaceVariant, size: 20),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final now = DateTime.now();
    final weekdays = ['月', '火', '水', '木', '金', '土', '日'];
    final weekday = weekdays[now.weekday - 1];
    final summary = AttendanceService.instance.getTodaySummary(now);
    final todayCount = summary.presentCount + summary.departedCount;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          // 今日の日付
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${now.year}年${now.month}月${now.day}日（$weekday）',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.onSurface,
                ),
              ),
              const Text(
                'ダッシュボード',
                style: TextStyle(
                  fontSize: 12,
                  color: AppColors.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const Spacer(),
          // 本日の利用（入室済み・退室済み）。
          // 「送迎待ち」は送迎の記録に済み／未済みが無く実際の値を出せないため外した
          _buildQuickStat(
            icon: Icons.people,
            label: '本日利用',
            value: '$todayCount名',
            color: AppColors.secondary,
          ),
        ],
      ),
    );
  }

  Widget _buildQuickStat({
    required IconData icon,
    required String label,
    required String value,
    required Color color,
  }) {
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, color: color, size: 16),
        ),
        const SizedBox(width: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: const TextStyle(
                fontSize: 10,
                color: AppColors.onSurfaceVariant,
              ),
            ),
            Text(
              value,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildMenuCard(
    BuildContext context,
    _MenuItem item,
    int columnCount,
  ) {
    // 押下で 0.98 に縮む（transform のみ）。InkWell のタップ・ホバー・
    // キーボード（Tab でフォーカス → Enter/Space）はそのまま InkWell が処理する
    final planCount =
        item.route == '/support-plan' ? _planAlerts.length : 0;
    final card = PressableScale(
      child: Card(
        elevation: 2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius),
        ),
        child: InkWell(
          key: ValueKey('homeMenu_${item.route}'),
          onTap: () => _onMenuTapped(context, item),
          borderRadius: BorderRadius.circular(AppTheme.cardBorderRadius),
          splashColor: item.color.withValues(alpha: 0.1),
          highlightColor: item.color.withValues(alpha: 0.05),
          child: Padding(
            padding: columnCount == 1
                ? const EdgeInsets.symmetric(horizontal: 20, vertical: 12)
                : const EdgeInsets.all(16),
            child: columnCount == 1
                ? _buildCardContentHorizontal(item)
                : _buildCardContentVertical(item),
          ),
        ),
      ),
    );
    // 翌日予約選択のタイルに「未確認」の印（確認すると消える。予定が無い日は出さない）
    if (item.route == '/next-day-booking' && _nextDayUnconfirmed) {
      return Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(child: card),
          Positioned(
            top: 6,
            right: 6,
            child: Semantics(
              label: '翌日予約選択 未確認',
              child: Container(
                key: const Key('homeNextDayBadge'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.warning,
                  borderRadius: BorderRadius.circular(11),
                ),
                child: const Text('未確認',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold)),
              ),
            ),
          ),
        ],
      );
    }
    if (planCount == 0) return card;
    // 個別支援計画のタイルに知らせの件数の印（過ぎた期限があれば強い色）
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(child: card),
        Positioned(
          top: 6,
          right: 6,
          child: Semantics(
            label: '個別支援計画の知らせ $planCount件',
            child: _countDot(planCount,
                strong: _planAlerts.any((a) => a.strong),
                size: 22,
                key: const Key('homePlanBadge')),
          ),
        ),
      ],
    );
  }

  /// 件数の印
  Widget _countDot(int n, {required bool strong, double size = 16, Key? key}) {
    return Container(
      key: key,
      constraints: BoxConstraints(minWidth: size, minHeight: size),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: strong ? AppColors.error : AppColors.warning,
        borderRadius: BorderRadius.circular(size / 2),
      ),
      child: Center(
        widthFactor: 1,
        child: Text(
          n > 99 ? '99+' : '$n',
          style: TextStyle(
            color: Colors.white,
            fontSize: size > 16 ? 12 : 9,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }

  Widget _buildCardContentVertical(_MenuItem item) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        // アイコン背景
        Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(
            color: item.color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Icon(
            item.icon,
            size: 36,
            color: item.color,
          ),
        ),
        const SizedBox(height: 12),
        // タイトル
        Text(
          item.title,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: AppColors.onSurface,
            height: 1.3,
          ),
        ),
      ],
    );
  }

  Widget _buildCardContentHorizontal(_MenuItem item) {
    return Row(
      children: [
        // アイコン
        Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: item.color.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(
            item.icon,
            size: 32,
            color: item.color,
          ),
        ),
        const SizedBox(width: 16),
        // タイトル
        Expanded(
          child: Text(
            item.title,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: AppColors.onSurface,
            ),
          ),
        ),
        // 矢印
        Icon(
          Icons.chevron_right,
          color: AppColors.onSurfaceVariant.withValues(alpha: 0.5),
        ),
      ],
    );
  }
}
