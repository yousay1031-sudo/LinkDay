// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../data/day_ticker.dart';
import '../data/staff_session.dart';
import '../models/app_settings.dart';
import '../models/customer.dart';
import '../models/school_timetable.dart';
import '../services/customer_service.dart';
import '../services/school_service.dart';
import '../services/settings_service.dart';
import '../services/timetable_service.dart';
import '../theme/app_theme.dart';
import '../widgets/standard_density.dart';
import '../widgets/clock_time_picker.dart';
import '../widgets/motion/success_feedback.dart';
import '../widgets/select_chip.dart';

/// 学校の下校時刻（段2。2026-12-05）
///
/// - 全体の「下校から何分後に迎えに行くか」（最初は 10 分）
/// - 学校の一覧: 登録した学校と、児童に入っている学校名（まだ登録していなければ「未登録」）。
///   押すと登録して、学校ごとの表（[SchoolEditScreen]）を開く
class SchoolTimesScreen extends StatelessWidget {
  const SchoolTimesScreen({super.key});

  @override
  Widget build(BuildContext context) => StandardDensity(child: Builder(builder: _build));

  Widget _build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('学校の下校時刻')),
      body: ListenableBuilder(
        listenable: Listenable.merge(
            [SchoolService.instance, SettingsService.instance, CustomerService.instance]),
        builder: (context, _) {
          final names = SchoolService.instance.allSchoolNames();
          final offset = SettingsService.instance.getSettings().pickupAfterDismissalMinutes;
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _OffsetCard(offset: offset),
                  const SizedBox(height: 16),
                  Row(children: [
                    const Expanded(
                      child: Text('学校',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    ),
                    OutlinedButton.icon(
                      key: const Key('schoolAdd'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                      icon: const Icon(Icons.add),
                      label: const Text('学校を足す'),
                      onPressed: () => _addSchool(context),
                    ),
                  ]),
                  const SizedBox(height: 4),
                  const Text(
                    '児童に入っている学校は、はじめから一覧に出ます。押すと、下校の型ごとの時刻を入れられます。',
                    style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  if (names.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Text('まだ学校がありません。「学校を足す」か、顧客の編集で学校を入れてください。'),
                    ),
                  for (final n in names) _SchoolRow(name: n),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  static Future<void> _addSchool(BuildContext context) async {
    final name = await askText(context, title: '学校を足す', label: '学校名');
    if (name == null || !context.mounted) return;
    await openSchool(context, name);
  }

  /// 学校を登録して（まだなら）、表を開く
  static Future<void> openSchool(BuildContext context, String name) async {
    SchoolTimetable s;
    try {
      s = await SchoolService.instance.ensure(name);
    } on StaffNotSelectedException {
      return;
    }
    if (!context.mounted) return;
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => SchoolEditScreen(schoolId: s.id)));
  }
}

/// 下校時刻・迎えに行くまでの分を直したあと（時間割の入力で入れた先の予定を直すか聞く）
Future<void> afterSchoolTimesChanged(BuildContext context, {String? schoolName}) async {
  final today = DayTicker.instance.today;
  final list = await TimetableService.instance
      .futureTypeChoices(today: today, schoolName: schoolName);
  if (list.isEmpty || !context.mounted) return;
  final days = {for (final (d, _, _) in list) d}.length;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      key: const Key('schoolReapplyAsk'),
      title: const Text('入っている予定の時刻も直しますか'),
      content: Text('今日より先の $days 日分に、時間割の入力で入れたお迎えの時刻があります'
          '${schoolName == null ? '' : '（$schoolName）'}。新しい下校時刻で直しますか。'
          '\n手で入れた時刻は直しません。今日と今日より前の日も直しません。'),
      actions: [
        TextButton(
          key: const Key('schoolReapplyNo'),
          style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('直さない'),
        ),
        FilledButton(
          key: const Key('schoolReapplyYes'),
          style: FilledButton.styleFrom(minimumSize: const Size(64, 48)),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('直す'),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  try {
    final r = await TimetableService.instance
        .reapplyFuture(today: today, schoolName: schoolName);
    if (!context.mounted) return;
    showSuccessSnack(context,
        '先の予定の時刻を直しました（対象 ${r.applied.length}名${r.byHand.isEmpty ? '' : '・手で入れた時刻と保護者の申請の時刻の ${r.byHand.length}名は直していません'}）');
  } on StaffNotSelectedException {
    return;
  }
}

/// 文字を 1 つ入れてもらう（空なら null）
Future<String?> askText(BuildContext context,
    {required String title, required String label, String initial = ''}) async {
  final v = await showDialog<String>(
    context: context,
    builder: (_) => _AskTextDialog(title: title, label: label, initial: initial),
  );
  final t = v?.trim() ?? '';
  return t.isEmpty ? null : t;
}

class _AskTextDialog extends StatefulWidget {
  const _AskTextDialog({required this.title, required this.label, required this.initial});
  final String title;
  final String label;
  final String initial;

  @override
  State<_AskTextDialog> createState() => _AskTextDialogState();
}

class _AskTextDialogState extends State<_AskTextDialog> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          key: const Key('askTextField'),
          controller: _ctrl,
          autofocus: true,
          decoration: InputDecoration(labelText: widget.label),
          onSubmitted: (t) => Navigator.of(context).pop(t),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('やめる'),
          ),
          FilledButton(
            key: const Key('askTextOk'),
            style: FilledButton.styleFrom(minimumSize: const Size(64, 48)),
            onPressed: () => Navigator.of(context).pop(_ctrl.text),
            child: const Text('決める'),
          ),
        ],
      );
}

class _OffsetCard extends StatelessWidget {
  const _OffsetCard({required this.offset});
  final int offset;

  @override
  Widget build(BuildContext context) {
    const r = AppSettings.pickupAfterDismissalRange;
    Future<void> change(int v) async {
      try {
        await SettingsService.instance.updatePickupAfterDismissal(v);
      } on StaffNotSelectedException {
        return;
      }
      if (!context.mounted) return;
      showSuccessSnack(context, '下校から迎えに行くまでを $v 分にしました');
      await afterSchoolTimesChanged(context);
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('下校から何分後に迎えに行くか（全体）',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            const Text(
              'お迎えの時刻 = 下校時刻 + この分。学校ごとに変えるときは、その学校の表で変えます。',
              style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
            ),
            _Stepper(
              idPrefix: 'schoolGlobalOffset',
              value: offset,
              range: r,
              onChanged: change,
            ),
          ],
        ),
      ),
    );
  }
}

/// − と ＋ で分を変える行（押せる範囲 48）
class _Stepper extends StatelessWidget {
  const _Stepper({
    required this.idPrefix,
    required this.value,
    required this.range,
    required this.onChanged,
  });
  final String idPrefix;
  final int value;
  final ({int min, int max, int step}) range;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(children: [
        IconButton(
          key: Key('${idPrefix}Minus'),
          icon: const Icon(Icons.remove_circle_outline),
          tooltip: '${range.step}分 減らす',
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: value - range.step >= range.min ? () => onChanged(value - range.step) : null,
        ),
        Text('$value 分',
            key: Key('${idPrefix}Value'),
            style: const TextStyle(
                fontSize: 18, fontWeight: FontWeight.w700, color: AppColors.primary)),
        IconButton(
          key: Key('${idPrefix}Plus'),
          icon: const Icon(Icons.add_circle_outline),
          tooltip: '${range.step}分 増やす',
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: value + range.step <= range.max ? () => onChanged(value + range.step) : null,
        ),
      ]);
}

class _SchoolRow extends StatelessWidget {
  const _SchoolRow({required this.name});
  final String name;

  @override
  Widget build(BuildContext context) {
    final s = SchoolService.instance.byName(name);
    final kids = SchoolService.instance.childrenOf(name);
    String sub;
    if (s == null) {
      sub = '児童 $kids名・未登録（押すと登録して時刻を入れます）';
    } else {
      final filled = s.types.where((t) => s.bands.every((b) => b.times[t.id] != null)).length;
      sub = '児童 $kids名・型 ${s.types.length}（時刻の入った型 $filled）'
          '${s.bands.length > 1 ? '・学年のまとまり ${s.bands.length}' : ''}'
          '${s.offsetMinutes != null ? '・迎えに行くまで ${s.offsetMinutes}分' : ''}';
    }
    return Card(
      key: ValueKey('schoolRow_$name'),
      child: ListTile(
        minTileHeight: 56,
        leading: Icon(s == null ? Icons.add_business_outlined : Icons.school_outlined,
            color: s == null ? AppColors.onSurfaceVariant : AppColors.primary),
        title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(sub, style: const TextStyle(fontSize: 12)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => SchoolTimesScreen.openSchool(context, name),
      ),
    );
  }
}

/// 1 校の表（下校の型・学年のまとまり・型ごとの下校時刻・迎えに行くまでの分）
class SchoolEditScreen extends StatelessWidget {
  const SchoolEditScreen({super.key, required this.schoolId});
  final String schoolId;

  // 状態（とダイアログを開く context）を、密度を詰めない Theme の下に置く
  @override
  Widget build(BuildContext context) => StandardDensity(child: _SchoolEditPage(schoolId: schoolId));
}

class _SchoolEditPage extends StatefulWidget {
  const _SchoolEditPage({required this.schoolId});
  final String schoolId;

  @override
  State<_SchoolEditPage> createState() => _SchoolEditScreenState();
}

class _SchoolEditScreenState extends State<_SchoolEditPage> {
  late SchoolTimetable _s;
  late SchoolTimetable _saved;

  @override
  void initState() {
    super.initState();
    _s = _saved = SchoolService.instance.byId(widget.schoolId)!;
  }

  bool get _dirty =>
      !_mapEquals(_s.toFirestoreData(), _saved.toFirestoreData());

  static bool _mapEquals(Map<String, dynamic> a, Map<String, dynamic> b) =>
      a.toString() == b.toString();

  int get _global => SettingsService.instance.getSettings().pickupAfterDismissalMinutes;

  Future<void> _save() async {
    final timesChanged = _s.offsetMinutes != _saved.offsetMinutes ||
        _s.bands.toString() != _saved.bands.toString() ||
        _timesOf(_s) != _timesOf(_saved);
    try {
      await SchoolService.instance.save(_s);
    } on StaffNotSelectedException {
      return;
    }
    if (!mounted) return;
    setState(() => _saved = _s);
    showSuccessSnack(context, '${_s.name} の下校時刻を保存しました');
    if (timesChanged) {
      await afterSchoolTimesChanged(context, schoolName: _s.name);
    }
  }

  static String _timesOf(SchoolTimetable s) => [
        for (final b in s.bands) '${b.id}:${b.grades.join(',')}:${(b.times.entries.toList()..sort((x, y) => x.key.compareTo(y.key))).map((e) => '${e.key}=${e.value}').join(',')}'
      ].join('|');

  Future<void> _renameType(DismissalType t) async {
    final n = await askText(context, title: '型の名前を変える', label: '型の名前', initial: t.name);
    if (n == null) return;
    setState(() => _s = _s.copyWith(types: [
          for (final x in _s.types) x.id == t.id ? x.rename(n) : x,
        ]));
  }

  Future<void> _addType() async {
    final n = await askText(context, title: '型を足す', label: '型の名前（例: 短縮・午前授業・部活あり）');
    if (n == null) return;
    setState(() => _s = _s.copyWith(
        types: [..._s.types, DismissalType(id: _s.newTypeId(), name: n)]));
  }

  Future<void> _renameBand(GradeBand b) async {
    final n = await askText(context, title: 'まとまりの名前を変える', label: '名前（例: 低学年）', initial: b.name);
    if (n == null) return;
    _putBand(b.copyWith(name: n));
  }

  void _addBand() {
    final id = _s.newBandId();
    setState(() => _s = _s.copyWith(bands: [
          ..._s.bands,
          GradeBand(id: id, name: 'まとまり ${_s.bands.length + 1}', grades: const [], times: const {}),
        ]));
  }

  void _removeBand(GradeBand b) =>
      setState(() => _s = _s.copyWith(bands: [for (final x in _s.bands) if (x.id != b.id) x]));

  void _putBand(GradeBand b) =>
      setState(() => _s = _s.copyWith(bands: [for (final x in _s.bands) x.id == b.id ? b : x]));

  Future<void> _pickTime(GradeBand b, DismissalType t) async {
    final r = await showClockTimePicker(
      context,
      title: '${t.name}の下校時刻',
      initial: b.times[t.id],
      help: '${_s.name}・${_bandTitle(b)}。空にすると、時間割の入力でこの型を選べなくなります。',
    );
    if (r == null) return;
    _putBand(b.withTime(t.id, r.time));
  }

  String _bandTitle(GradeBand b) {
    if (_s.bands.length == 1) return b.name.isEmpty ? '全学年' : b.name;
    if (identical(b, _s.bands.first) || b.id == _s.bands.first.id) {
      return '${b.name}（ほかの学年すべて）';
    }
    return '${b.name}（${b.grades.isEmpty ? '学年を選んでください' : b.grades.join('・')}）';
  }

  @override
  Widget build(BuildContext context) {
    final own = _s.offsetMinutes != null;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final leave = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('保存していない変更があります'),
            content: const Text('保存せずに戻りますか。'),
            actions: [
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('続ける'),
              ),
              TextButton(
                key: const Key('schoolDiscard'),
                style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('保存せずに戻る'),
              ),
            ],
          ),
        );
        if (leave == true && context.mounted) {
          setState(() => _s = _saved);
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('下校から迎えに行くまで',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                        SwitchListTile(
                          key: const Key('schoolOwnOffset'),
                          contentPadding: EdgeInsets.zero,
                          title: const Text('この学校だけ変える'),
                          subtitle: Text(own ? 'この学校は ${_s.offsetMinutes} 分' : '全体の設定（$_global 分）を使う'),
                          value: own,
                          onChanged: (v) => setState(() => _s =
                              v ? _s.copyWith(offsetMinutes: _global) : _s.copyWith(clearOffset: true)),
                        ),
                        if (own)
                          _Stepper(
                            idPrefix: 'schoolOffset',
                            value: _s.offsetMinutes!,
                            range: AppSettings.pickupAfterDismissalRange,
                            onChanged: (v) => setState(() => _s = _s.copyWith(offsetMinutes: v)),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('下校の型',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                        const Text('時間割の入力で、日ごとにこの型を選びます。',
                            style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
                        const SizedBox(height: 4),
                        Wrap(spacing: 8, runSpacing: 4, children: [
                          for (final t in _s.types)
                            InputChip(
                              key: ValueKey('schoolType_${t.id}'),
                              label: Text(t.name),
                              materialTapTargetSize: MaterialTapTargetSize.padded,
                              avatar: const Icon(Icons.edit, size: 16),
                              tooltip: '「${t.name}」の名前を変える',
                              onPressed: () => _renameType(t),
                            ),
                          ActionChip(
                            key: const Key('schoolTypeAdd'),
                            materialTapTargetSize: MaterialTapTargetSize.padded,
                            avatar: const Icon(Icons.add, size: 16),
                            label: const Text('型を足す'),
                            onPressed: _addType,
                          ),
                        ]),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < _s.bands.length; i++) ...[
                  _bandCard(_s.bands[i], first: i == 0),
                  const SizedBox(height: 12),
                ],
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const Key('schoolBandAdd'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                    icon: const Icon(Icons.add),
                    label: const Text('学年のまとまりを足す（学年で下校が違うとき）'),
                    onPressed: _addBand,
                  ),
                ),
              ],
            ),
          ),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: FilledButton.icon(
              key: const Key('schoolSave'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              icon: const Icon(Icons.save),
              label: Text(_dirty ? '保存する' : '保存済み'),
              onPressed: _dirty ? _save : null,
            ),
          ),
        ),
      ),
    );
  }

  Widget _bandCard(GradeBand b, {required bool first}) {
    final taken = <String>{
      for (final x in _s.bands.skip(1))
        if (x.id != b.id) ...x.grades,
    };
    return Card(
      key: ValueKey('schoolBand_${b.id}'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(
                child: Text(_bandTitle(b),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              ),
              IconButton(
                key: ValueKey('schoolBandRename_${b.id}'),
                tooltip: 'まとまりの名前を変える',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => _renameBand(b),
              ),
              if (!first)
                IconButton(
                  key: ValueKey('schoolBandDelete_${b.id}'),
                  tooltip: 'このまとまりを消す',
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _removeBand(b),
                ),
            ]),
            if (!first) ...[
              const Text('対象の学年',
                  style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
              const SizedBox(height: 4),
              Wrap(spacing: 8, runSpacing: 4, children: [
                for (final g in Customer.kGrades)
                  if (g != 'その他' && !taken.contains(g))
                    SelectChip(
                      key: ValueKey('schoolBandGrade_${b.id}_$g'),
                      label: g,
                      selected: b.grades.contains(g),
                      onSelected: (sel) => _putBand(b.copyWith(grades: [
                        for (final x in Customer.kGrades)
                          if (x == g ? sel : b.grades.contains(x)) x,
                      ])),
                    ),
              ]),
              const SizedBox(height: 8),
            ],
            for (final t in _s.types)
              Padding(
                padding: const EdgeInsets.only(top: 4, right: 8),
                child: Row(children: [
                  Expanded(child: Text(t.name, style: const TextStyle(fontSize: 14))),
                  SizedBox(
                    width: 168,
                    child: OutlinedButton(
                      key: ValueKey('schoolTime_${b.id}_${t.id}'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                      onPressed: () => _pickTime(b, t),
                      child: Text(
                        b.times[t.id] == null
                            ? '時刻なし'
                            : '下校 ${b.times[t.id]}',
                        style: TextStyle(
                            color: b.times[t.id] == null ? AppColors.onSurfaceVariant : null),
                      ),
                    ),
                  ),
                ]),
              ),
          ],
        ),
      ),
    );
  }
}
