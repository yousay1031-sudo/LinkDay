// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/staff_session.dart';
import '../models/attendance_record.dart';
import '../models/customer.dart';
import '../models/driving_log.dart';
import '../models/weekly_schedule.dart';
import '../services/attendance_service.dart';
import '../services/customer_service.dart';
import '../services/driving_log_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/settings_service.dart';
import '../services/staff_service.dart';
import '../services/weekly_schedule_service.dart';
import '../theme/app_theme.dart';
import '../widgets/select_chip.dart';

/// その日の児童の様子（乗る児童の下書き・選ぶ候補に使う。保存しない）
class DrivingDayInfo {
  DrivingDayInfo(this.date);

  final DateTime date;

  bool get _isToday {
    final t = PickupConfirmService.instance.today;
    return t.year == date.year && t.month == date.month && t.day == date.day;
  }

  List<ScheduleEntry> get _entries =>
      WeeklyScheduleService.instance.getAllEntriesForDate(date);

  /// その日の予定がお休み
  Set<String> get cancelled => {
        for (final e in _entries)
          if (e.status == ScheduleStatus.cancelled) e.customerId
      };

  /// その日の利用予定（お休みを除く）
  List<String> get scheduledIds => [
        for (final e in _entries)
          if (e.status != ScheduleStatus.cancelled) e.customerId
      ];

  List<AttendanceRecord> get _records =>
      AttendanceService.instance.getRecordsByDate(date);

  /// 出席の記録で在室中
  List<String> get presentIds => [
        for (final r in _records)
          if (r.status == AttendanceStatus.present) r.customerId
      ];

  /// 出席の記録で欠席
  Set<String> get absent => {
        for (final r in _records)
          if (r.status == AttendanceStatus.absent) r.customerId
      };

  /// 当日の確認で中止（今日だけ）
  Set<String> get confirmCancelled => _isToday
      ? {for (final c in PickupConfirmService.instance.cancelledToday) c.customerId}
      : const {};

  /// その日のお迎え先が「お迎えなし」
  Set<String> noPickupOf(Iterable<String> ids) {
    final out = <String>{};
    final entries = _entries;
    for (final id in ids) {
      final c = CustomerService.instance.getCustomerById(id);
      if (c == null) continue;
      ScheduleEntry? e;
      for (final x in entries) {
        if (x.customerId == id) e = x;
      }
      if (WeeklyScheduleService.instance.pickupFor(c, e, date).isNone) out.add(id);
    }
    return out;
  }

  /// 帰社の画面の下書き（案B）
  List<RiderDraft> draft(List<LogRider> planned, DrivingKind kind) =>
      DrivingLogService.draftRiders(
        planned,
        kind: kind,
        cancelled: cancelled,
        confirmCancelled: confirmCancelled,
        absent: absent,
        noPickup: kind == DrivingKind.pickup
            ? noPickupOf(planned.map((r) => r.customerId))
            : const {},
      );

  static String nameOf(String id) =>
      CustomerService.instance.getCustomerById(id)?.name ?? '';

  /// 乗せる児童を選ぶ候補: 在室中 → その日の利用予定（重ならないように）
  List<({LogRider rider, String group})> candidates() {
    final seen = <String>{};
    final out = <({LogRider rider, String group})>[];
    void add(String id, String group) {
      final name = nameOf(id);
      if (name.isEmpty || !seen.add(id)) return;
      out.add((rider: LogRider(customerId: id, name: name), group: group));
    }

    for (final id in presentIds) {
      add(id, '在室中');
    }
    for (final id in scheduledIds) {
      add(id, '今日の予定');
    }
    return out;
  }
}

/// 乗った（乗せる）児童のチェックの一覧。下に「ほかの児童を探して足す」
class RiderChecklist extends StatefulWidget {
  const RiderChecklist({
    super.key,
    required this.entries,
    required this.onChanged,
    this.keyPrefix = 'rider',
  });

  /// 並べる児童（最初のチェックと、外した理由・まとまりの名前）
  final List<({LogRider rider, bool checked, String? note})> entries;

  /// チェックの付いた児童（並びのまま）
  final ValueChanged<List<LogRider>> onChanged;
  final String keyPrefix;

  @override
  State<RiderChecklist> createState() => _RiderChecklistState();
}

class _RiderChecklistState extends State<RiderChecklist> {
  late final List<({LogRider rider, String? note})> _rows = [
    for (final e in widget.entries) (rider: e.rider, note: e.note)
  ];
  late final Set<String> _on = {
    for (final e in widget.entries)
      if (e.checked) e.rider.customerId
  };

  void _emit() => widget.onChanged([
        for (final r in _rows)
          if (_on.contains(r.rider.customerId)) r.rider
      ]);

  Future<void> _addOther() async {
    final picked = await showDialog<LogRider>(
      context: context,
      builder: (_) => _RiderSearchDialog(
          exclude: {for (final r in _rows) r.rider.customerId}),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _rows.add((rider: picked, note: '足した児童'));
      _on.add(picked.customerId);
    });
    _emit();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.keyPrefix;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_rows.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('児童がいません。下の「ほかの児童を探して足す」で足せます。',
                style: TextStyle(color: AppColors.onSurfaceVariant)),
          ),
        for (final r in _rows)
          CheckboxListTile(
            key: Key('${p}_${r.rider.customerId}'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _on.contains(r.rider.customerId),
            title: Text(r.rider.name),
            subtitle: r.note == null
                ? null
                : Text(r.note!,
                    style: const TextStyle(
                        fontSize: 12, color: AppColors.onSurfaceVariant)),
            onChanged: (v) {
              setState(() => v == true
                  ? _on.add(r.rider.customerId)
                  : _on.remove(r.rider.customerId));
              _emit();
            },
          ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: Key('${p}AddOther'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: _addOther,
            icon: const Icon(Icons.person_search, size: 20),
            label: const Text('ほかの児童を探して足す'),
          ),
        ),
      ],
    );
  }
}

/// 在籍中の児童を名前で探して 1 人選ぶ
class _RiderSearchDialog extends StatefulWidget {
  const _RiderSearchDialog({required this.exclude});
  final Set<String> exclude;

  @override
  State<_RiderSearchDialog> createState() => _RiderSearchDialogState();
}

class _RiderSearchDialogState extends State<_RiderSearchDialog> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final all = CustomerService.instance.getAllCustomers()
      ..sort((a, b) => a.name.compareTo(b.name));
    bool hit(Customer c) {
      final q = _q.trim();
      if (q.isEmpty) return true;
      return c.name.contains(q) || c.nameKana.contains(q);
    }

    final list = [
      for (final c in all)
        if (!widget.exclude.contains(c.id) && hit(c)) c
    ];
    return AlertDialog(
      title: const Text('児童を探す'),
      content: SizedBox(
        width: 420,
        height: 420,
        child: Column(
          children: [
            TextField(
              key: const Key('riderSearchField'),
              autofocus: true,
              decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search), hintText: '名前・ふりがな'),
              onChanged: (v) => setState(() => _q = v),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: list.isEmpty
                  ? const Center(child: Text('見つかりません'))
                  : ListView(
                      children: [
                        for (final c in list)
                          ListTile(
                            key: Key('riderSearch_${c.id}'),
                            title: Text(c.name),
                            onTap: () => Navigator.of(context)
                                .pop(LogRider(customerId: c.id, name: c.name)),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('やめる')),
      ],
    );
  }
}

/// メーターの数字を確かめる。前回より小さい・差が大きすぎるときは確かめる画面を出す。
/// 「このまま保存」なら true、「入れ直す」なら false
Future<bool> confirmOdometer(BuildContext context,
    {required int? prev, required int value}) async {
  final jump = SettingsService.instance.getSettings().odometerJumpKm;
  final issue = DrivingLog.check(prev, value, jump);
  if (issue == OdometerIssue.none) return true;
  final text = issue == OdometerIssue.smaller
      ? '前回 ${DrivingLog.num3(prev)} より小さい数字です（${DrivingLog.num3(value)}）。\n'
          'メーターを交換したときなどは、このまま保存できます。'
      : '前回 ${DrivingLog.num3(prev)} から ${DrivingLog.num3(value - prev!)} km です。'
          '$jump km を超えています。\n数字を確かめてください。';
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: Key(issue == OdometerIssue.smaller ? 'odometerSmaller' : 'odometerTooLarge'),
      title: Text(issue == OdometerIssue.smaller ? '前回より小さい数字です' : '走った距離が長すぎます'),
      content: Text(text),
      actions: [
        TextButton(
          key: const Key('odometerRetry'),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('入れ直す'),
        ),
        TextButton(
          key: const Key('odometerKeep'),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('このまま保存'),
        ),
      ],
    ),
  );
  return ok == true;
}

/// メーターの数字の入力欄（数字だけ）
class OdometerField extends StatelessWidget {
  const OdometerField(
      {super.key, required this.controller, required this.label, this.onChanged});
  final TextEditingController controller;
  final String label;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(7),
        ],
        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
        decoration: InputDecoration(labelText: label, suffixText: 'km'),
        onChanged: onChanged,
      );
}

/// 「12/14（月）」
String drivingDateLabel(DateTime d) {
  const w = ['月', '火', '水', '木', '金', '土', '日'];
  return '${d.month}/${d.day}（${w[d.weekday - 1]}）';
}

/// 状態の小さな印
Widget drivingStateChip(DrivingLog log, {Key? key}) {
  final (text, color) = switch (log.state) {
    DrivingState.notStarted => ('出発前', AppColors.onSurfaceVariant),
    DrivingState.running => ('運行中', AppColors.info),
    DrivingState.returned => ('帰社済み', AppColors.success),
    DrivingState.voided => ('取り消し', AppColors.onSurfaceVariant),
  };
  return drivingTag(text, color, key: key);
}

Widget drivingTag(String text, Color color, {Key? key}) => Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(text,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
    );

/// 行を直す画面（運転した人・出発・帰社・メーター・乗った児童・備考・取り消し）。
/// 直しの記録と一緒に保存する。保存したら直したあとの行を返す
class DrivingLogEditDialog extends StatefulWidget {
  const DrivingLogEditDialog({super.key, required this.log, this.odometer});

  final DrivingLog log;

  /// その車の前回の数字（この行のものなら、直したときに合わせる）
  final VehicleOdometer? odometer;

  @override
  State<DrivingLogEditDialog> createState() => _DrivingLogEditDialogState();
}

class _DrivingLogEditDialogState extends State<DrivingLogEditDialog> {
  late final DrivingLog _log = widget.log;
  late String? _driverId = _log.driverStaffId;
  late String _driverName = _log.driverName;
  late final _dep = TextEditingController(text: DrivingLog.hm(_log.departedAt));
  late final _ret = TextEditingController(text: DrivingLog.hm(_log.returnedAt));
  late final _odo = TextEditingController(text: _log.odometer?.toString() ?? '');
  late final _prev = TextEditingController(text: _log.prevOdometer?.toString() ?? '');
  late final _note = TextEditingController(text: _log.note);
  final _reason = TextEditingController();
  late List<LogRider> _riders = [..._log.riders];
  late bool _voided = _log.voided;
  String? _error;
  bool _saving = false;
  late final Future<List<DrivingLogEdit>> _edits =
      DrivingLogService.instance.loadEdits(_log.id).catchError((_) => <DrivingLogEdit>[]);

  @override
  void dispose() {
    for (final c in [_dep, _ret, _odo, _prev, _note, _reason]) {
      c.dispose();
    }
    super.dispose();
  }

  DateTime? _time(String text, {required String what}) {
    final t = text.trim();
    if (t.isEmpty) return null;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(t);
    final h = m == null ? -1 : int.parse(m.group(1)!);
    final mi = m == null ? -1 : int.parse(m.group(2)!);
    if (h < 0 || h > 23 || mi < 0 || mi > 59) {
      throw FormatException('$whatの時刻は「16:05」の形で入れてください');
    }
    final d = _log.date;
    return DateTime(d.year, d.month, d.day, h, mi);
  }

  Future<void> _save() async {
    setState(() => _error = null);
    DateTime? dep, ret;
    try {
      dep = _time(_dep.text, what: '出発');
      ret = _time(_ret.text, what: '帰社');
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    final odo = int.tryParse(_odo.text.trim());
    final prev = int.tryParse(_prev.text.trim());
    if (ret != null && dep == null) {
      setState(() => _error = '帰社を入れるときは、出発も入れてください');
      return;
    }
    if (ret != null && odo == null) {
      setState(() => _error = '帰社を入れるときは、メーターの数字も入れてください');
      return;
    }
    if (dep != null && ret != null && ret.isBefore(dep)) {
      setState(() => _error = '帰社が出発より前になっています');
      return;
    }
    if (_riders.length > DrivingLog.maxRiders) {
      setState(() => _error = '乗った児童は ${DrivingLog.maxRiders} 人までです');
      return;
    }
    // 取り消しの印を付けたときは、数字が気になっても確かめない
    if (!_voided && odo != null && odo != _log.odometer) {
      if (!await confirmOdometer(context, prev: prev, value: odo)) return;
    }
    final after = _log.copyWith(
      driverStaffId: _driverId,
      driverName: _driverName,
      departedAt: dep,
      returnedAt: ret,
      odometer: odo,
      prevOdometer: prev,
      riders: _riders,
      note: _note.text.trim().length > DrivingLog.maxNote
          ? _note.text.trim().substring(0, DrivingLog.maxNote)
          : _note.text.trim(),
      voided: _voided,
    );
    if (_log.changesTo(after).isEmpty) {
      if (mounted) Navigator.of(context).pop();
      return;
    }
    setState(() => _saving = true);
    try {
      final next = await DrivingLogService.instance.edit(_log, after,
          reason: _reason.text, currentOdometer: widget.odometer);
      if (mounted) Navigator.of(context).pop(next);
    } on StaffNotSelectedException {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '担当者を選ぶと保存できます';
        });
      }
    }
  }

  Widget _driverField() {
    final staff = StaffService.instance.getActiveStaff();
    final known = staff.any((s) => s.id == _driverId);
    const other = '__other';
    final value = known ? _driverId! : other;
    return DropdownButtonFormField<String>(
      key: const Key('driveEditDriver'),
      initialValue: value,
      isExpanded: true,
      decoration: const InputDecoration(labelText: '運転した人'),
      items: [
        DropdownMenuItem(
            value: other,
            child: Text(_driverName.isEmpty ? '（入っていません）' : _driverName)),
        for (final s in staff) DropdownMenuItem(value: s.id, child: Text(s.name)),
      ],
      onChanged: (v) {
        if (v == null || v == other) return;
        final s = staff.firstWhere((x) => x.id == v);
        setState(() {
          _driverId = s.id;
          _driverName = s.name;
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final candidates = <({LogRider rider, bool checked, String? note})>[
      for (final r in _log.riders) (rider: r, checked: true, note: null),
      for (final r in _log.planned)
        if (!_log.riders.any((x) => x.customerId == r.customerId))
          (rider: r, checked: false, note: '計画にいた児童'),
    ];
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Text('${drivingDateLabel(_log.date)}　${_log.title}を直す',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _driverField(),
                    const SizedBox(height: 8),
                    Row(children: [
                      Expanded(
                        child: TextField(
                          key: const Key('driveEditDeparted'),
                          controller: _dep,
                          decoration: const InputDecoration(
                              labelText: '出発', hintText: '16:05'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          key: const Key('driveEditReturned'),
                          controller: _ret,
                          decoration: const InputDecoration(
                              labelText: '帰社', hintText: '17:10'),
                        ),
                      ),
                    ]),
                    const SizedBox(height: 8),
                    OdometerField(
                        key: const Key('driveEditOdometer'),
                        controller: _odo,
                        label: 'メーター（帰社のとき）'),
                    const SizedBox(height: 8),
                    OdometerField(
                        key: const Key('driveEditPrev'),
                        controller: _prev,
                        label: '前回の数字'),
                    const SizedBox(height: 12),
                    const Text('乗った児童',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    RiderChecklist(
                      keyPrefix: 'driveEditRider',
                      entries: candidates,
                      onChanged: (v) => _riders = v,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('driveEditNote'),
                      controller: _note,
                      maxLength: DrivingLog.maxNote,
                      decoration: const InputDecoration(labelText: '備考'),
                    ),
                    SwitchListTile(
                      key: const Key('driveEditVoided'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('この行を取り消す'),
                      subtitle: const Text('印刷とキロ数の合計に入れません。行は消えずに残ります。'),
                      value: _voided,
                      onChanged: (v) => setState(() => _voided = v),
                    ),
                    TextField(
                      key: const Key('driveEditReason'),
                      controller: _reason,
                      maxLength: DrivingLogEdit.maxReason,
                      decoration: const InputDecoration(
                          labelText: '直した理由（なくてもかまいません）'),
                    ),
                    _EditHistory(edits: _edits),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(_error!,
                            key: const Key('driveEditError'),
                            style: const TextStyle(color: AppColors.error)),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    child: const Text('やめる'),
                  ),
                  FilledButton(
                    key: const Key('driveEditSave'),
                    style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                    onPressed: _saving ? null : _save,
                    child: const Text('直して保存'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 直しの記録（新しい順）。見るだけ
class _EditHistory extends StatelessWidget {
  const _EditHistory({required this.edits});
  final Future<List<DrivingLogEdit>> edits;

  @override
  Widget build(BuildContext context) => FutureBuilder<List<DrivingLogEdit>>(
        future: edits,
        builder: (context, snap) {
          final list = snap.data ?? const [];
          if (list.isEmpty) return const SizedBox.shrink();
          String at(DateTime? t) => t == null
              ? ''
              : '${t.month}/${t.day} ${DrivingLog.hm(t)}';
          return ExpansionTile(
            key: const Key('driveEditHistory'),
            tilePadding: EdgeInsets.zero,
            title: Text('直しの記録（${list.length}件）'),
            children: [
              for (final e in list)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      [
                        '${at(e.at)}　${e.staffName}',
                        for (final c in e.changes)
                          '・${c.label}: ${c.before.isEmpty ? '（なし）' : c.before} → '
                              '${c.after.isEmpty ? '（なし）' : c.after}',
                        if (e.reason.isNotEmpty) '理由: ${e.reason}',
                      ].join('\n'),
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ),
            ],
          );
        },
      );
}

/// 車を選ぶ（設定の車の名前）
class VehicleChoice extends StatelessWidget {
  const VehicleChoice({super.key, required this.selected, required this.onSelected});
  final int? selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final s = SettingsService.instance.getSettings();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < s.vehicleCount && i < s.vehicleNames.length; i++)
          SelectChip(
            key: Key('driveVehicle_$i'),
            label: s.vehicleNames[i],
            selected: selected == i,
            onSelected: (_) => onSelected(i),
          ),
      ],
    );
  }
}
