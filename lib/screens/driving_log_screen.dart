import 'dart:async';

// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../data/staff_session.dart';
import '../models/driving_log.dart';
import '../models/transport_plan.dart';
import '../services/attendance_service.dart';
import '../services/customer_service.dart';
import '../services/driving_log_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/settings_service.dart';
import '../services/transport_plan_service.dart';
import '../services/weekly_schedule_service.dart';
import '../theme/app_theme.dart';
import '../widgets/motion/success_feedback.dart';
import 'driving_log_month_screen.dart';
import 'driving_log_widgets.dart';

/// 運転日誌（2026-12-13 段1）: 今日の運行の一覧。
///
/// - 送迎計画のルート（お迎え。お送りは「帰りのお送りも行う」のときだけ）を、予定の時刻の順にカードで並べる。
/// - 「出発」で時刻と運転した人（押した担当者）。「帰社」でメーターの数字と乗った児童を確かめて保存。
/// - 「送りに出る」: 計画に無い運行を始める（車・種類・乗せる児童を選んで出発）。
///   ルートを組まずに出たお迎えも、ここから記録する。
/// - まだ送れていない記録には「未送信」の印（電波が戻ると自動で送る）。
class DrivingLogScreen extends StatefulWidget {
  const DrivingLogScreen({super.key, this.initialDate, this.focusId});

  /// 開く日（省略時は今日）
  final DateTime? initialDate;

  /// 送迎計画のルートのカードから開いたとき、そのルートの運行（目印を付けて見える位置へ）
  final String? focusId;

  @override
  State<DrivingLogScreen> createState() => _DrivingLogScreenState();
}

/// 一覧の 1 枚（計画のルートか、保存してある運行）
class _Card {
  _Card(this.log, {this.route});
  final DrivingLog log;
  final TransportVehicleRoute? route;
  bool exists = false;

  /// 並べる時刻（出発した運行は出発の時刻、まだの運行は予定の時刻）
  String get sortKey {
    final d = log.departedAt;
    if (d != null) return DrivingLog.hm(d);
    final r = route;
    if (r != null) {
      final t = r.departureTime ??
          (r.stops.isEmpty ? null : (r.stops.first.pickupTime ?? r.stops.first.scheduledTime));
      if (t != null && t.isNotEmpty) return t.padLeft(5, '0');
    }
    return '99:99';
  }
}

class _DrivingLogScreenState extends State<DrivingLogScreen> {
  final _svc = DrivingLogService.instance;
  late final DateTime _date;
  late final String _key;
  StreamSubscription<List<DrivingLog>>? _sub;
  StreamSubscription<Map<int, VehicleOdometer>>? _odoSub;
  Map<String, DrivingLog> _logs = {};
  Map<int, VehicleOdometer> _odo = {};
  bool _loaded = false;
  final _focusKey = GlobalKey();
  bool _focused = false;
  final Set<String> _busy = {};

  @override
  void initState() {
    super.initState();
    final d = widget.initialDate ?? _svc.now();
    _date = DateTime(d.year, d.month, d.day);
    _key = DrivingLogService.dateKeyOf(_date);
    for (final l in _listenables) {
      l.addListener(_changed);
    }
    unawaited(TransportPlanService.instance.ensureDate(_key));
    unawaited(AttendanceService.instance.ensureDate(_date));
    unawaited(WeeklyScheduleService.instance.ensurePickupHistory(_date));
    _sub = _svc.watchDay(_key).listen((list) {
      if (!mounted) return;
      setState(() {
        _logs = {for (final l in list) l.id: l};
        _loaded = true;
      });
      _scrollToFocus();
    }, onError: (Object e) {
      if (mounted) setState(() => _loaded = true);
    });
    _odoSub = _svc.watchOdometers().listen((m) {
      if (mounted) setState(() => _odo = m);
    }, onError: (Object e) {});
  }

  List<Listenable> get _listenables => [
        TransportPlanService.instance,
        SettingsService.instance,
        AttendanceService.instance,
        WeeklyScheduleService.instance,
        PickupConfirmService.instance,
        CustomerService.instance,
      ];

  @override
  void dispose() {
    _sub?.cancel();
    _odoSub?.cancel();
    for (final l in _listenables) {
      l.removeListener(_changed);
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _scrollToFocus() {
    if (_focused || widget.focusId == null) return;
    _focused = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = _focusKey.currentContext;
      if (c != null) {
        Scrollable.ensureVisible(c,
            duration: const Duration(milliseconds: 250), alignment: 0.1);
      }
    });
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  // ── 並べるもの ──────────────────────────────────────────

  String _vehicleName(int i, String fallback) {
    final s = SettingsService.instance.getSettings();
    return i < s.vehicleNames.length && s.vehicleNames[i].trim().isNotEmpty
        ? s.vehicleNames[i].trim()
        : fallback;
  }

  List<_Card> get _cards {
    final dropoff = SettingsService.instance.getSettings().dropoffEnabled;
    final out = <_Card>[];
    final ids = <String>{};
    for (final r in TransportPlanService.instance.getRoutesByDate(_key)) {
      if (r.transportType == TransportType.dropoff && !dropoff) continue;
      final base = DrivingLogService.planLogOf(r,
          vehicleName: _vehicleName(r.vehicleIndex, r.vehicleName));
      final saved = _logs[base.id];
      // まだ出発していない運行は、今のルートの児童を計画として出す
      final log = saved == null
          ? base
          : (saved.departedAt == null ? saved.copyWith(planned: base.planned) : saved);
      out.add(_Card(log, route: r)..exists = saved != null);
      ids.add(base.id);
    }
    for (final l in _logs.values) {
      if (ids.contains(l.id)) continue;
      // ルートを消した日の、出発していない運行は出さない
      if (!l.isManual && l.departedAt == null) continue;
      out.add(_Card(l)..exists = true);
    }
    out.sort((a, b) {
      final t = a.sortKey.compareTo(b.sortKey);
      if (t != 0) return t;
      final k = a.log.kind.index.compareTo(b.log.kind.index);
      if (k != 0) return k;
      return a.log.vehicleIndex.compareTo(b.log.vehicleIndex);
    });
    return out;
  }

  // ── 操作 ────────────────────────────────────────────────

  Future<void> _run(String id, Future<void> Function() body) async {
    if (_busy.contains(id)) return;
    setState(() => _busy.add(id));
    try {
      await body();
    } on StaffNotSelectedException {
      _snack('担当者を選ぶと記録できます');
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<void> _depart(_Card c) => _run(c.log.id, () async {
        final next = await _svc.depart(c.log, exists: c.exists);
        if (mounted) {
          setState(() => _logs[next.id] = next);
          showSuccessSnack(context, '${c.log.title}：出発 ${DrivingLog.hm(next.departedAt)}');
        }
      });

  Future<void> _undo(_Card c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('出発を取り消しますか'),
        content: Text(c.log.isManual
            ? '押し間違いのときに使います。この運行に取り消しの印を付けます（記録は残ります）。'
            : '押し間違いのときに使います。出発前に戻します（直しの記録が残ります）。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('やめる')),
          TextButton(
              key: const Key('driveUndoOk'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('取り消す')),
        ],
      ),
    );
    if (ok != true) return;
    await _run(c.log.id, () async {
      final next = await _svc.undoDepart(c.log);
      if (next != null && mounted) setState(() => _logs[next.id] = next);
    });
  }

  Future<void> _return(_Card c) async {
    // 計画の児童: 帰社を押した時点のルート（組み直していれば新しい児童）。手で始めた運行は選んだ児童
    final planned = c.route != null ? DrivingLogService.plannedOf(c.route!) : c.log.planned;
    final log = c.log.copyWith(planned: planned);
    final res = await Navigator.of(context).push<DrivingLog>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => DrivingReturnPage(
        log: log,
        prev: _odo[log.vehicleIndex]?.odometer,
        draft: DrivingDayInfo(_date).draft(planned, log.kind),
      ),
    ));
    if (res != null && mounted) {
      setState(() => _logs[res.id] = res);
      showSuccessSnack(context, '${log.title}：帰社 ${DrivingLog.hm(res.returnedAt)}');
    }
  }

  Future<void> _edit(_Card c) async {
    final res = await showDialog<DrivingLog>(
      context: context,
      builder: (_) =>
          DrivingLogEditDialog(log: c.log, odometer: _odo[c.log.vehicleIndex]),
    );
    if (res != null && mounted) setState(() => _logs[res.id] = res);
  }

  Future<void> _startManual() async {
    final res = await Navigator.of(context).push<DrivingLog>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => DrivingStartPage(date: _date),
    ));
    if (res != null && mounted) {
      setState(() => _logs[res.id] = res);
      showSuccessSnack(context, '${res.title}：出発 ${DrivingLog.hm(res.departedAt)}');
    }
  }

  // ── 画面 ────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final cards = _cards;
    final pending = _logs.values.any((l) => l.pending);
    return Scaffold(
      appBar: AppBar(
        title: const Text('運転日誌'),
        actions: [
          TextButton.icon(
            key: const Key('driveOpenMonth'),
            style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => DrivingLogMonthScreen(initialMonth: _date))),
            icon: const Icon(Icons.table_chart_outlined),
            label: const Text('月の一覧'),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
              children: [
                Text('${_date.year}年${_date.month}月${_date.day}日（${drivingDateLabel(_date).split('（').last}の運行',
                    key: const Key('driveDateLabel'),
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                if (pending) _pendingBanner(),
                FilledButton.tonalIcon(
                  key: const Key('driveStartManual'),
                  style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(56),
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8)),
                  onPressed: _startManual,
                  icon: const Icon(Icons.directions_car_filled_outlined),
                  label: const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('送りに出る', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                      Text('計画に無い運行（ルートを組まずに出たお迎えも、ここから）',
                          style: TextStyle(fontSize: 12)),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (cards.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text('この日の送迎計画のルートはありません。\n'
                        '出るときは、上の「送りに出る」から記録できます。',
                        key: Key('driveEmpty'),
                        style: TextStyle(color: AppColors.onSurfaceVariant)),
                  ),
                for (final c in cards) _card(c),
              ],
            ),
    );
  }

  Widget _pendingBanner() => Container(
        key: const Key('drivePendingBanner'),
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.warning.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.warning),
        ),
        child: const Text(
          'まだ送れていない記録があります（「未送信」の印）。電波が戻ると自動で送ります。'
          '送れるまで、この端末のブラウザのデータを消したり、ログアウトしたりしないでください（記録が失われます）。',
          style: TextStyle(fontSize: 13),
        ),
      );

  Widget _card(_Card c) {
    final log = c.log;
    final id = log.id;
    final focus = widget.focusId == id;
    final busy = _busy.contains(id);
    final state = log.state;
    final riders = state == DrivingState.returned ? log.riders : log.planned;
    final km = log.km;
    final rows = <(String, String)>[
      if (log.driverName.isNotEmpty) ('運転', log.driverName),
      if (log.departedAt != null) ('出発', DrivingLog.hm(log.departedAt)),
      if (log.returnedAt != null) ('帰社', DrivingLog.hm(log.returnedAt)),
      if (log.odometer != null)
        ('メーター', '${DrivingLog.num3(log.odometer)}${km == null ? '' : '（$km km）'}'),
    ];
    return Card(
      key: focus ? _focusKey : null,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
            color: focus ? AppColors.primary : AppColors.divider, width: focus ? 2 : 1),
      ),
      child: Padding(
        key: Key('driveCard_$id'),
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(log.title,
                    style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: state == DrivingState.voided
                            ? AppColors.onSurfaceVariant
                            : AppColors.onSurface,
                        decoration: state == DrivingState.voided
                            ? TextDecoration.lineThrough
                            : null)),
                drivingStateChip(log, key: Key('driveState_$id')),
                if (log.isManual) drivingTag('計画に無い運行', AppColors.secondary),
                if (log.differsFromPlan)
                  drivingTag('計画と違う', AppColors.warning, key: Key('driveDiff_$id')),
                if (log.pending)
                  drivingTag('未送信', AppColors.error, key: Key('drivePending_$id')),
              ],
            ),
            if (rows.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final (k, v) in rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text('$k　$v', style: const TextStyle(fontSize: 15)),
                ),
            ],
            const SizedBox(height: 6),
            Text(
              riders.isEmpty
                  ? '（児童なし）'
                  : '${state == DrivingState.returned ? '乗った児童' : '乗る予定'}'
                      '（${riders.length}人）: ${riders.map((r) => r.name).join('、')}',
              key: Key('driveRiders_$id'),
              style: const TextStyle(fontSize: 14, color: AppColors.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            ..._actions(c, busy),
          ],
        ),
      ),
    );
  }

  List<Widget> _actions(_Card c, bool busy) {
    final id = c.log.id;
    final big = FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(52),
        textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700));
    switch (c.log.state) {
      case DrivingState.notStarted:
        return [
          FilledButton.icon(
            key: Key('driveDepart_$id'),
            style: big,
            onPressed: busy ? null : () => _depart(c),
            icon: const Icon(Icons.play_arrow),
            label: const Text('出発'),
          ),
        ];
      case DrivingState.running:
        return [
          FilledButton.icon(
            key: Key('driveReturn_$id'),
            style: big.copyWith(
                backgroundColor: const WidgetStatePropertyAll(AppColors.success)),
            onPressed: busy ? null : () => _return(c),
            icon: const Icon(Icons.home_outlined),
            label: const Text('帰社'),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: Key('driveUndo_$id'),
              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
              onPressed: busy ? null : () => _undo(c),
              child: const Text('出発を取り消す'),
            ),
          ),
        ];
      case DrivingState.returned:
      case DrivingState.voided:
        return [
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              key: Key('driveEdit_$id'),
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
              onPressed: busy ? null : () => _edit(c),
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('直す'),
            ),
          ),
        ];
    }
  }
}

/// 帰社の画面: メーターの数字（前回の数字を大きく出す）と、乗った児童の確かめ
class DrivingReturnPage extends StatefulWidget {
  const DrivingReturnPage(
      {super.key, required this.log, required this.prev, required this.draft});

  final DrivingLog log;

  /// その車の前回の数字（無ければ最初の 1 回として入れてもらう）
  final int? prev;
  final List<RiderDraft> draft;

  @override
  State<DrivingReturnPage> createState() => _DrivingReturnPageState();
}

class _DrivingReturnPageState extends State<DrivingReturnPage> {
  final _odo = TextEditingController();
  final _first = TextEditingController();
  final _note = TextEditingController();
  late List<LogRider> _riders = [
    for (final d in widget.draft)
      if (d.checked) d.rider
  ];
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _note.text = widget.log.note;
  }

  @override
  void dispose() {
    _odo.dispose();
    _first.dispose();
    _note.dispose();
    super.dispose();
  }

  int? get _prev => widget.prev ?? int.tryParse(_first.text.trim());

  Future<void> _save() async {
    final v = int.tryParse(_odo.text.trim());
    if (widget.prev == null && int.tryParse(_first.text.trim()) == null) {
      setState(() => _error = '最初の 1 回は、出発のときのメーターの数字も入れてください');
      return;
    }
    if (v == null) {
      setState(() => _error = '帰社のときのメーターの数字を入れてください');
      return;
    }
    if (_riders.length > DrivingLog.maxRiders) {
      setState(() => _error = '乗った児童は ${DrivingLog.maxRiders} 人までです');
      return;
    }
    setState(() => _error = null);
    if (!await confirmOdometer(context, prev: _prev, value: v)) return;
    setState(() => _saving = true);
    try {
      final note = _note.text.trim();
      final next = await DrivingLogService.instance.finish(
        widget.log,
        odometer: v,
        prevOdometer: _prev,
        riders: _riders,
        note: note.length > DrivingLog.maxNote ? note.substring(0, DrivingLog.maxNote) : note,
      );
      if (mounted) Navigator.of(context).pop(next);
    } on StaffNotSelectedException {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '担当者を選ぶと記録できます';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final log = widget.log;
    final v = int.tryParse(_odo.text.trim());
    final p = _prev;
    final km = (v != null && p != null) ? v - p : null;
    return Scaffold(
      appBar: AppBar(title: Text('帰社　${log.title}')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          if (widget.prev != null)
            Container(
              key: const Key('drivePrevOdometer'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('この車の前回のメーター',
                      style: TextStyle(color: AppColors.onSurfaceVariant)),
                  Text('${DrivingLog.num3(widget.prev)} km',
                      style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
                ],
              ),
            )
          else ...[
            const Text(
              'この車のメーターの記録はまだありません。最初の 1 回だけ、出発のときのメーターの数字も入れてください。',
              key: Key('driveFirstHint'),
            ),
            const SizedBox(height: 8),
            OdometerField(
              key: const Key('driveFirstOdometer'),
              controller: _first,
              label: '出発のときのメーター',
              onChanged: (_) => setState(() {}),
            ),
          ],
          const SizedBox(height: 16),
          OdometerField(
            key: const Key('driveOdometer'),
            controller: _odo,
            label: '帰社のときのメーター',
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 4),
          Text(
            km == null ? '走ったキロ数: ー' : '走ったキロ数: ${DrivingLog.num3(km)} km',
            key: const Key('driveKm'),
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: km != null && km < 0 ? AppColors.error : AppColors.onSurface),
          ),
          const SizedBox(height: 20),
          Text('乗った児童（${_riders.length}人）',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const Text('チェックの付いた児童を「乗った」として残します。乗らなかった児童はチェックを外してください。',
              style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
          RiderChecklist(
            keyPrefix: 'driveRider',
            entries: [
              for (final d in widget.draft)
                (rider: d.rider, checked: d.checked, note: d.off?.label),
            ],
            onChanged: (v) => setState(() => _riders = v),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('driveNote'),
            controller: _note,
            maxLength: DrivingLog.maxNote,
            decoration: const InputDecoration(labelText: '備考（なくてもかまいません）'),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(_error!,
                  key: const Key('driveReturnError'),
                  style: const TextStyle(color: AppColors.error)),
            ),
          FilledButton(
            key: const Key('driveReturnSave'),
            style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
                textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            onPressed: _saving ? null : _save,
            child: const Text('帰社を保存'),
          ),
        ],
      ),
    );
  }
}

/// 計画に無い運行を始める画面（車・種類・乗せる児童を選んで出発）
class DrivingStartPage extends StatefulWidget {
  const DrivingStartPage({super.key, required this.date});
  final DateTime date;

  @override
  State<DrivingStartPage> createState() => _DrivingStartPageState();
}

class _DrivingStartPageState extends State<DrivingStartPage> {
  DrivingKind _kind = DrivingKind.dropoff;
  int? _vehicle;
  List<LogRider> _riders = [];
  String? _error;
  bool _saving = false;
  late final List<({LogRider rider, String group})> _candidates =
      DrivingDayInfo(widget.date).candidates();

  @override
  void initState() {
    super.initState();
    if (SettingsService.instance.getSettings().vehicleCount == 1) _vehicle = 0;
  }

  Future<void> _start() async {
    final v = _vehicle;
    if (v == null) {
      setState(() => _error = '車を選んでください');
      return;
    }
    if (_riders.length > DrivingLog.maxRiders) {
      setState(() => _error = '乗せる児童は ${DrivingLog.maxRiders} 人までです');
      return;
    }
    setState(() {
      _error = null;
      _saving = true;
    });
    final s = SettingsService.instance.getSettings();
    try {
      final log = await DrivingLogService.instance.startManual(
        dateKey: DrivingLogService.dateKeyOf(widget.date),
        kind: _kind,
        vehicleIndex: v,
        vehicleName: v < s.vehicleNames.length ? s.vehicleNames[v] : '車両${v + 1}',
        riders: _riders,
      );
      if (mounted) Navigator.of(context).pop(log);
    } on StaffNotSelectedException {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '担当者を選ぶと記録できます';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('計画に無い運行を始める')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          const Text('種類', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          SegmentedButton<DrivingKind>(
            key: const Key('driveKind'),
            segments: const [
              ButtonSegment(value: DrivingKind.dropoff, label: Text('送り')),
              ButtonSegment(value: DrivingKind.pickup, label: Text('迎え')),
            ],
            selected: {_kind},
            onSelectionChanged: (v) => setState(() => _kind = v.first),
          ),
          const SizedBox(height: 16),
          const Text('車', style: TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          VehicleChoice(selected: _vehicle, onSelected: (i) => setState(() => _vehicle = i)),
          const SizedBox(height: 16),
          Text('乗せる児童（${_riders.length}人）',
              style: const TextStyle(fontWeight: FontWeight.w700)),
          const Text('在室中の児童、今日の利用予定の児童の順に出ています。帰社のときにも直せます。',
              style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
          RiderChecklist(
            keyPrefix: 'driveStartRider',
            entries: [
              for (final c in _candidates) (rider: c.rider, checked: false, note: c.group),
            ],
            onChanged: (v) => setState(() => _riders = v),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!,
                  key: const Key('driveStartError'),
                  style: const TextStyle(color: AppColors.error)),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const Key('driveStartGo'),
            style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
                textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            onPressed: _saving ? null : _start,
            icon: const Icon(Icons.play_arrow),
            label: const Text('出発'),
          ),
        ],
      ),
    );
  }
}
