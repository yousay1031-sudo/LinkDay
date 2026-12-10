// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../data/fs_values.dart';
import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/school_timetable.dart';
import '../models/weekly_submission.dart';
import '../services/school_service.dart';
import '../services/settings_service.dart';
import '../services/timetable_service.dart';
import '../services/weekly_submission_service.dart';
import '../theme/app_theme.dart';
import '../widgets/standard_density.dart';
import '../utils/week_util.dart';
import '../widgets/clock_time_picker.dart';
import 'customer_edit_screen.dart';
import 'school_times_screen.dart';

/// 時間割の入力（段2 の 2。2026-12-05）
///
/// 毎週、保護者から届く時間割を見て、学校と学年の単位で「その日は何時間授業か」を選ぶ。
/// - 行: その週に利用の予定がある児童の「学校 × 学年」。列: 月〜土
/// - マス: 下校の型・お迎えなし・手で時刻を入れる・未設定。対象の児童の人数（押すと名前）
/// - 最初の値: この週に保存した値 → 前の週の同じ曜日に選んだ値
/// - 保存: 対象の児童のその日の予定に、お迎えの時刻（下校時刻 + 迎えに行くまでの分）を入れる。
///   手で入れた時刻は上書きしない（その人数を知らせる）
/// - 学校・学年が入っていない児童は下に出し、顧客の編集へ進める
class TimetableInputScreen extends StatelessWidget {
  const TimetableInputScreen({super.key, required this.initialDate});
  final DateTime initialDate;

  // 状態（とダイアログを開く context）を、密度を詰めない Theme の下に置く
  @override
  Widget build(BuildContext context) =>
      StandardDensity(child: _TimetableInputPage(initialDate: initialDate));
}

class _TimetableInputPage extends StatefulWidget {
  const _TimetableInputPage({required this.initialDate});
  final DateTime initialDate;

  @override
  State<_TimetableInputPage> createState() => _TimetableInputScreenState();
}

class _TimetableInputScreenState extends State<_TimetableInputPage> {
  late DateTime _monday = WeekUtil.weekStartFromDate(widget.initialDate);
  TimetableWeek? _week;

  /// 段3-B: その週の保護者の申請（提出のある児童だけ。読めなければ空）
  Map<String, WeeklySubmission> _requests = const {};
  Object? _error;
  bool _saving = false;

  /// 画面で選んでいる値（保存前）
  final Map<(TimetableRowKey, int), DayChoice> _cells = {};

  /// 前の週から引き継いだマス（まだ保存していない）
  final Set<(TimetableRowKey, int)> _fromPrev = {};

  /// この画面で変えたマス
  final Set<(TimetableRowKey, int)> _edited = {};

  static const _wdLabels = ['月', '火', '水', '木', '金', '土'];

  @override
  void initState() {
    super.initState();
    SchoolService.instance.addListener(_refresh);
    SettingsService.instance.addListener(_refresh);
    _load();
  }

  @override
  void dispose() {
    SchoolService.instance.removeListener(_refresh);
    SettingsService.instance.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      _week = null;
      _error = null;
    });
    try {
      final w = await TimetableService.instance.load(_monday);
      try {
        _requests = await WeeklySubmissionService.instance
            .fetchWeek(WeekUtil.weekKeyFromDate(_monday))
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        _requests = const {};
      }
      if (!mounted) return;
      _cells.clear();
      _fromPrev.clear();
      _edited.clear();
      for (final r in w.rows) {
        for (final wd in TimetableService.weekdays) {
          if ((r.kids[wd] ?? const []).isEmpty) continue;
          final (c, prev) = w.initialOf(r.key, wd);
          _cells[(r.key, wd)] = c;
          if (prev) _fromPrev.add((r.key, wd));
        }
      }
      setState(() => _week = w);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  bool get _dirty => _edited.isNotEmpty || _fromPrev.isNotEmpty;

  Future<bool> _confirmLeave() async {
    if (_edited.isEmpty) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保存していない変更があります'),
        content: const Text('保存せずに移りますか。'),
        actions: [
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('続ける'),
          ),
          TextButton(
            key: const Key('timetableDiscard'),
            style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存せずに移る'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _moveWeek(int days) async {
    if (!await _confirmLeave()) return;
    _monday = DateTime(_monday.year, _monday.month, _monday.day + days);
    await _load();
  }

  String _md(DateTime d) => '${d.month}/${d.day}';

  DateTime _dateOf(int wd) => DateTime(_monday.year, _monday.month, _monday.day + wd - 1);

  /// マスに出す文字
  String _choiceLabel(TimetableRowKey k, DayChoice c) {
    switch (c.kind) {
      case DayChoiceKind.unset:
        return '未設定';
      case DayChoiceKind.none:
        return 'お迎えなし';
      case DayChoiceKind.time:
        return '手 ${c.time}';
      case DayChoiceKind.type:
        final s = SchoolService.instance.byName(k.school);
        final name = s?.typeById(c.typeId)?.name ?? c.typeName ?? '';
        final t = TimetableService.actionOf(k, c)?.time;
        return t == null ? '$name（時刻なし）' : '$name → $t';
    }
  }

  Future<void> _pick(TimetableRowKey k, int wd) async {
    final s = SchoolService.instance.byName(k.school);
    final global = SchoolService.instance.globalOffset;
    final current = _cells[(k, wd)] ?? const DayChoice.unset();
    final picked = await showModalBottomSheet<DayChoice>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
          child: ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text('${k.school} ${k.grade}・${_wdLabels[wd - 1]} ${_md(_dateOf(wd))}',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              ),
              if (s == null)
                ListTile(
                  key: const Key('ttOpt_register'),
                  minTileHeight: 56,
                  leading: const Icon(Icons.add_business_outlined),
                  title: const Text('この学校の下校時刻の表がまだありません'),
                  subtitle: const Text('押すと、下校時刻の表を開きます'),
                  onTap: () async {
                    Navigator.of(ctx).pop();
                    await SchoolTimesScreen.openSchool(context, k.school);
                  },
                )
              else
                for (final t in s.types)
                  Builder(builder: (_) {
                    final dis = s.dismissalOf(k.grade, t.id);
                    final pick = s.pickupTimeOf(k.grade, t.id, global);
                    return ListTile(
                      key: ValueKey('ttOpt_type_${t.id}'),
                      minTileHeight: 56,
                      enabled: dis != null,
                      selected: current.kind == DayChoiceKind.type && current.typeId == t.id,
                      leading: const Icon(Icons.school_outlined),
                      title: Text(t.name),
                      subtitle: Text(dis == null
                          ? '下校時刻が入っていないので選べません（下校時刻の表で入れます）'
                          : '下校 $dis → お迎え $pick'),
                      onTap: dis == null
                          ? null
                          : () => Navigator.of(ctx).pop(DayChoice.type(t.id, t.name)),
                    );
                  }),
              const Divider(),
              ListTile(
                key: const Key('ttOpt_none'),
                minTileHeight: 56,
                selected: current.kind == DayChoiceKind.none,
                leading: const Icon(Icons.block),
                title: const Text('お迎えなし'),
                onTap: () => Navigator.of(ctx).pop(const DayChoice.none()),
              ),
              ListTile(
                key: const Key('ttOpt_time'),
                minTileHeight: 56,
                selected: current.kind == DayChoiceKind.time,
                leading: const Icon(Icons.edit_calendar_outlined),
                title: const Text('手で時刻を入れる'),
                subtitle: const Text('お迎えの時刻をそのまま入れます'),
                onTap: () async {
                  final r = await showClockTimePicker(ctx,
                      title: 'お迎えの時刻', initial: current.time, allowClear: false);
                  if (r?.time != null && ctx.mounted) {
                    Navigator.of(ctx).pop(DayChoice.time(r!.time!));
                  }
                },
              ),
              ListTile(
                key: const Key('ttOpt_unset'),
                minTileHeight: 56,
                selected: current.isUnset,
                leading: const Icon(Icons.help_outline),
                title: const Text('未設定'),
                subtitle: const Text('予定のお迎えの時刻は変えません'),
                onTap: () => Navigator.of(ctx).pop(const DayChoice.unset()),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _cells[(k, wd)] = picked;
      _fromPrev.remove((k, wd));
      _edited.add((k, wd));
    });
  }

  Future<void> _showNames(TimetableRowKey k, int wd, List<Customer> kids) => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('${k.school} ${k.grade}・${_wdLabels[wd - 1]} ${_md(_dateOf(wd))}'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [for (final c in kids) Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(c.name),
              )],
            ),
          ),
          actions: [
            TextButton(
              key: const Key('ttNamesClose'),
              style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('閉じる'),
            ),
          ],
        ),
      );

  Future<void> _save() async {
    final w = _week;
    if (w == null) return;
    setState(() => _saving = true);
    TimetableSaveResult r;
    try {
      r = await TimetableService.instance.save(w, Map.of(_cells));
    } on StaffNotSelectedException {
      if (mounted) setState(() => _saving = false);
      return;
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存できませんでした（$e）')));
      }
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('timetableSaved'),
        title: const Text('保存しました'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${r.applied.length}名の予定に、お迎えの時刻（またはお迎えなし）を入れました。',
                key: const Key('timetableSavedApplied')),
            if (r.byHand.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('手で入れた時刻（保護者の申請の時刻を含む）がある ${r.byHand.length}名は、上書きしませんでした。',
                    key: const Key('timetableSavedByHand'),
                    style: const TextStyle(color: AppColors.primaryDark)),
              ),
            if (r.noTime.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('下校時刻が入っていないため入れられなかったマス: ${r.noTime.join('、')}',
                    style: const TextStyle(color: AppColors.error)),
              ),
          ],
        ),
        actions: [
          FilledButton(
            key: const Key('timetableSavedOk'),
            style: FilledButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final sun = _monday.add(const Duration(days: 5));
    return PopScope(
      canPop: _edited.isEmpty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmLeave() && context.mounted) {
          _edited.clear();
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('時間割の入力'),
          actions: [
            IconButton(
              key: const Key('timetableSchoolTimes'),
              tooltip: '学校の下校時刻の表',
              icon: const Icon(Icons.schedule),
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: (_) => const SchoolTimesScreen())),
            ),
          ],
        ),
        body: Column(children: [
          Material(
            color: Colors.white,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(children: [
                IconButton(
                  key: const Key('timetablePrevWeek'),
                  tooltip: '前の週',
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  icon: const Icon(Icons.chevron_left),
                  onPressed: () => _moveWeek(-7),
                ),
                Expanded(
                  child: Text(
                    '${_monday.year}年 ${_md(_monday)}（月）〜${_md(sun)}（土）',
                    key: const Key('timetableWeekLabel'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  key: const Key('timetableNextWeek'),
                  tooltip: '次の週',
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  icon: const Icon(Icons.chevron_right),
                  onPressed: () => _moveWeek(7),
                ),
              ]),
            ),
          ),
          Expanded(child: _body()),
        ]),
        bottomNavigationBar: _week == null || _week!.rows.isEmpty
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: FilledButton.icon(
                    key: const Key('timetableSave'),
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    icon: _saving
                        ? const SizedBox(
                            width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.save),
                    label: Text(_dirty ? '保存して、お迎えの時刻を入れる' : '保存して、お迎えの時刻を入れ直す'),
                    onPressed: _saving ? null : _save,
                  ),
                ),
              ),
      ),
    );
  }

  Widget _body() {
    if (_error != null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('週の予定を読み込めませんでした。通信を確かめてください。'),
          const SizedBox(height: 8),
          OutlinedButton(
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: _load,
            child: const Text('もう一度読む'),
          ),
        ]),
      );
    }
    final w = _week;
    if (w == null) return const Center(child: CircularProgressIndicator());
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1200),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
          children: [
            const Text(
              '学校と学年ごとに、その日の下校の型を選んで保存すると、対象の児童のお迎えの時刻'
              '（下校時刻 + 迎えに行くまでの分）が入ります。手で入れた時刻は上書きしません。',
              style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
            ),
            if (_fromPrev.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('「前の週から」のマスは、前の週の同じ曜日に選んだ値です。保存すると、この週の値になります。',
                    key: Key('timetableFromPrevNote'),
                    style: TextStyle(fontSize: 12, color: AppColors.secondaryDark)),
              ),
            const SizedBox(height: 8),
            if (w.rows.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('この週に利用の予定があり、学校と学年が入っている児童はいません。'),
              ),
            for (final r in w.rows) _rowCard(r),
            if (w.unsetChildren.isNotEmpty) _unsetCard(w.unsetChildren),
          ],
        ),
      ),
    );
  }

  /// 申請から、この行の曜日ごとの選択（その行の児童がみな申請を出していて、
  /// その日に使う児童の型（なければ時刻）がそろっている日だけ）。使えなければ null
  Map<int, DayChoice>? _fromRequests(TimetableRow r) {
    final ids = {for (final l in r.kids.values) ...l.map((c) => c.id)};
    if (ids.isEmpty) return null;
    final subs = <WeeklySubmission>[];
    for (final id in ids) {
      final s = _requests[id];
      if (s == null || !s.isSubmitted || s.days == null) return null;
      subs.add(s);
    }
    final out = <int, DayChoice>{};
    for (final wd in TimetableService.weekdays) {
      final ds = dateOnlyToString(_dateOf(wd))!;
      final used = <WeeklySubmissionDay>[];
      for (final s in subs) {
        final d = s.dayOf(ds);
        if (d != null && d.use) used.add(d);
      }
      if (used.isEmpty) continue;
      final f = used.first;
      if (f.typeId != null && used.every((d) => d.typeId == f.typeId)) {
        out[wd] = DayChoice.type(f.typeId!, f.typeName ?? '');
      } else if (f.typeId == null && f.time != null && used.every((d) => d.typeId == null && d.time == f.time)) {
        out[wd] = DayChoice.time(f.time!);
      }
    }
    return out.isEmpty ? null : out;
  }

  void _applyRequests(TimetableRow r, Map<int, DayChoice> m) {
    setState(() {
      for (final e in m.entries) {
        _cells[(r.key, e.key)] = e.value;
        _fromPrev.remove((r.key, e.key));
        _edited.add((r.key, e.key));
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('申請から ${m.length}日分を入れました（まだ保存していません）')));
  }

  Widget _rowCard(TimetableRow r) {
    final fromReq = _fromRequests(r);
    final k = r.key;
    final s = SchoolService.instance.byName(k.school);
    final noTimes = s != null &&
        s.types.every((t) => s.dismissalOf(k.grade, t.id) == null);
    return Card(
      key: ValueKey('ttRow_${k.school}_${k.grade}'),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(
                        text: '${k.school}  ${k.grade}',
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    TextSpan(
                        text: '  ${r.total}名',
                        style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
                  ]),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (s == null || noTimes)
                TextButton.icon(
                  key: ValueKey('ttRowTable_${k.school}_${k.grade}'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  icon: const Icon(Icons.warning_amber_rounded, size: 18, color: AppColors.warning),
                  label: Text(s == null ? '下校時刻の表が未登録' : '下校時刻が空'),
                  onPressed: () => SchoolTimesScreen.openSchool(context, k.school),
                ),
            ]),
            if (fromReq != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: ValueKey('ttRowRequests_${k.school}_${k.grade}'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  icon: const Icon(Icons.fact_check_outlined, size: 18),
                  label: const Text('申請をこの行に使う'),
                  onPressed: () => _applyRequests(r, fromReq),
                ),
              ),
            const SizedBox(height: 4),
            LayoutBuilder(builder: (context, box) {
              final cols = box.maxWidth >= 900 ? 6 : (box.maxWidth >= 500 ? 3 : 2);
              const gap = 8.0;
              final cw = (box.maxWidth - gap * (cols - 1)) / cols;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final wd in TimetableService.weekdays)
                    SizedBox(width: cw, child: _cell(k, wd, r.kids[wd] ?? const [])),
                ],
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _cell(TimetableRowKey k, int wd, List<Customer> kids) {
    final date = _dateOf(wd);
    final c = _cells[(k, wd)];
    final prev = _fromPrev.contains((k, wd));
    final id = '${k.school}_${k.grade}_$wd';
    return Container(
      key: ValueKey('ttCell_$id'),
      padding: const EdgeInsets.fromLTRB(8, 2, 4, 6),
      decoration: BoxDecoration(
        color: kids.isEmpty ? const Color(0xFFF5F5F5) : Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(
              child: Text('${_wdLabels[wd - 1]} ${_md(date)}',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            ),
            if (kids.isNotEmpty)
              TextButton(
                key: ValueKey('ttCount_$id'),
                style: TextButton.styleFrom(
                    minimumSize: const Size(56, 48), padding: const EdgeInsets.symmetric(horizontal: 6)),
                onPressed: () => _showNames(k, wd, kids),
                child: Text('${kids.length}名'),
              )
            else
              const SizedBox(
                height: 48,
                child: Center(
                    child: Text('利用なし',
                        style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant))),
              ),
          ]),
          if (kids.isNotEmpty)
            OutlinedButton(
              key: ValueKey('ttChoice_$id'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 6),
                backgroundColor: c == null || c.isUnset ? null : AppColors.primary.withValues(alpha: 0.06),
              ),
              onPressed: () => _pick(k, wd),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(
                  _choiceLabel(k, c ?? const DayChoice.unset()),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: c == null || c.isUnset ? AppColors.onSurfaceVariant : null,
                  ),
                ),
                if (prev)
                  const Text('前の週から',
                      style: TextStyle(fontSize: 10, color: AppColors.secondaryDark)),
              ]),
            )
          else
            const SizedBox(height: 48),
        ],
      ),
    );
  }

  Widget _unsetCard(List<Customer> kids) => Card(
        key: const Key('timetableUnset'),
        color: const Color(0xFFFFF8E1),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('学校・学年が未設定の児童 ${kids.length}名',
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              const Text('学校と学年を入れると、この画面でまとめて時刻を入れられます。',
                  style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
              for (final c in kids)
                Row(children: [
                  Expanded(
                    child: Text(
                      '${c.name}（${_missing(c)}）',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    key: ValueKey('ttUnsetEdit_${c.id}'),
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: () async {
                      await Navigator.of(context).push(MaterialPageRoute<void>(
                          builder: (_) => CustomerEditScreen(customer: c)));
                      if (mounted) await _load();
                    },
                    child: const Text('顧客の編集'),
                  ),
                ]),
            ],
          ),
        ),
      );

  static String _missing(Customer c) {
    if (c.isGraduated) return '卒業の学年・利用が続くか確かめてください';
    if (c.needsSchoolCheck) return '進学したので学校の確認が必要';
    final noSchool = SchoolTimetable.normalizeName(c.school).isEmpty;
    final noGrade = c.grade == null;
    if (noSchool && noGrade) return '学校・学年なし';
    return noSchool ? '学校なし' : '学年なし';
  }
}
