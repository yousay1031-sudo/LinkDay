import 'dart:async';

// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/app_settings.dart';
import '../models/shift.dart';
import '../models/staff.dart';
import '../services/settings_service.dart';
import '../services/shift_pdf_service.dart';
import '../services/shift_service.dart';
import '../services/staff_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_bar_buttons.dart';

/// シフトの表の職員の並び: 在籍中の職員（設定の並び → 残りは登録の順）と、
/// その月に入力がある在籍終了の職員（後ろ）
List<Staff> shiftStaffFor(ShiftMonth m, AppSettings s, StaffService staff) {
  final active = staff.getActiveStaff();
  final pos = {for (var i = 0; i < s.shiftStaffOrder.length; i++) s.shiftStaffOrder[i]: i};
  final ordered = [...active]..sort((a, b) {
      final pa = pos[a.id], pb = pos[b.id];
      if (pa != null && pb != null) return pa.compareTo(pb);
      if (pa != null) return -1;
      if (pb != null) return 1;
      return active.indexOf(a).compareTo(active.indexOf(b));
    });
  return [
    ...ordered,
    for (final x in staff.getInactiveStaff())
      if (m.hasEntries(x.id)) x,
  ];
}

/// 1 日の色（休業日は灰色、日曜・祝日は赤み、土曜は青み）
Color? dayTint(CalendarDay d) {
  if (!d.open) return const Color(0xFFE0E0E0);
  if (d.holidayName != null || d.date.weekday == DateTime.sunday) return const Color(0xFFFDECEC);
  if (d.date.weekday == DateTime.saturday) return const Color(0xFFE8F1FC);
  return null;
}

String _dayTitle(CalendarDay d) =>
    '${d.date.month}月${d.day}日（${weekdayLabels[d.date.weekday - 1]}${d.holidayName != null ? '・祝' : ''}）';

/// シフトの表（2026-12-14 段B1）。
///
/// - 上に開所日の行（○）と行事の行、その下に職員 × 日付、いちばん下に日ごとの出勤の人数。
/// - パソコン（幅 900 以上）: 管理者はマスを押して選ぶ。キーボードでも入れられる
///   （矢印で移る・種類のキーで選ぶ・Delete で空にする・Enter で開く）。
/// - スマホ: 表は見るだけ（横に動かす）。管理者は「日ごと」「人ごと」の一覧から直す。
/// - 直せるのは管理者（個人アカウント）だけ。職員（共用の端末を含む）は全員分を見る。
class ShiftScreen extends StatefulWidget {
  const ShiftScreen({super.key, this.initialMonth, this.printer});

  final DateTime? initialMonth;
  final ShiftPrinter? printer;

  @override
  State<ShiftScreen> createState() => _ShiftScreenState();
}

class _ShiftScreenState extends State<ShiftScreen> {
  late DateTime _month;
  StreamSubscription<Map<int, CalendarOverride>>? _calSub;
  StreamSubscription<ShiftMonth>? _shiftSub;
  Map<int, CalendarOverride> _overrides = const {};
  ShiftMonth? _shift;
  bool _calLoaded = false;
  String? _error;

  // パソコンの表で選んでいるマス（職員の行・日）
  int _row = 0;
  int _day = 1;
  final FocusNode _gridFocus = FocusNode(debugLabel: 'shiftGrid');

  // スマホの一覧
  bool _byDay = true;
  int _listDay = 1;
  String? _listStaff;

  @override
  void initState() {
    super.initState();
    final m = widget.initialMonth ?? DateTime.now();
    _month = DateTime(m.year, m.month);
    final now = DateTime.now();
    _listDay = (now.year == _month.year && now.month == _month.month) ? now.day : 1;
    _day = _listDay;
    _listen();
  }

  void _listen() {
    _calSub?.cancel();
    _shiftSub?.cancel();
    _calLoaded = false;
    _shift = null;
    _error = null;
    final y = _month.year, mo = _month.month;
    _calSub = ShiftService.instance.watchCalendar(y, mo).listen((o) {
      if (mounted) {
        setState(() {
          _overrides = o;
          _calLoaded = true;
        });
      }
    }, onError: (Object e) {
      if (mounted) setState(() => _error = '暦を読めませんでした。通信を確かめてください');
    });
    _shiftSub = ShiftService.instance.watchShift(y, mo).listen((s) {
      if (mounted) setState(() => _shift = s);
    }, onError: (Object e) {
      if (mounted) setState(() => _error = 'シフトを読めませんでした。通信を確かめてください');
    });
  }

  @override
  void dispose() {
    _calSub?.cancel();
    _shiftSub?.cancel();
    _gridFocus.dispose();
    super.dispose();
  }

  void _moveMonth(int delta) {
    setState(() {
      _month = DateTime(_month.year, _month.month + delta);
      _listDay = 1;
      _day = 1;
    });
    _listen();
  }

  bool get _loaded => _calLoaded && _shift != null;

  List<CalendarDay> _calendar(AppSettings s) => buildCalendar(
        year: _month.year,
        month: _month.month,
        openWeekdays: s.openWeekdays,
        holidayClosed: s.holidayClosed,
        holidays: s.holidays,
        overrides: _overrides,
      );

  // ── 直す（管理者）──────────────────────────────────────

  Future<void> _editCell(Staff st, CalendarDay d) async {
    if (!ShiftService.canEdit) return;
    final s = SettingsService.instance.getSettings();
    final cur = _shift?.cell(st.id, d.day);
    final r = await showDialog<_CellResult>(
      context: context,
      builder: (_) => ShiftCellDialog(
        staffName: st.name,
        day: d,
        initial: cur,
        kinds: effectiveShiftKinds(s.shiftKinds),
      ),
    );
    if (r != null && r.cell != cur) {
      await ShiftService.instance.setCell(_month.year, _month.month, st.id, d.day, r.cell);
    }
    _gridFocus.requestFocus();
  }

  Future<void> _editDay(CalendarDay d) async {
    if (!ShiftService.canEdit) return;
    await showDialog<void>(
      context: context,
      builder: (_) => CalendarDayDialog(day: d, year: _month.year, month: _month.month),
    );
    _gridFocus.requestFocus();
  }

  /// キーボード（パソコンの表）
  KeyEventResult _onKey(FocusNode node, KeyEvent e, List<Staff> staff, List<CalendarDay> cal) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (staff.isEmpty) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final last = cal.length;
    void move(int dr, int dd) => setState(() {
          _row = (_row + dr).clamp(0, staff.length - 1);
          _day = (_day + dd).clamp(1, last);
        });
    if (k == LogicalKeyboardKey.arrowLeft) {
      move(0, -1);
    } else if (k == LogicalKeyboardKey.arrowRight) {
      move(0, 1);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      move(-1, 0);
    } else if (k == LogicalKeyboardKey.arrowDown) {
      move(1, 0);
    } else if (!ShiftService.canEdit) {
      return KeyEventResult.ignored;
    } else if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.space) {
      _editCell(staff[_row], cal[_day - 1]);
    } else if (k == LogicalKeyboardKey.delete || k == LogicalKeyboardKey.backspace) {
      ShiftService.instance.setCell(_month.year, _month.month, staff[_row].id, _day, null);
      move(0, 1);
    } else {
      final ch = e.character ?? '';
      final key = ShiftKind.normalizeKey(ch);
      if (key.isEmpty) return KeyEventResult.ignored;
      final kinds = effectiveShiftKinds(SettingsService.instance.getSettings().shiftKinds);
      final kind = kinds.where((x) => x.key == key).firstOrNull;
      if (kind == null) return KeyEventResult.ignored;
      final cur = _shift?.cell(staff[_row].id, _day);
      ShiftService.instance.setCell(_month.year, _month.month, staff[_row].id, _day,
          ShiftCell(kind: kind.code, from: cur?.from, to: cur?.to));
      move(0, 1);
    }
    return KeyEventResult.handled;
  }

  Future<void> _copyPrevious(List<Staff> staff, List<CalendarDay> cal) async {
    final prevM = DateTime(_month.year, _month.month - 1);
    final ok = await _confirm(
      '前の月から写す',
      '${prevM.month}月のシフトを、同じ曜日の並びで${_month.month}月に写します'
          '（${prevM.month}月の 1 回目の木曜 → ${_month.month}月の 1 回目の木曜）。\n'
          '休業日と、もう入っているマスには写しません。',
    );
    if (!ok) return;
    final prev = await ShiftService.instance.readShift(prevM.year, prevM.month);
    final cells = copyFromPrevious(
      previous: prev,
      target: _shift ?? ShiftMonth(year: _month.year, month: _month.month),
      targetCalendar: cal,
      staffIds: [for (final s in staff) s.id],
    );
    await _writeMany(cells);
  }

  Future<void> _draftWorkDays(List<Staff> staff, List<CalendarDay> cal) async {
    final ok = await _confirm(
      '勤務日から下書き',
      '職員の登録の勤務日（曜日）から下書きします。開所日で、勤務日でない曜日に「休」を入れます。\n'
          '勤務日の登録が無い職員と、もう入っているマスには入れません。',
    );
    if (!ok) return;
    final cells = draftFromWorkDays(
      target: _shift ?? ShiftMonth(year: _month.year, month: _month.month),
      targetCalendar: cal,
      workDays: {
        for (final s in staff)
          if (s.isActive) s.id: s.workDays
      },
    );
    await _writeMany(cells);
  }

  Future<void> _writeMany(Map<String, Map<int, ShiftCell>> cells) async {
    final n = cells.values.fold<int>(0, (a, m) => a + m.length);
    if (n > 0) await ShiftService.instance.setCells(_month.year, _month.month, cells);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(n > 0 ? '$n マスに入れました' : '入れるマスはありませんでした（休業日と、入っているマスには入れません）'),
    ));
  }

  Future<bool> _confirm(String title, String body) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('やめる')),
            FilledButton(
                key: const Key('shiftConfirmOk'),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('入れる')),
          ],
        ),
      ) ==
      true;

  Future<void> _editOrder(List<Staff> staff) async {
    final active = [for (final s in staff) if (s.isActive) s];
    await showDialog<void>(context: context, builder: (_) => ShiftOrderDialog(staff: active));
  }

  Future<void> _print(AppSettings s, List<Staff> staff, List<CalendarDay> cal) async {
    final m = _shift!;
    final kinds = s.shiftKindMap;
    final counts = workCounts(m, [for (final x in staff) x.id], cal, kinds);
    final data = ShiftPrintData(
      year: _month.year,
      month: _month.month,
      facilityName: s.facilityName.trim(),
      days: cal,
      staff: [
        for (final x in staff)
          (name: x.name, cells: [for (final d in cal) cellLabel(m.cell(x.id, d.day), kinds)])
      ],
      counts: [for (final d in cal) counts[d.day] ?? 0],
    );
    try {
      await (widget.printer ?? ShiftPdfService.printShift)(data);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('印刷の準備ができませんでした。通信を確かめてください')));
      }
    }
  }

  // ── 画面 ───────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([SettingsService.instance, StaffService.instance]),
      builder: (context, _) {
        final s = SettingsService.instance.getSettings();
        final cal = _calendar(s);
        final m = _shift ?? ShiftMonth(year: _month.year, month: _month.month);
        final staff = shiftStaffFor(m, s, StaffService.instance);
        final canEdit = ShiftService.canEdit;
        return Scaffold(
          appBar: AppBar(
            title: const Text('シフト'),
            actions: [
              AppBarTextButton(
                key: const Key('shiftPrint'),
                onPressed: _loaded ? () => _print(s, staff, cal) : null,
                icon: const Icon(Icons.print_outlined),
                label: const Text('印刷'),
              ),
              if (canEdit)
                PopupMenuButton<String>(
                  key: const Key('shiftMenu'),
                  tooltip: '写す・並び順',
                  icon: const Icon(Icons.more_vert),
                  enabled: _loaded,
                  onSelected: (v) {
                    if (v == 'copy') _copyPrevious(staff, cal);
                    if (v == 'draft') _draftWorkDays(staff, cal);
                    if (v == 'order') _editOrder(staff);
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                        key: Key('shiftCopyPrev'), value: 'copy', child: Text('前の月から写す（同じ曜日の並び）')),
                    PopupMenuItem(
                        key: Key('shiftDraftWorkDays'), value: 'draft', child: Text('職員の勤務日から下書き')),
                    PopupMenuItem(key: Key('shiftOrder'), value: 'order', child: Text('職員の並び順')),
                  ],
                ),
            ],
          ),
          body: LayoutBuilder(builder: (context, c) {
            final wide = c.maxWidth >= 900;
            return ListView(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
              children: [
                _monthBar(),
                if (_error != null)
                  Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
                else if (!_loaded)
                  const Padding(
                      padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
                else ...[
                  _help(canEdit: canEdit, wide: wide, kinds: effectiveShiftKinds(s.shiftKinds)),
                  const SizedBox(height: 6),
                  _grid(s, staff, cal, m, interactive: wide && canEdit),
                  if (!wide && canEdit) ...[
                    const SizedBox(height: 16),
                    _narrowEditor(s, staff, cal, m),
                  ],
                ],
              ],
            );
          }),
        );
      },
    );
  }

  Widget _monthBar() => Row(
        children: [
          IconButton(
              key: const Key('shiftPrevMonth'),
              tooltip: '前の月',
              onPressed: () => _moveMonth(-1),
              icon: const Icon(Icons.chevron_left)),
          Text('${_month.year}年${_month.month}月',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          IconButton(
              key: const Key('shiftNextMonth'),
              tooltip: '次の月',
              onPressed: () => _moveMonth(1),
              icon: const Icon(Icons.chevron_right)),
        ],
      );

  Widget _help({required bool canEdit, required bool wide, required List<ShiftKind> kinds}) {
    final keys = [for (final k in kinds) if (k.key.isNotEmpty) '${k.key}＝${k.label}'].join('　');
    final text = !canEdit
        ? '何も入っていない開所日は出勤です。シフトを直せるのは管理者です（自分の Google アカウントでログイン）。'
        : wide
            ? '何も入っていない開所日は出勤です。マスを押して選びます。キーボード：矢印で移る・$keys・Delete で空にする・Enter で開く。'
                '開所日の行（○）と予定の行を押すと、その日を直せます。'
            : '何も入っていない開所日は出勤です。表は見るだけです。直すのは下の「日ごと」「人ごと」から。';
    return Text(text, style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant));
  }

  static const double _nameW = 96;
  static const double _dayW = 36;
  static const double _rowH = 34;

  Widget _grid(AppSettings s, List<Staff> staff, List<CalendarDay> cal, ShiftMonth m,
      {required bool interactive}) {
    final kinds = s.shiftKindMap;
    final counts = workCounts(m, [for (final x in staff) x.id], cal, kinds);
    if (_row >= staff.length) _row = staff.isEmpty ? 0 : staff.length - 1;
    if (_day > cal.length) _day = cal.length;

    Widget cell(Widget child,
        {Key? key, double w = _dayW, Color? color, VoidCallback? onTap, bool selected = false, double h = _rowH}) {
      final box = Container(
        width: w,
        height: h,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: color,
          border: selected
              ? Border.all(color: AppColors.secondary, width: 2)
              : const Border(
                  right: BorderSide(color: AppColors.divider, width: 0.5),
                  bottom: BorderSide(color: AppColors.divider, width: 0.5),
                ),
        ),
        child: child,
      );
      return onTap == null ? KeyedSubtree(key: key, child: box) : InkWell(key: key, onTap: onTap, child: box);
    }

    Widget head(String t, {bool bold = false}) => cell(
          Padding(
            padding: const EdgeInsets.only(left: 6),
            child: Align(
                alignment: Alignment.centerLeft,
                child: Text(t,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, fontWeight: bold ? FontWeight.w700 : FontWeight.w500))),
          ),
          w: _nameW,
        );

    final canDayEdit = ShiftService.canEdit;
    final rows = <Widget>[
      Row(children: [
        head('日'),
        for (final d in cal)
          cell(Text('${d.day}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
              color: dayTint(d)),
      ]),
      Row(children: [
        head('曜日'),
        for (final d in cal)
          cell(
              Text(ShiftPrintData.weekdayCell(d),
                  style: TextStyle(
                      fontSize: 12,
                      color: d.holidayName != null || d.date.weekday == 7
                          ? const Color(0xFFC62828)
                          : d.date.weekday == 6
                              ? AppColors.secondaryDark
                              : null)),
              color: dayTint(d)),
      ]),
      Row(children: [
        head('開所日', bold: true),
        for (final d in cal)
          cell(
            Text(ShiftPrintData.openCell(d),
                style: TextStyle(
                    fontSize: 14, fontWeight: FontWeight.w700, color: d.switched ? AppColors.secondary : null)),
            key: Key('calOpen_${d.day}'),
            color: dayTint(d),
            onTap: canDayEdit ? () => _editDay(d) : null,
          ),
      ]),
      Row(children: [
        head('予定'),
        for (final d in cal)
          Tooltip(
            message: [if (d.holidayName != null) d.holidayName!, if (d.event != null) d.event!].join('・'),
            child: cell(
              Text(d.event ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.clip,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 9, height: 1.1)),
              key: Key('calEvent_${d.day}'),
              color: dayTint(d),
              onTap: canDayEdit ? () => _editDay(d) : null,
            ),
          ),
      ]),
      for (var r = 0; r < staff.length; r++)
        Row(children: [
          head(staff[r].isActive ? staff[r].name : '${staff[r].name}（在籍終了）'),
          for (final d in cal)
            () {
              final c = m.cell(staff[r].id, d.day);
              final k = c?.kind == null ? null : kinds[c!.kind];
              return cell(
                Column(mainAxisSize: MainAxisSize.min, children: [
                  if (c?.kind != null)
                    Text(k?.label ?? '？',
                        maxLines: 1,
                        overflow: TextOverflow.clip,
                        style: TextStyle(
                            fontSize: (k?.label.length ?? 1) >= 3 ? 9.5 : 12,
                            fontWeight: FontWeight.w700,
                            color: k?.countsAsWork == true ? AppColors.onSurface : const Color(0xFF6A1B9A))),
                  if (c?.hasTime == true)
                    Text(c!.timeLabel,
                        maxLines: 2,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 8, height: 1.05)),
                ]),
                key: Key('shiftCell_${staff[r].id}_${d.day}'),
                color: dayTint(d),
                selected: interactive && r == _row && d.day == _day,
                onTap: interactive
                    ? () {
                        setState(() {
                          _row = r;
                          _day = d.day;
                        });
                        _gridFocus.requestFocus();
                        _editCell(staff[r], d);
                      }
                    : null,
              );
            }(),
        ]),
      Row(children: [
        head('出勤の人数', bold: true),
        for (final d in cal)
          cell(
            Text('${counts[d.day] ?? 0}',
                style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: d.open ? AppColors.onSurface : AppColors.onSurfaceVariant)),
            key: Key('shiftCount_${d.day}'),
            color: dayTint(d),
          ),
      ]),
    ];

    // 左の見出し（名前）の列は止めたまま、日の列だけを横に動かす（スマホで横に動かしても誰の行か分かる）
    final lines = rows.cast<Row>();
    final scroller = Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: AppColors.divider),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(children: [for (final l in lines) l.children.first]),
          Flexible(
            child: SingleChildScrollView(
              key: const Key('shiftGrid'),
              scrollDirection: Axis.horizontal,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [for (final l in lines) Row(children: l.children.sublist(1))],
              ),
            ),
          ),
        ],
      ),
    );
    if (!interactive) return scroller;
    return Focus(
      focusNode: _gridFocus,
      autofocus: true,
      onKeyEvent: (n, e) => _onKey(n, e, staff, cal),
      child: scroller,
    );
  }

  // ── スマホ: 日ごと・人ごと ────────────────────────────────

  Widget _narrowEditor(AppSettings s, List<Staff> staff, List<CalendarDay> cal, ShiftMonth m) {
    final kinds = s.shiftKindMap;
    if (_listDay > cal.length) _listDay = cal.length;
    final pick = staff.where((x) => x.id == _listStaff).firstOrNull ?? (staff.isEmpty ? null : staff.first);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: true, label: Text('日ごとに直す', key: Key('shiftByDay'))),
            ButtonSegment(value: false, label: Text('人ごとに直す', key: Key('shiftByStaff'))),
          ],
          selected: {_byDay},
          onSelectionChanged: (v) => setState(() => _byDay = v.first),
        ),
        const SizedBox(height: 8),
        if (_byDay) ...[
          Row(children: [
            IconButton(
                key: const Key('shiftDayPrev'),
                tooltip: '前の日',
                onPressed: _listDay > 1 ? () => setState(() => _listDay--) : null,
                icon: const Icon(Icons.chevron_left)),
            Expanded(
              child: Text(_dayTitle(cal[_listDay - 1]),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            ),
            IconButton(
                key: const Key('shiftDayNext'),
                tooltip: '次の日',
                onPressed: _listDay < cal.length ? () => setState(() => _listDay++) : null,
                icon: const Icon(Icons.chevron_right)),
          ]),
          () {
            final d = cal[_listDay - 1];
            return Card(
              color: dayTint(d) ?? Colors.white,
              child: ListTile(
                key: const Key('shiftDayCal'),
                title: Text(d.open ? '開所日' : '休業日',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text([
                  if (d.holidayName != null) d.holidayName!,
                  if (d.event != null) '予定：${d.event}',
                  '出勤 ${workCounts(m, [for (final x in staff) x.id], [d], kinds)[d.day]}人',
                ].join('　')),
                trailing: const Icon(Icons.edit_outlined),
                onTap: () => _editDay(d),
              ),
            );
          }(),
          for (final st in staff)
            () {
              final d = cal[_listDay - 1];
              final c = m.cell(st.id, d.day);
              return ListTile(
                key: Key('shiftDayStaff_${st.id}'),
                title: Text(st.name),
                trailing: Text(
                    c == null ? (d.open ? '出勤' : '—') : cellLabel(c, kinds),
                    style: TextStyle(
                        fontWeight: FontWeight.w700,
                        color: c == null ? AppColors.onSurfaceVariant : AppColors.onSurface)),
                onTap: () => _editCell(st, d),
              );
            }(),
        ] else ...[
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final st in staff)
              ChoiceChip(
                key: Key('shiftPickStaff_${st.id}'),
                label: Text(st.name),
                selected: pick?.id == st.id,
                onSelected: (_) => setState(() => _listStaff = st.id),
              ),
          ]),
          const SizedBox(height: 8),
          if (pick != null)
            for (final d in cal)
              () {
                final c = m.cell(pick.id, d.day);
                return Material(
                  color: dayTint(d) ?? Colors.transparent,
                  child: ListTile(
                    key: Key('shiftStaffDay_${d.day}'),
                    dense: true,
                    title: Text('${_dayTitle(d)}${d.open ? '' : '　休業日'}'),
                    subtitle: d.event == null ? null : Text(d.event!),
                    trailing: Text(
                        c == null ? (d.open ? '出勤' : '—') : cellLabel(c, kinds),
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    onTap: () => _editCell(pick, d),
                  ),
                );
              }(),
        ],
      ],
    );
  }
}

class _CellResult {
  final ShiftCell? cell;
  const _CellResult(this.cell);
}

/// 1 マスを選ぶ（種類・時刻。空にすると開所日は出勤）
class ShiftCellDialog extends StatefulWidget {
  const ShiftCellDialog({
    super.key,
    required this.staffName,
    required this.day,
    required this.initial,
    required this.kinds,
  });

  final String staffName;
  final CalendarDay day;
  final ShiftCell? initial;
  final List<ShiftKind> kinds;

  @override
  State<ShiftCellDialog> createState() => _ShiftCellDialogState();
}

class _ShiftCellDialogState extends State<ShiftCellDialog> {
  late String? _kind = widget.initial?.kind;
  late final TextEditingController _from = TextEditingController(text: widget.initial?.from ?? '');
  late final TextEditingController _to = TextEditingController(text: widget.initial?.to ?? '');
  String? _error;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    super.dispose();
  }

  void _save() {
    final f = _from.text.trim(), t = _to.text.trim();
    final nf = f.isEmpty ? null : normalizeHm(f);
    final nt = t.isEmpty ? null : normalizeHm(t);
    if ((f.isNotEmpty && nf == null) || (t.isNotEmpty && nt == null)) {
      setState(() => _error = '時刻は 9:30 のように入れてください');
      return;
    }
    final c = ShiftCell(kind: _kind, from: nf, to: nt);
    Navigator.pop(context, _CellResult(c.isEmpty ? null : c));
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.day;
    return AlertDialog(
      title: Text('${widget.staffName}　${_dayTitle(d)}'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(d.open ? '開所日（何も選ばなければ出勤）' : '休業日（何も選ばなければ出勤しない）',
                style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
            const SizedBox(height: 8),
            Wrap(spacing: 6, runSpacing: 6, children: [
              ChoiceChip(
                key: const Key('shiftKindClear'),
                label: const Text('なし'),
                selected: _kind == null,
                onSelected: (_) => setState(() => _kind = null),
              ),
              for (final k in widget.kinds)
                ChoiceChip(
                  key: Key('shiftKind_${k.code}'),
                  label: Text(k.key.isEmpty ? k.label : '${k.label}（${k.key}）'),
                  selected: _kind == k.code,
                  onSelected: (_) => setState(() => _kind = k.code),
                ),
            ]),
            const SizedBox(height: 12),
            const Text('時刻（早く帰る日など。入れなくてよい）', style: TextStyle(fontSize: 12)),
            const SizedBox(height: 6),
            Row(children: [
              SizedBox(
                width: 110,
                child: TextField(
                  key: const Key('shiftFrom'),
                  controller: _from,
                  decoration: const InputDecoration(labelText: 'から', hintText: '9:30'),
                  keyboardType: TextInputType.datetime,
                ),
              ),
              const Padding(padding: EdgeInsets.symmetric(horizontal: 8), child: Text('〜')),
              SizedBox(
                width: 110,
                child: TextField(
                  key: const Key('shiftTo'),
                  controller: _to,
                  decoration: const InputDecoration(labelText: 'まで', hintText: '15:00'),
                  keyboardType: TextInputType.datetime,
                  onSubmitted: (_) => _save(),
                ),
              ),
            ]),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, key: const Key('shiftCellError'), style: const TextStyle(color: AppColors.error)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
        FilledButton(key: const Key('shiftCellSave'), onPressed: _save, child: const Text('決める')),
      ],
    );
  }
}

/// 暦の 1 日（開所・休業の切り替えと行事の名前）
class CalendarDayDialog extends StatefulWidget {
  const CalendarDayDialog({super.key, required this.day, required this.year, required this.month});

  final CalendarDay day;
  final int year;
  final int month;

  @override
  State<CalendarDayDialog> createState() => _CalendarDayDialogState();
}

class _CalendarDayDialogState extends State<CalendarDayDialog> {
  late bool _open = widget.day.open;
  late final TextEditingController _event = TextEditingController(text: widget.day.event ?? '');

  @override
  void dispose() {
    _event.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final d = widget.day;
    final svc = ShiftService.instance;
    if (_open != d.open) {
      // ふだんの設定と同じになったら、切り替えを消す（ふだんに戻す）
      await svc.setOpen(widget.year, widget.month, d.day, _open == d.defaultOpen ? null : _open);
    }
    final e = _event.text.trim();
    if (e != (d.event ?? '')) await svc.setEvent(widget.year, widget.month, d.day, e);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.day;
    return AlertDialog(
      title: Text(_dayTitle(d)),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (d.holidayName != null) Text('祝日：${d.holidayName}'),
            Text('ふだんの設定では${d.defaultOpen ? '開所日' : '休業日'}です',
                style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('開所日', key: Key('calSetOpen'))),
                ButtonSegment(value: false, label: Text('休業日', key: Key('calSetClosed'))),
              ],
              selected: {_open},
              onSelectionChanged: (v) => setState(() => _open = v.first),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('calEventField'),
              controller: _event,
              maxLength: ShiftService.maxEventLength,
              decoration: const InputDecoration(labelText: '行事の名前（無ければ空）'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
        FilledButton(key: const Key('calSave'), onPressed: _save, child: const Text('決める')),
      ],
    );
  }
}

/// 職員の並び順（手で並べ替える・登録の順に戻す）
class ShiftOrderDialog extends StatefulWidget {
  const ShiftOrderDialog({super.key, required this.staff});

  final List<Staff> staff;

  @override
  State<ShiftOrderDialog> createState() => _ShiftOrderDialogState();
}

class _ShiftOrderDialogState extends State<ShiftOrderDialog> {
  late final List<Staff> _list = [...widget.staff];

  void _move(int i, int d) {
    final j = i + d;
    if (j < 0 || j >= _list.length) return;
    setState(() {
      final x = _list.removeAt(i);
      _list.insert(j, x);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('職員の並び順'),
      content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: ListView(shrinkWrap: true, children: [
              for (var i = 0; i < _list.length; i++)
                ListTile(
                  key: Key('shiftOrderRow_${_list[i].id}'),
                  dense: true,
                  title: Text(_list[i].name),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                        key: Key('shiftOrderUp_${_list[i].id}'),
                        tooltip: '上へ',
                        onPressed: i == 0 ? null : () => _move(i, -1),
                        icon: const Icon(Icons.arrow_upward)),
                    IconButton(
                        key: Key('shiftOrderDown_${_list[i].id}'),
                        tooltip: '下へ',
                        onPressed: i == _list.length - 1 ? null : () => _move(i, 1),
                        icon: const Icon(Icons.arrow_downward)),
                  ]),
                ),
            ]),
          ),
        ]),
      ),
      actions: [
        TextButton(
          key: const Key('shiftOrderReset'),
          onPressed: () async {
            await SettingsService.instance.updateShift(staffOrder: const []);
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('登録の順に戻す'),
        ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
        FilledButton(
          key: const Key('shiftOrderSave'),
          onPressed: () async {
            await SettingsService.instance.updateShift(staffOrder: [for (final s in _list) s.id]);
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('決める'),
        ),
      ],
    );
  }
}
