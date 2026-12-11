// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../data/staff_session.dart';
import '../models/line_automation_settings.dart';
import '../services/line_service.dart';
import '../theme/app_theme.dart';
import '../widgets/clock_time_picker.dart';
import '../widgets/fold_section.dart';
import '../widgets/standard_density.dart';

/// 保護者への LINE の自動送信の設定（段3-0。2026-12-09）
///
/// 送る曜日と時刻・再送の間隔と回数・期日・文面・月の通数の上限を入れて保存する。
/// 値は保存の前に丸め、Functions も読むたびに丸め直す。
/// 段3-C（2026-12-10）: 当日の確認を使うか・時刻の無い児童の締め切り・時刻の無い児童への文面を足した。
/// 週の入力の依頼は、次の段で送る（今は保存だけ）。
class LineAutomationScreen extends StatelessWidget {
  const LineAutomationScreen({super.key});

  @override
  Widget build(BuildContext context) => const StandardDensity(child: _LineAutomationPage());
}

class _LineAutomationPage extends StatefulWidget {
  const _LineAutomationPage();

  @override
  State<_LineAutomationPage> createState() => _LineAutomationPageState();
}

class _LineAutomationPageState extends State<_LineAutomationPage> {
  late LineAutomationSettings _s;
  late final Map<String, TextEditingController> _tpl;
  late final TextEditingController _limit;
  bool _saving = false;

  /// 欄の開閉（2026-12-11）。使う設定になっている欄だけ最初から開く。
  /// 開くたびに今の設定から決める（この画面は端末に覚えない）
  late final FoldState _fold;
  static const _foldIds = ['enabled', 'weekly', 'dayConfirm', 'templates'];

  static const _tplLabels = {
    'weeklyRequest': ('週の入力の依頼', '{deadline} に期日が入ります'),
    'weeklyReminder': ('未入力の保護者へのお知らせ', '{deadline} に期日が入ります'),
    'dayConfirm': ('当日の確認（お迎えの時刻がある児童）', '{time} にお迎えの時刻が入ります'),
    'dayConfirmNoTime': ('当日の確認（お迎えなし・時刻の無い児童）', '時刻は入りません'),
    'cancelConfirm': ('「いいえ」のときの確かめ', ''),
    'policy': ('当日の中止や不在の扱い', '「いいえ」の確かめと、中止したときの返事に添えます'),
    'weeklyResult': ('承認の結果（見送り・直しがあったとき）', '下に、見送り・直した日と申請の内容が児童ごとに付きます'),
  };

  @override
  void initState() {
    super.initState();
    _s = LineService.instance.automation;
    final t = _s.templates.toMap();
    _tpl = {for (final k in _tplLabels.keys) k: TextEditingController(text: t[k] as String)};
    _limit = TextEditingController(text: '${_s.monthlyLimit}');
    _fold = FoldState(initiallyOpen: {
      if (_s.enabled) 'enabled',
      if (_s.weeklyEnabled) 'weekly',
      if (_s.dayConfirmEnabled) 'dayConfirm',
      if (_s.enabled && (_s.weeklyEnabled || _s.dayConfirmEnabled)) 'templates',
    });
  }

  @override
  void dispose() {
    for (final c in _tpl.values) {
      c.dispose();
    }
    _limit.dispose();
    _fold.dispose();
    super.dispose();
  }

  LineAutomationSettings _collect() {
    final t = LineTemplates.read({for (final e in _tpl.entries) e.key: e.value.text});
    final limit = int.tryParse(_limit.text.trim());
    return _s.copyWith(templates: t, monthlyLimit: limit ?? _s.monthlyLimit).normalized();
  }

  Future<void> _save() async {
    final next = _collect();
    setState(() => _saving = true);
    try {
      await LineService.instance.saveAutomation(next);
      if (!mounted) return;
      setState(() {
        _s = next;
        _limit.text = '${next.monthlyLimit}';
        final t = next.templates.toMap();
        for (final e in _tpl.entries) {
          e.value.text = t[e.key] as String;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('LINE の自動送信の設定を保存しました')));
    } on StaffNotSelectedException {
      // 担当者を選ばなかった（保存しない）
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<String?> _time(String title, String initial) async {
    final r = await showClockTimePicker(context, title: title, initial: initial, allowClear: false);
    return r?.time;
  }

  Widget _weekly(String keyName, String title, WeeklyTime v, ValueChanged<WeeklyTime> put,
      {VoidCallback? onRemove}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          SizedBox(width: 150, child: Text(title, style: const TextStyle(fontSize: 13))),
          DropdownButton<int>(
            key: Key('${keyName}Weekday'),
            value: v.weekday,
            itemHeight: 48,
            items: [
              for (var d = 1; d <= 7; d++)
                DropdownMenuItem(value: d, child: Text('${WeeklyTime.weekdayLabels[d - 1]}曜')),
            ],
            onChanged: (d) => d == null ? null : put(v.copyWith(weekday: d)),
          ),
          OutlinedButton(
            key: Key('${keyName}Time'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(88, 48)),
            onPressed: () async {
              final t = await _time(title, v.time);
              if (t != null) put(v.copyWith(time: t));
            },
            child: Text(v.time),
          ),
          if (onRemove != null)
            IconButton(
              key: Key('${keyName}Remove'),
              tooltip: '消す',
              icon: const Icon(Icons.close),
              onPressed: onRemove,
            ),
        ],
      ),
    );
  }

  Widget _stepper(String keyName, String title, String unit, int value,
      ({int min, int max, int step}) r, ValueChanged<int> put) {
    final step = r.step < 1 ? 1 : r.step;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(child: Text(title, style: const TextStyle(fontSize: 13))),
          IconButton(
            key: Key('${keyName}Minus'),
            tooltip: '減らす',
            icon: const Icon(Icons.remove),
            onPressed: value - step < r.min ? null : () => put(value - step),
          ),
          SizedBox(
            width: 72,
            child: Text('$value$unit',
                key: Key('${keyName}Value'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
          ),
          IconButton(
            key: Key('${keyName}Plus'),
            tooltip: '増やす',
            icon: const Icon(Icons.add),
            onPressed: value + step > r.max ? null : () => put(value + step),
          ),
        ],
      ),
    );
  }

  /// 閉じているときに見出しの下へ出す今の値と、保存していない変更があるか
  FoldHeadInfo _headInfo(String id) {
    final saved = LineService.instance.automation;
    String use(bool v) => v ? '使う' : '使わない';
    switch (id) {
      case 'enabled':
        return (summary: '自動送信：${use(_s.enabled)}', dirty: _s.enabled != saved.enabled);
      case 'weekly':
        return (
          summary: _s.weeklyEnabled
              ? '週の依頼：使う・依頼 ${_s.weeklyRequest.label}・期日 ${_s.weeklyDeadline.label}'
              : '週の依頼：使わない',
          dirty: _s.weeklyEnabled != saved.weeklyEnabled ||
              _s.weeklyRequest != saved.weeklyRequest ||
              !listEquals(_s.weeklyReminders, saved.weeklyReminders) ||
              _s.weeklyDeadline != saved.weeklyDeadline,
        );
      case 'dayConfirm':
        return (
          summary: _s.dayConfirmEnabled
              ? '当日の確認：使う・送る時刻 ${_s.dayConfirmTime}'
              : '当日の確認：使わない',
          dirty: _s.dayConfirmEnabled != saved.dayConfirmEnabled ||
              _s.dayConfirmTime != saved.dayConfirmTime ||
              _s.dayConfirmResendIntervalMinutes != saved.dayConfirmResendIntervalMinutes ||
              _s.dayConfirmResendCount != saved.dayConfirmResendCount ||
              _s.dayConfirmChangeCutoffMinutes != saved.dayConfirmChangeCutoffMinutes ||
              _s.dayConfirmNoTimeCutoff != saved.dayConfirmNoTimeCutoff,
        );
      case 'templates':
        final now = LineTemplates.read({for (final e in _tpl.entries) e.key: e.value.text});
        return (summary: '文面 ${_tplLabels.length}種類', dirty: now != saved.templates);
    }
    return (summary: null, dirty: false);
  }

  /// [id] があれば、見出しを押して開閉できる欄にする
  Widget _card(String title, IconData icon, List<Widget> children, {String? id}) => id != null
      ? FoldSection(
          fold: _fold,
          id: id,
          title: title,
          icon: icon,
          info: () => _headInfo(id),
          listenable: id == 'templates' ? Listenable.merge(_tpl.values.toList()) : null,
          padding: const EdgeInsets.all(14),
          margin: const EdgeInsets.only(bottom: 12),
          elevation: null,
          iconSize: 18,
          titleSize: 14,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children,
          ),
        )
      : Card(
        margin: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(icon, size: 18, color: AppColors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(title,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                ),
              ]),
              const SizedBox(height: 10),
              ...children,
            ],
          ),
        ),
      );

  Widget _usageCard() {
    final u = LineService.instance.usage;
    final month = LineService.monthKeyJst(LineService.now());
    final limit = u?.limit ?? _s.monthlyLimit;
    final count = u?.count ?? 0;
    final attention = u?.needsAttention ?? false;
    final stopped = u?.stoppedAt;
    return Container(
      key: const Key('lineUsageCard'),
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: (attention ? AppColors.error : AppColors.primary).withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: (attention ? AppColors.error : AppColors.primary).withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('今月（$month）に送った数: $count通 / 上限 $limit通',
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            stopped != null
                ? '上限に達したため、${DateFormat('M/d H:mm').format(stopped)} から送らずに止めています。'
                    '上限を上げるか、来月まで待ってください。'
                : attention
                    ? '上限の 9 割を超えました。'
                    : 'ボタンへの返事（応答）は数えません。送れなかったものも数えません。',
            style: TextStyle(
                fontSize: 12,
                color: attention ? AppColors.error : AppColors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: LineService.instance,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('保護者への LINE の自動送信')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
                children: [
                  _usageCard(),
                  FoldAllButtons(fold: _fold, ids: _foldIds, keyPrefix: 'lineAuto'),
                  const SizedBox(height: 4),
                  _card('使うかどうか', Icons.toggle_on_outlined, [
                    SwitchListTile(
                      key: const Key('lineAutoEnabled'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自動送信を使う'),
                      subtitle: const Text(
                          '使うと、下の時刻にこのアプリが LINE で自動で送ります（パソコンを開いていなくても送られます）。止めると何も送りません。'
                          '送るのは、下で「使う」にした週の依頼と当日の確認だけです。',
                          style: TextStyle(fontSize: 12)),
                      value: _s.enabled,
                      onChanged: (v) => setState(() => _s = _s.copyWith(enabled: v)),
                    ),
                  ], id: 'enabled'),
                  _card('週の入力', Icons.date_range_outlined, [
                    SwitchListTile(
                      key: const Key('lineWeeklyEnabled'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('週の依頼を使う'),
                      subtitle: const Text(
                          'つながっている保護者へ、来週の利用予定日と時間割の入力を頼みます（入力ページのボタン付き）。'
                          'もう一度知らせるのは未入力の保護者だけです。上の「自動送信を使う」も入れたときだけ送ります。',
                          style: TextStyle(fontSize: 12)),
                      value: _s.weeklyEnabled,
                      onChanged: (v) => setState(() => _s = _s.copyWith(weeklyEnabled: v)),
                    ),
                    _weekly('lineWeeklyRequest', '依頼を送る', _s.weeklyRequest,
                        (v) => setState(() => _s = _s.copyWith(weeklyRequest: v))),
                    for (var i = 0; i < _s.weeklyReminders.length; i++)
                      _weekly(
                        'lineWeeklyReminder$i',
                        'もう一度知らせる（${i + 1}）',
                        _s.weeklyReminders[i],
                        (v) => setState(() => _s = _s.copyWith(weeklyReminders: [
                              for (var k = 0; k < _s.weeklyReminders.length; k++)
                                k == i ? v : _s.weeklyReminders[k],
                            ])),
                        onRemove: () => setState(() => _s = _s.copyWith(weeklyReminders: [
                              for (var k = 0; k < _s.weeklyReminders.length; k++)
                                if (k != i) _s.weeklyReminders[k],
                            ])),
                      ),
                    if (_s.weeklyReminders.length < LineAutomationSettings.maxReminders)
                      TextButton.icon(
                        key: const Key('lineWeeklyReminderAdd'),
                        style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                        icon: const Icon(Icons.add),
                        label: const Text('知らせる回を足す'),
                        onPressed: () => setState(() => _s = _s.copyWith(
                            weeklyReminders: [..._s.weeklyReminders, const WeeklyTime(7, '12:00')])),
                      ),
                    _weekly('lineWeeklyDeadline', '期日', _s.weeklyDeadline,
                        (v) => setState(() => _s = _s.copyWith(weeklyDeadline: v))),
                  ], id: 'weekly'),
                  _card('当日の確認', Icons.today_outlined, [
                    SwitchListTile(
                      key: const Key('lineDayConfirmEnabled'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('当日の確認を使う'),
                      subtitle: const Text(
                          'その日に利用の予定がある児童の保護者へ「はい」「いいえ」を送ります。'
                          '上の「自動送信を使う」も入れたときだけ送ります。',
                          style: TextStyle(fontSize: 12)),
                      value: _s.dayConfirmEnabled,
                      onChanged: (v) => setState(() => _s = _s.copyWith(dayConfirmEnabled: v)),
                    ),
                    Row(children: [
                      const Expanded(child: Text('送る時刻', style: TextStyle(fontSize: 13))),
                      OutlinedButton(
                        key: const Key('lineDayConfirmTime'),
                        style: OutlinedButton.styleFrom(minimumSize: const Size(88, 48)),
                        onPressed: () async {
                          final t = await _time('当日の確認を送る時刻', _s.dayConfirmTime);
                          if (t != null) setState(() => _s = _s.copyWith(dayConfirmTime: t));
                        },
                        child: Text(_s.dayConfirmTime),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    _stepper('lineResendInterval', '返事が無いときの再送までの時間', '分',
                        _s.dayConfirmResendIntervalMinutes, LineAutomationSettings.resendIntervalRange,
                        (v) => setState(() => _s = _s.copyWith(dayConfirmResendIntervalMinutes: v))),
                    _stepper('lineResendCount', '再送の回数', '回', _s.dayConfirmResendCount,
                        LineAutomationSettings.resendCountRange,
                        (v) => setState(() => _s = _s.copyWith(dayConfirmResendCount: v))),
                    _stepper('lineChangeCutoff', '選び直せるのは、お迎えの何分前まで', '分',
                        _s.dayConfirmChangeCutoffMinutes, LineAutomationSettings.changeCutoffRange,
                        (v) => setState(() => _s = _s.copyWith(dayConfirmChangeCutoffMinutes: v))),
                    Row(children: [
                      const Expanded(
                        child: Text('お迎えなし・時刻の無い児童の締め切り',
                            style: TextStyle(fontSize: 13)),
                      ),
                      OutlinedButton(
                        key: const Key('lineNoTimeCutoff'),
                        style: OutlinedButton.styleFrom(minimumSize: const Size(88, 48)),
                        onPressed: () async {
                          final t = await _time('時刻の無い児童の締め切り', _s.dayConfirmNoTimeCutoff);
                          if (t != null) {
                            setState(() => _s = _s.copyWith(dayConfirmNoTimeCutoff: t));
                          }
                        },
                        child: Text(_s.dayConfirmNoTimeCutoff),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    const Text(
                      '返事が無いまま再送の回数を使い切ると「電話待ち」になります。'
                      '締め切りを過ぎると、LINE では中止も取り消しもできません（「はい」は受け付けます）。',
                      style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                    ),
                  ], id: 'dayConfirm'),
                  _card('文面', Icons.edit_note_outlined, [
                    for (final e in _tplLabels.entries)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: TextField(
                          key: Key('lineTemplate_${e.key}'),
                          controller: _tpl[e.key],
                          minLines: 2,
                          maxLines: 5,
                          maxLength: LineAutomationSettings.templateMaxLength,
                          decoration: InputDecoration(
                            labelText: e.value.$1,
                            helperText: e.value.$2.isEmpty ? null : e.value.$2,
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                  ], id: 'templates'),
                  _card('月の通数の上限', Icons.speed_outlined, [
                    const Text(
                      'これを超えそうなときは送らずに止め、ホームに知らせます。'
                      'ライトプランは月 5,000 通までで、それより多くは送れません。',
                      style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: 200,
                      child: TextField(
                        key: const Key('lineMonthlyLimit'),
                        controller: _limit,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        decoration: const InputDecoration(
                            suffixText: '通', border: OutlineInputBorder()),
                      ),
                    ),
                  ]),
                ],
              ),
            ),
          ),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              key: const Key('lineAutoSave'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              onPressed: _saving ? null : _save,
              icon: const Icon(Icons.save_outlined),
              label: const Text('保存する'),
            ),
          ),
        ),
      ),
    );
  }
}
