import 'dart:async';

// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../data/account_session.dart';
import '../data/staff_session.dart';
import '../models/app_settings.dart';
import '../models/shift.dart';
import '../models/time_punch.dart';
import '../services/settings_service.dart';
import '../services/shift_service.dart';
import '../services/staff_service.dart';
import '../services/time_clock_service.dart';
import '../services/time_sheet_pdf_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_bar_buttons.dart';

typedef TimeSheetPrinter = Future<void> Function(
    List<TimeSheetPrintData> sheets, int year, int month);

TimeSheetMonth _buildMonth({
  required String staffId,
  required String staffName,
  required DateTime month,
  required List<TimePunch> punches,
  required List<TimePunchEdit> edits,
  required AppSettings s,
}) =>
    TimeSheetMonth.build(
      staffId: staffId,
      staffName: staffName,
      year: month.year,
      month: month.month,
      punches: punches,
      edits: edits,
      holidays: s.holidays,
      now: TimeClockService.instance.now(),
      noOutHours: s.noOutHours,
      skewMinutes: s.clockSkewMinutes,
    );

Widget _monthBar(BuildContext context, DateTime month, void Function(int) move,
        {List<Widget> trailing = const []}) =>
    Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      children: [
        IconButton(
            key: const Key('sheetPrevMonth'),
            tooltip: '前の月',
            onPressed: () => move(-1),
            icon: const Icon(Icons.chevron_left)),
        Text('${month.year}年${month.month}月',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        IconButton(
            key: const Key('sheetNextMonth'),
            tooltip: '次の月',
            onPressed: () => move(1),
            icon: const Icon(Icons.chevron_right)),
        ...trailing,
      ],
    );

/// 1 人の月の出勤簿（本人は自分の分、管理者は誰の分でも）。行を押すと直せる
class TimeSheetScreen extends StatefulWidget {
  const TimeSheetScreen({
    super.key,
    required this.staffId,
    required this.staffName,
    this.initialMonth,
    this.printer,
  });

  final String staffId;
  final String staffName;
  final DateTime? initialMonth;

  /// テスト用: 印刷の代わりに呼ぶ
  final TimeSheetPrinter? printer;

  @override
  State<TimeSheetScreen> createState() => _TimeSheetScreenState();
}

class _TimeSheetScreenState extends State<TimeSheetScreen> {
  late DateTime _month;
  StreamSubscription<List<TimePunch>>? _pSub;
  StreamSubscription<List<TimePunchEdit>>? _eSub;
  StreamSubscription<Map<String, StaffPresence>>? _prSub;
  List<TimePunch> _punches = [];
  List<TimePunchEdit> _edits = [];
  StaffPresence? _presence;
  bool _loaded = false;
  String? _error;

  // シフトの予定（シフトを使う設定のときだけ。2026-12-14 段B1）
  StreamSubscription<ShiftMonth>? _shSub;
  StreamSubscription<Map<int, CalendarOverride>>? _calSub;
  ShiftMonth? _shift;
  Map<int, CalendarOverride> _overrides = const {};

  @override
  void initState() {
    super.initState();
    final m = widget.initialMonth ?? TimeClockService.instance.now();
    _month = DateTime(m.year, m.month);
    _open();
    _prSub = TimeClockService.instance.watchPresence().listen((m) {
      if (mounted) setState(() => _presence = m[widget.staffId]);
    }, onError: (Object e) {});
    SettingsService.instance.addListener(_changed);
  }

  @override
  void dispose() {
    _pSub?.cancel();
    _eSub?.cancel();
    _prSub?.cancel();
    _shSub?.cancel();
    _calSub?.cancel();
    SettingsService.instance.removeListener(_changed);
    super.dispose();
  }

  /// 日 → シフトの予定（「休」「有休」「出勤」など。シフトを使わない設定では空）
  Map<int, String> _plans() {
    final s = SettingsService.instance.getSettings();
    final m = _shift;
    if (!s.shiftEnabled || m == null) return const {};
    final cal = buildCalendar(
      year: _month.year,
      month: _month.month,
      openWeekdays: s.openWeekdays,
      holidayClosed: s.holidayClosed,
      holidays: s.holidays,
      overrides: _overrides,
    );
    final kinds = s.shiftKindMap;
    return {
      for (final d in cal) d.day: planLabel(m.cell(widget.staffId, d.day), open: d.open, kinds: kinds),
    };
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _open() {
    _pSub?.cancel();
    _eSub?.cancel();
    _loaded = false;
    _error = null;
    _punches = [];
    _edits = [];
    final svc = TimeClockService.instance;
    void onError(Object e) {
      if (mounted) {
        setState(() {
          _loaded = true;
          _error = '出勤簿を読み込めませんでした。見られるのは本人と管理者だけです。';
        });
      }
    }

    _pSub = svc.watchPunches(_month.year, _month.month, staffId: widget.staffId).listen((l) {
      if (mounted) {
        setState(() {
          _punches = l;
          _loaded = true;
        });
      }
    }, onError: onError);
    _eSub = svc.watchEdits(_month.year, _month.month, staffId: widget.staffId).listen((l) {
      if (mounted) setState(() => _edits = l);
    }, onError: onError);
    _shSub?.cancel();
    _calSub?.cancel();
    _shift = null;
    _overrides = const {};
    if (SettingsService.instance.getSettings().shiftEnabled) {
      // 読めなくても出勤簿はそのまま出す（予定の欄が空になるだけ）
      _shSub = ShiftService.instance.watchShift(_month.year, _month.month).listen((m) {
        if (mounted) setState(() => _shift = m);
      }, onError: (Object e) {});
      _calSub = ShiftService.instance.watchCalendar(_month.year, _month.month).listen((o) {
        if (mounted) setState(() => _overrides = o);
      }, onError: (Object e) {});
    }
  }

  void _move(int d) {
    setState(() => _month = DateTime(_month.year, _month.month + d));
    _open();
  }

  TimeSheetMonth get _sheet => _buildMonth(
        staffId: widget.staffId,
        staffName: widget.staffName,
        month: _month,
        punches: _punches,
        edits: _edits,
        s: SettingsService.instance.getSettings(),
      );

  Future<void> _print(TimeSheetMonth m) async {
    final data = TimeSheetPrintData.from(m,
        facilityName: SettingsService.instance.getSettings().facilityLabel);
    final p = widget.printer ?? TimeSheetPdfService.printSheets;
    await p([data], m.year, m.month);
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = AccountSession.instance.isAdmin;
    final canEdit = TimeClockService.canEdit(widget.staffId);
    final m = _sheet;
    final rows = TimeSheetPrintData.rowsOf(m, forAdmin: isAdmin);
    return Scaffold(
      appBar: AppBar(
        title: Text('出勤簿　${widget.staffName}'),
        actions: [
          AppBarTextButton(
            key: const Key('sheetPrint'),
            onPressed: _loaded && _error == null ? () => _print(m) : null,
            icon: const Icon(Icons.print_outlined),
            label: const Text('印刷'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          _monthBar(context, _month, _move),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
          else if (!_loaded)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
          else ...[
            _totalsCard(m),
            const SizedBox(height: 8),
            if (canEdit)
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Text('押し忘れ・押し間違い・休憩の分・休みは、日付の行を押して直します（直した記録が残ります）',
                    style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
              ),
            _table(rows, canEdit, _plans()),
            const SizedBox(height: 16),
            _editList(m, isAdmin),
          ],
        ],
      ),
    );
  }

  Widget _totalsCard(TimeSheetMonth m) => Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(
            key: const Key('sheetTotals'),
            spacing: 16,
            runSpacing: 4,
            children: [
              for (final t in TimeSheetPrintData.totalsOf(m.totals))
                Text(t, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      );

  static const _widths = <double>[48, 44, 44, 52, 96, 50, 88, 220];

  static const double _planW = 120;

  Widget _table(List<TimeSheetRow> rows, bool canEdit, Map<int, String> plans) {
    Widget cell(String t, double w, {bool bold = false, Color? color, TextAlign align = TextAlign.center}) =>
        SizedBox(
          width: w,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Text(t,
                textAlign: align,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: bold ? FontWeight.w700 : FontWeight.normal,
                    color: color)),
          ),
        );
    final total = _widths.reduce((a, b) => a + b) + (plans.isEmpty ? 0 : _planW);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: total,
        child: Column(
          children: [
            Container(
              color: AppColors.background,
              child: Row(children: [
                for (var i = 0; i < TimeSheetPrintData.headers.length; i++)
                  cell(TimeSheetPrintData.headers[i], _widths[i], bold: true,
                      align: i == 7 ? TextAlign.left : TextAlign.center),
                if (plans.isNotEmpty)
                  cell('シフトの予定', _planW, bold: true, color: AppColors.onSurfaceVariant),
              ]),
            ),
            for (final r in rows)
              Material(
                color: r.holiday || r.sunday
                    ? const Color(0xFFFFEBEE)
                    : r.saturday
                        ? const Color(0xFFE3F2FD)
                        : Colors.transparent,
                child: InkWell(
                  key: Key('sheetRow_${r.dayKey}${r.extra ? '_${r.session?.key}' : ''}'),
                  onTap: canEdit ? () => _openDay(r.day) : null,
                  child: Container(
                    decoration: const BoxDecoration(
                        border: Border(bottom: BorderSide(color: AppColors.divider, width: 0.5))),
                    child: Row(children: [
                      for (var i = 0; i < r.cells.length; i++)
                        cell(r.cells[i], _widths[i],
                            align: i == 7 ? TextAlign.left : TextAlign.center,
                            color: i == 7 && r.cells[i].isNotEmpty
                                ? AppColors.primaryDark
                                : (i == 4 && r.cells[i].startsWith('（') ? AppColors.error : null)),
                      if (plans.isNotEmpty)
                        KeyedSubtree(
                          key: Key('sheetPlan_${r.dayKey}${r.extra ? '_${r.session?.key}' : ''}'),
                          child: cell(r.extra ? '' : (plans[r.day.date.day] ?? ''), _planW,
                              color: AppColors.onSurfaceVariant),
                        ),
                    ]),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _editList(TimeSheetMonth m, bool isAdmin) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('直しの記録', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        if (m.edits.isEmpty)
          const Text('（この月の直しはありません）')
        else
          for (final e in m.edits.reversed)
            ListTile(
              key: Key('sheetEdit_${e.id}'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(e.bySelf ? Icons.person_outline : Icons.admin_panel_settings_outlined),
              title: Text('${TimeSheetPrintData.dayOf(e.workDate)}　'
                  '${TimeSheetPrintData.editWhat(e)}'),
              subtitle: Text('理由：${e.reason}\n'
                  '${e.byStaffName}（${e.bySelf ? '本人' : '管理者'}）・'
                  '${TimeSheetPrintData.editWhen(e.createdAt)}'),
            ),
      ],
    );
  }

  Future<void> _openDay(TimeSheetDay day) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: TimeSheetDayEditor(
          staffId: widget.staffId,
          staffName: widget.staffName,
          day: day,
          presence: _presence,
        ),
      ),
    );
  }
}

/// 1 日の直し（押し忘れを足す・押し間違いを無効にする・休憩の分を直す・休み・有休）。理由が要る
class TimeSheetDayEditor extends StatefulWidget {
  const TimeSheetDayEditor({
    super.key,
    required this.staffId,
    required this.staffName,
    required this.day,
    this.presence,
  });

  final String staffId;
  final String staffName;
  final TimeSheetDay day;
  final StaffPresence? presence;

  @override
  State<TimeSheetDayEditor> createState() => _TimeSheetDayEditorState();
}

class _TimeSheetDayEditorState extends State<TimeSheetDayEditor> {
  EditAction _action = EditAction.addPunch;
  PunchKind _kind = PunchKind.clockIn;
  final _time = TextEditingController();
  bool _nextDay = false;
  String? _target;
  final _minutes = TextEditingController();
  LeaveKind _leave = LeaveKind.off;
  final _reason = TextEditingController();
  String? _error;

  TimeSheetDay get day => widget.day;

  @override
  void initState() {
    super.initState();
    if (day.sessions.isNotEmpty) {
      final s = day.sessions.first;
      _kind = s.inAt == null ? PunchKind.clockIn : (s.outAt == null ? PunchKind.clockOut : PunchKind.clockIn);
      _minutes.text = '${s.breakMinutes}';
      _target = day.sessions.first.key;
    }
    _leave = day.leave == null ? LeaveKind.off : LeaveKind.none;
  }

  @override
  void dispose() {
    _time.dispose();
    _minutes.dispose();
    _reason.dispose();
    super.dispose();
  }

  static DateTime? parseTime(String v, DateTime date, {bool nextDay = false}) {
    final m = RegExp(r'^(\d{1,2})[:：](\d{2})$').firstMatch(v.trim());
    if (m == null) return null;
    final h = int.parse(m[1]!), mi = int.parse(m[2]!);
    if (h > 23 || mi > 59) return null;
    return DateTime(date.year, date.month, date.day + (nextDay ? 1 : 0), h, mi);
  }

  String _eventLabel(DayEvent e) =>
      '${e.kind.label} ${dateKeyOf(e.at) == day.key ? '' : '翌 '}${hmOf(e.at)}${e.added ? '（直しで足した）' : ''}';

  String _sessionLabel(WorkSession s) =>
      '${s.inAt == null ? '（出勤なし）' : hmOf(s.inAt)}〜${TimeSheetPrintData.outLabel(s)}'
      '（休憩 ${s.breakMinutes}分）';

  Future<void> _save() async {
    final reason = _reason.text.trim();
    if (reason.isEmpty) {
      setState(() => _error = '理由を書いてください');
      return;
    }
    late TimePunchEdit draft;
    StaffPresence? presence;
    switch (_action) {
      case EditAction.addPunch:
        final at = parseTime(_time.text, day.date, nextDay: _nextDay);
        if (at == null) {
          setState(() => _error = '時刻を「17:30」の形で入れてください');
          return;
        }
        if (at.isAfter(TimeClockService.instance.now())) {
          setState(() => _error = 'これから先の時刻は入れられません');
          return;
        }
        draft = TimePunchEdit(
          id: '',
          staffId: widget.staffId,
          staffName: widget.staffName,
          workDate: day.key,
          action: EditAction.addPunch,
          punchKind: _kind,
          at: at,
          after: '${_kind.label} ${_nextDay ? '翌 ' : ''}${hmOf(at)} を足す',
          reason: reason,
        );
        // 今の勤務の退勤を足したときは、今日の状態も「退勤済み」にする
        final p = widget.presence;
        if (_kind == PunchKind.clockOut &&
            p != null &&
            p.workDate == day.key &&
            (p.state == PresenceState.working || p.state == PresenceState.onBreak)) {
          presence = p.copyWith(state: PresenceState.done, outAt: at, clearBreak: true);
        }
      case EditAction.voidPunch:
        final e = day.events.where((e) => e.id == _target).firstOrNull;
        if (e == null) {
          setState(() => _error = '無効にする記録を選んでください');
          return;
        }
        draft = TimePunchEdit(
          id: '',
          staffId: widget.staffId,
          staffName: widget.staffName,
          workDate: day.key,
          action: EditAction.voidPunch,
          targetId: e.id,
          targetKind: e.idKind,
          before: _eventLabel(e),
          after: '無効',
          reason: reason,
        );
      case EditAction.setBreak:
        final s = day.sessions.where((s) => s.key == _target).firstOrNull;
        final v = int.tryParse(_minutes.text.trim());
        if (s == null) {
          setState(() => _error = '直す勤務を選んでください');
          return;
        }
        if (v == null || v < 0 || v > TimePunch.maxBreakMinutes) {
          setState(() => _error = '休憩の分を 0〜600 で入れてください');
          return;
        }
        draft = TimePunchEdit(
          id: '',
          staffId: widget.staffId,
          staffName: widget.staffName,
          workDate: day.key,
          action: EditAction.setBreak,
          targetId: s.key,
          targetKind: s.keyKind,
          breakMinutes: v,
          before: '休憩 ${s.breakMinutes}分',
          after: '休憩 $v分',
          reason: reason,
        );
      case EditAction.setLeave:
        draft = TimePunchEdit(
          id: '',
          staffId: widget.staffId,
          staffName: widget.staffName,
          workDate: day.key,
          action: EditAction.setLeave,
          leaveKind: _leave,
          before: day.leave?.label ?? 'なし',
          after: _leave == LeaveKind.none ? 'なし' : _leave.label,
          reason: reason,
        );
    }
    try {
      await TimeClockService.instance.addEdit(draft, presence: presence);
    } on StaffNotSelectedException {
      return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final d = day.date;
    final actions = [
      EditAction.addPunch,
      if (day.events.isNotEmpty) EditAction.voidPunch,
      if (day.sessions.any((s) => s.outAt != null)) EditAction.setBreak,
      EditAction.setLeave,
    ];
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${d.month}月${d.day}日（${TimeSheetMonth.weekdays[d.weekday - 1]}）を直す　${widget.staffName}',
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(
              day.events.isEmpty
                  ? 'この日の記録はありません'
                  : 'この日の記録：${day.events.map(_eventLabel).join('、')}',
              style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final a in actions)
                ChoiceChip(
                  key: Key('editAction_${a.code}'),
                  label: Text(a.label),
                  selected: _action == a,
                  onSelected: (_) => setState(() {
                    _action = a;
                    _error = null;
                    if (a == EditAction.voidPunch) _target = day.events.first.id;
                    if (a == EditAction.setBreak) {
                      final s = day.sessions.firstWhere((s) => s.outAt != null);
                      _target = s.key;
                      _minutes.text = '${s.breakMinutes}';
                    }
                  }),
                ),
            ]),
            const SizedBox(height: 12),
            ..._form(),
            const SizedBox(height: 12),
            TextField(
              key: const Key('editReason'),
              controller: _reason,
              maxLength: TimePunchEdit.maxReason,
              decoration: const InputDecoration(
                  labelText: '理由（必ず書く）', hintText: '例：退勤を押し忘れた'),
            ),
            if (_error != null)
              Text(_error!, key: const Key('editError'), style: const TextStyle(color: AppColors.error)),
            const SizedBox(height: 8),
            Row(children: [
              const Expanded(
                child: Text('直した記録は消せません。誰が・いつ・なぜ直したかが残ります。',
                    style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
              ),
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
              const SizedBox(width: 8),
              FilledButton(key: const Key('editSave'), onPressed: _save, child: const Text('直す')),
            ]),
          ],
        ),
      ),
    );
  }

  List<Widget> _form() {
    switch (_action) {
      case EditAction.addPunch:
        return [
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final k in PunchKind.addable)
              ChoiceChip(
                key: Key('editKind_${k.code}'),
                label: Text(k.label),
                selected: _kind == k,
                onSelected: (_) => setState(() => _kind = k),
              ),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            SizedBox(
              width: 140,
              child: TextField(
                key: const Key('editTime'),
                controller: _time,
                keyboardType: TextInputType.datetime,
                decoration: const InputDecoration(labelText: '時刻', hintText: '17:30'),
              ),
            ),
            const SizedBox(width: 12),
            if (_kind != PunchKind.clockIn)
              Flexible(
                child: CheckboxListTile(
                  key: const Key('editNextDay'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _nextDay,
                  onChanged: (v) => setState(() => _nextDay = v ?? false),
                  title: const Text('次の日の時刻'),
                ),
              ),
          ]),
        ];
      case EditAction.voidPunch:
        return [
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final e in day.events)
              ChoiceChip(
                key: Key('editTarget_${e.id}'),
                label: Text(_eventLabel(e)),
                selected: _target == e.id,
                onSelected: (_) => setState(() => _target = e.id),
              ),
          ]),
        ];
      case EditAction.setBreak:
        return [
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final s in day.sessions.where((s) => s.outAt != null))
              ChoiceChip(
                key: Key('editSession_${s.key}'),
                label: Text(_sessionLabel(s)),
                selected: _target == s.key,
                onSelected: (_) => setState(() {
                  _target = s.key;
                  _minutes.text = '${s.breakMinutes}';
                }),
              ),
          ]),
          const SizedBox(height: 8),
          SizedBox(
            width: 160,
            child: TextField(
              key: const Key('editBreakMinutes'),
              controller: _minutes,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '休憩', suffixText: '分'),
            ),
          ),
        ];
      case EditAction.setLeave:
        return [
          Wrap(spacing: 8, children: [
            for (final k in LeaveKind.values)
              ChoiceChip(
                key: Key('editLeave_${k.code}'),
                label: Text(k == LeaveKind.none ? '休みを外す' : k.label),
                selected: _leave == k,
                onSelected: (_) => setState(() => _leave = k),
              ),
          ]),
        ];
    }
  }
}

/// 管理者: 全員の月の出勤簿の一覧（職員ごとの合計。押すと職員の月の出勤簿）。全員分をまとめて印刷
class TimeSheetAllScreen extends StatefulWidget {
  const TimeSheetAllScreen({super.key, this.initialMonth, this.printer});

  final DateTime? initialMonth;
  final TimeSheetPrinter? printer;

  @override
  State<TimeSheetAllScreen> createState() => _TimeSheetAllScreenState();
}

class _TimeSheetAllScreenState extends State<TimeSheetAllScreen> {
  late DateTime _month;
  StreamSubscription<List<TimePunch>>? _pSub;
  StreamSubscription<List<TimePunchEdit>>? _eSub;
  List<TimePunch> _punches = [];
  List<TimePunchEdit> _edits = [];
  bool _loaded = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final m = widget.initialMonth ?? TimeClockService.instance.now();
    _month = DateTime(m.year, m.month);
    _open();
    SettingsService.instance.addListener(_changed);
    StaffService.instance.addListener(_changed);
  }

  @override
  void dispose() {
    _pSub?.cancel();
    _eSub?.cancel();
    SettingsService.instance.removeListener(_changed);
    StaffService.instance.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _open() {
    _pSub?.cancel();
    _eSub?.cancel();
    _loaded = false;
    _error = null;
    void onError(Object e) {
      if (mounted) {
        setState(() {
          _loaded = true;
          _error = '全員の出勤簿は、管理者が自分の Google アカウントでログインしたときに見られます。';
        });
      }
    }

    _pSub = TimeClockService.instance.watchPunches(_month.year, _month.month).listen((l) {
      if (mounted) {
        setState(() {
          _punches = l;
          _loaded = true;
        });
      }
    }, onError: onError);
    _eSub = TimeClockService.instance.watchEdits(_month.year, _month.month).listen((l) {
      if (mounted) setState(() => _edits = l);
    }, onError: onError);
  }

  void _move(int d) {
    setState(() => _month = DateTime(_month.year, _month.month + d));
    _open();
  }

  /// 在籍中の職員と、在籍終了でもこの月に記録のある職員（名前は記録の写し）
  List<({String id, String name})> get _people {
    final out = <({String id, String name})>[
      for (final s in StaffService.instance.getActiveStaff()) (id: s.id, name: s.name)
    ];
    final ids = out.map((e) => e.id).toSet();
    for (final p in _punches) {
      if (ids.add(p.staffId)) {
        out.add((id: p.staffId, name: StaffService.instance.getById(p.staffId)?.name ?? p.staffName));
      }
    }
    for (final e in _edits) {
      if (ids.add(e.staffId)) {
        out.add((id: e.staffId, name: StaffService.instance.getById(e.staffId)?.name ?? e.staffName));
      }
    }
    return out;
  }

  List<TimeSheetMonth> get _sheets {
    final s = SettingsService.instance.getSettings();
    return [
      for (final p in _people)
        _buildMonth(
            staffId: p.id, staffName: p.name, month: _month, punches: _punches, edits: _edits, s: s)
    ];
  }

  Future<void> _printAll(List<TimeSheetMonth> sheets) async {
    final f = SettingsService.instance.getSettings().facilityLabel;
    final data = [for (final m in sheets) TimeSheetPrintData.from(m, facilityName: f)];
    final p = widget.printer ?? TimeSheetPdfService.printSheets;
    await p(data, _month.year, _month.month);
  }

  @override
  Widget build(BuildContext context) {
    final sheets = _sheets;
    return Scaffold(
      appBar: AppBar(
        title: const Text('全員の出勤簿'),
        actions: [
          AppBarTextButton(
            key: const Key('sheetPrintAll'),
            onPressed: _loaded && _error == null ? () => _printAll(sheets) : null,
            icon: const Icon(Icons.print_outlined),
            label: const Text('全員分を印刷'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          _monthBar(context, _month, _move),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
          else if (!_loaded)
            const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
          else
            for (final m in sheets) _row(m),
        ],
      ),
    );
  }

  Widget _row(TimeSheetMonth m) {
    final t = m.totals;
    final marks = [
      if (t.noOutCount > 0) '退勤なし ${t.noOutCount}回',
      if (t.editCount > 0) '直した ${t.editCount}回',
      if (t.selfEditCount > 0) '本人が直した ${t.selfEditCount}回',
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        key: Key('sheetAll_${m.staffId}'),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => TimeSheetScreen(
                staffId: m.staffId,
                staffName: m.staffName,
                initialMonth: _month,
                printer: widget.printer),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(
                  child: Text(m.staffName,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
                const Icon(Icons.chevron_right),
              ]),
              Wrap(spacing: 14, runSpacing: 2, children: [
                Text('出勤 ${t.workDays}日'),
                Text('働いた時間 ${minutesLabel(t.workedMinutes)}'),
                Text('休憩 ${minutesLabel(t.breakMinutes)}'),
                Text('休み ${t.offDays}日・有休 ${t.paidDays}日'),
              ]),
              if (marks.isNotEmpty)
                Text(marks.join('・'), style: const TextStyle(color: AppColors.primaryDark)),
            ],
          ),
        ),
      ),
    );
  }
}
