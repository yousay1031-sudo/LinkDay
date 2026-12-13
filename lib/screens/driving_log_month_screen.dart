import 'dart:async';

// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../models/driving_log.dart';
import '../services/driving_log_pdf_service.dart';
import '../services/driving_log_service.dart';
import '../services/settings_service.dart';
import '../theme/app_theme.dart';
import 'driving_log_widgets.dart';

/// 運転日誌の月の一覧（パソコン向け。2026-12-13 段1）。
///
/// 今の Excel と同じ並び（日付・曜日・車・メーター・キロ数・出発・帰社・迎え/送り・利用者）。
/// 行を押すと直せる（直しの記録が残る）。車ごとの月のキロ数の合計。A4 横で印刷。
class DrivingLogMonthScreen extends StatefulWidget {
  const DrivingLogMonthScreen({super.key, this.initialMonth, this.printer});

  final DateTime? initialMonth;

  /// テスト用: 印刷の代わりに呼ぶ
  final Future<void> Function(DrivingMonthPrintData data, int year, int month)? printer;

  @override
  State<DrivingLogMonthScreen> createState() => _DrivingLogMonthScreenState();
}

class _DrivingLogMonthScreenState extends State<DrivingLogMonthScreen> {
  late DateTime _month;
  StreamSubscription<List<DrivingLog>>? _sub;
  StreamSubscription<Map<int, VehicleOdometer>>? _odoSub;
  List<DrivingLog> _logs = [];
  Map<int, VehicleOdometer> _odo = {};
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    final m = widget.initialMonth ?? DrivingLogService.instance.now();
    _month = DateTime(m.year, m.month);
    _open();
    _odoSub = DrivingLogService.instance.watchOdometers().listen((m) {
      if (mounted) setState(() => _odo = m);
    }, onError: (Object e) {});
    SettingsService.instance.addListener(_changed);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _odoSub?.cancel();
    SettingsService.instance.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _open() {
    _sub?.cancel();
    _loaded = false;
    _logs = [];
    _sub = DrivingLogService.instance.watchMonth(_month.year, _month.month).listen((list) {
      if (!mounted) return;
      setState(() {
        // 出発していない行（出発の取り消しで戻した行）は出さない
        _logs = [for (final l in list) if (l.departedAt != null || l.voided) l];
        _loaded = true;
      });
    }, onError: (Object e) {
      if (mounted) setState(() => _loaded = true);
    });
  }

  void _move(int delta) {
    setState(() => _month = DateTime(_month.year, _month.month + delta));
    _open();
  }

  Future<void> _print() async {
    final data = DrivingMonthPrintData.from(
      year: _month.year,
      month: _month.month,
      logs: _logs,
      facilityName: SettingsService.instance.getSettings().facilityLabel,
    );
    final p = widget.printer ?? DrivingLogPdfService.printMonth;
    await p(data, _month.year, _month.month);
  }

  Future<void> _edit(DrivingLog l) async {
    final res = await showDialog<DrivingLog>(
      context: context,
      builder: (_) => DrivingLogEditDialog(log: l, odometer: _odo[l.vehicleIndex]),
    );
    if (res != null && mounted) {
      setState(() => _logs = [for (final x in _logs) x.id == res.id ? res : x]);
    }
  }

  /// 行の印（未送信・直した・計画と違う・帰社なし・キロ数を確かめる・取り消し）
  List<Widget> _marks(DrivingLog l) {
    final jump = SettingsService.instance.getSettings().odometerJumpKm;
    final km = l.km;
    return [
      if (l.voided) drivingTag('取り消し', AppColors.onSurfaceVariant),
      if (l.pending) drivingTag('未送信', AppColors.error),
      if (!l.voided && l.returnedAt == null) drivingTag('帰社なし', AppColors.warning),
      if (l.differsFromPlan) drivingTag('計画と違う', AppColors.warning),
      if (!l.voided && km != null && (km < 0 || km > jump))
        drivingTag('キロ数を確かめる', AppColors.error),
      if (l.editCount > 0) drivingTag('直した ${l.editCount}回', AppColors.secondary),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final totals = DrivingLogService.monthTotals(_logs);
    return Scaffold(
      appBar: AppBar(
        title: const Text('運転日誌　月の一覧'),
        actions: [
          IconButton(
            key: const Key('driveMonthPrint'),
            style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
            tooltip: '印刷',
            icon: const Icon(Icons.print_outlined),
            onPressed: _loaded ? _print : null,
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
            child: Row(
              children: [
                IconButton(
                  key: const Key('driveMonthPrev'),
                  style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                  tooltip: '前の月',
                  onPressed: () => _move(-1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${_month.year}年${_month.month}月',
                    key: const Key('driveMonthLabel'),
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                IconButton(
                  key: const Key('driveMonthNext'),
                  style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                  tooltip: '次の月',
                  onPressed: () => _move(1),
                  icon: const Icon(Icons.chevron_right),
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('行を押すと直せます（直しの記録が残ります）',
                      style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis),
                ),
              ],
            ),
          ),
          Expanded(
            child: !_loaded
                ? const Center(child: CircularProgressIndicator())
                : LayoutBuilder(
                    builder: (context, c) => c.maxWidth >= 900 ? _table() : _list(),
                  ),
          ),
          Container(
            key: const Key('driveMonthTotals'),
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
            decoration: const BoxDecoration(
              color: AppColors.surface,
              border: Border(top: BorderSide(color: AppColors.divider)),
            ),
            child: Wrap(
              spacing: 20,
              runSpacing: 4,
              children: [
                const Text('車ごとの月のキロ数', style: TextStyle(fontWeight: FontWeight.w700)),
                if (totals.isEmpty) const Text('（なし）'),
                for (final t in totals)
                  Text('${t.name}　${DrivingLog.num3(t.km)} km（${t.count} 回）',
                      key: Key('driveMonthTotal_${t.vehicleIndex}')),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static const _heads = DrivingMonthPrintData.headers;

  Widget _table() {
    if (_logs.isEmpty) return _empty();
    TextStyle st(DrivingLog l) => TextStyle(
        fontSize: 13,
        color: l.voided ? AppColors.onSurfaceVariant : AppColors.onSurface,
        decoration: l.voided ? TextDecoration.lineThrough : null);
    const widths = <double>[56, 40, 90, 84, 64, 56, 76, 72];
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      child: Table(
        key: const Key('driveMonthTable'),
        border: const TableBorder(
            horizontalInside: BorderSide(color: AppColors.divider),
            bottom: BorderSide(color: AppColors.divider)),
        columnWidths: {
          for (var i = 0; i < widths.length; i++) i: FixedColumnWidth(widths[i]),
          8: const FlexColumnWidth(),
          9: const FixedColumnWidth(200),
        },
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          TableRow(
            decoration: const BoxDecoration(color: AppColors.background),
            children: [
              for (final h in [..._heads, '印'])
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                  child: Text(h, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                ),
            ],
          ),
          for (final l in _logs)
            TableRow(
              children: [
                for (final (i, v) in DrivingMonthPrintData.rowOf(l).indexed)
                  _tap(l, Text(v, style: st(l)),
                      key: i == 0 ? ValueKey('driveMonthRow_${l.id}') : null),
                _tap(l, Wrap(spacing: 4, runSpacing: 4, children: _marks(l))),
              ],
            ),
        ],
      ),
    );
  }

  Widget _tap(DrivingLog l, Widget child, {Key? key}) => TableRowInkWell(
        key: key,
        onTap: () => _edit(l),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Align(alignment: Alignment.centerLeft, child: child),
          ),
        ),
      );

  Widget _empty() => const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('この月の運行の記録はありません',
              key: Key('driveMonthEmpty'),
              style: TextStyle(color: AppColors.onSurfaceVariant)),
        ),
      );

  /// 幅の狭い画面: 1 行を 1 枚のカードで
  Widget _list() {
    if (_logs.isEmpty) return _empty();
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      children: [
        for (final l in _logs)
          Card(
            key: ValueKey('driveMonthRow_${l.id}'),
            margin: const EdgeInsets.only(bottom: 8),
            child: InkWell(
              onTap: () => _edit(l),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Builder(builder: (context) {
                  final r = DrivingMonthPrintData.rowOf(l);
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${r[0]}（${r[1]}）　${r[2]}　${r[7]}',
                          style: TextStyle(
                              fontWeight: FontWeight.w700,
                              decoration: l.voided ? TextDecoration.lineThrough : null)),
                      Text('出発 ${r[5]}　帰社 ${r[6]}　メーター ${r[3]}　${r[4].isEmpty ? '' : '${r[4]} km'}'),
                      if (r[8].isNotEmpty)
                        Text(r[8], style: const TextStyle(color: AppColors.onSurfaceVariant)),
                      if (_marks(l).isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Wrap(spacing: 4, runSpacing: 4, children: _marks(l)),
                        ),
                    ],
                  );
                }),
              ),
            ),
          ),
      ],
    );
  }
}
