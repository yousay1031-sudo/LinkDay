// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/staff_session.dart';
import '../models/customer.dart';
import '../models/pickup_choice.dart';
import '../models/weekly_submission.dart';
import '../services/customer_service.dart';
import '../services/line_service.dart';
import '../services/school_service.dart';
import '../services/settings_service.dart';
import '../services/weekly_approval_service.dart';
import '../services/weekly_schedule_service.dart';
import '../services/weekly_submission_service.dart';
import '../theme/app_theme.dart';
import '../utils/week_util.dart';
import '../widgets/clock_time_picker.dart';
import '../widgets/standard_density.dart';

final _md = DateFormat('M/d');
String _dayLabel(DateTime d) => '${_md.format(d)}（${WeekUtil.dayOfWeekJp(d.weekday)}）';

Listenable _all() => Listenable.merge([
      WeeklySubmissionService.instance,
      WeeklyScheduleService.instance,
      CustomerService.instance,
      LineService.instance,
      SchoolService.instance,
      SettingsService.instance,
    ]);

/// その週の予定（無ければ週間利用計画の画面と同じく定期利用曜日から作る）と、前の週のお迎えの時刻を読む
Future<void> _loadWeek(String weekKey) async {
  final monday = WeekUtil.weekStartFromKey(weekKey);
  final ws = WeeklyScheduleService.instance;
  await ws.getOrCreateSchedule(monday, CustomerService.instance.getAllCustomers());
  await ws.ensurePickupHistory(monday.add(const Duration(days: 5)));
}

Color _stateColor(WeeklySubmissionState s) => switch (s) {
      WeeklySubmissionState.submitted || WeeklySubmissionState.resubmitted => AppColors.info,
      WeeklySubmissionState.approved => AppColors.success,
      WeeklySubmissionState.partial || WeeklySubmissionState.skipped => AppColors.primaryDark,
      _ => AppColors.onSurfaceVariant,
    };

Widget _chip(String text, Color c, {Key? key, bool strong = false}) => Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: c.withValues(alpha: strong ? 0.16 : 0.08),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: c.withValues(alpha: 0.55)),
      ),
      child: Text(text, style: TextStyle(color: c, fontWeight: FontWeight.w700, fontSize: 13)),
    );

/// 承認のボタン: 押せるときは濃い橙の塗りに白い字、押せないときは灰色の塗りに灰色の字
final ButtonStyle _approveStyle = ButtonStyle(
  minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
  backgroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? AppColors.divider : AppColors.primaryDark),
  foregroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? AppColors.onSurfaceVariant : Colors.white),
  textStyle: const WidgetStatePropertyAll(TextStyle(fontWeight: FontWeight.w700)),
);

void _snack(BuildContext context, ApprovalOutcome r, {String? lead}) {
  final parts = <String>[
    lead ?? (r.decidedDays > 0 ? '${r.decidedDays}日分を決めて、予定に入れました' : '決める日はありませんでした'),
    if (r.conflicts.isNotEmpty) '${r.conflicts.join('・')}さんは、ほかの職員が先に決めたか出し直されたため決めていません',
    if (r.notice?.message != null) r.notice!.message!,
  ];
  ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(parts.join('。')), duration: const Duration(seconds: 6)));
}

/// 週の申請の承認（段3-B。2026-12-10）
///
/// 週を選ぶと、提出のある児童ごとに 1 行。押すと日ごとの申請・今の予定・違い・注意と、
/// 承認・直す・見送るの操作。上の「注意の無い日をまとめて承認」は、定員を超える日・契約していない曜日・
/// 職員が変更済みの日を除いて承認する。
///
/// weekKey を渡すとその週を開く（週間利用計画で表示している週。2026-12-11）。
class WeeklyApprovalScreen extends StatelessWidget {
  const WeeklyApprovalScreen({super.key, this.weekKey});

  /// 開く週（null なら今の表示のまま。ふだんは依頼の対象の週）
  final String? weekKey;

  @override
  Widget build(BuildContext context) => StandardDensity(child: _ApprovalListPage(weekKey: weekKey));
}

class _ApprovalListPage extends StatefulWidget {
  const _ApprovalListPage({this.weekKey});
  final String? weekKey;
  @override
  State<_ApprovalListPage> createState() => _ApprovalListPageState();
}

class _ApprovalListPageState extends State<_ApprovalListPage> {
  bool _busy = false;
  String? _loaded;

  @override
  void initState() {
    super.initState();
    WeeklySubmissionService.instance.openView(widget.weekKey);
  }

  @override
  void dispose() {
    WeeklySubmissionService.instance.closeView();
    super.dispose();
  }

  void _ensure(String weekKey) {
    if (_loaded == weekKey) return;
    _loaded = weekKey;
    _loadWeek(weekKey).then((_) {
      if (mounted) setState(() {});
    }).catchError((Object _) {});
  }

  Future<void> _bulk(List<ApprovalChildView> list) async {
    final n = list.fold<int>(0, (a, v) => a + v.bulkCount);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('注意の無い日をまとめて承認しますか'),
        content: Text('$n日分を申請どおりに承認し、予定に入れます。\n'
            '定員を超える日・契約していない曜日・職員が変更済みの日は入れません（1 件ずつ決めてください）。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('やめる')),
          FilledButton(
              key: const Key('approvalBulkConfirm'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('承認する')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final r = await WeeklyApprovalService.instance.approveClean(list);
      if (mounted) _snack(context, r);
    } on StaffNotSelectedException {
      // 担当者を選ばなかった
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('承認できませんでした（$e）')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _row(ApprovalChildView v) {
    final id = v.submission.customerId;
    final s = v.submission;
    final notes = <String>[
      if (v.undecided > 0) 'まだ決めていない ${v.undecided}日',
      if (v.warningCount > 0) '注意 ${v.warningCount}日',
      if (s.submittedAt != null) '提出 ${weeklyDateTimeLabel(s.submittedAt!)}',
    ];
    final stopped = s.resultNotice?.stopped == true;
    return Card(
      key: Key('approvalRow_$id'),
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => Navigator.push(context,
            MaterialPageRoute<void>(builder: (_) => WeeklyApprovalDetailScreen(customerId: id))),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    Text('${v.name}さん', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    _chip(v.state.label, _stateColor(v.state), key: Key('approvalState_$id')),
                    if (s.late) _chip('遅れ', AppColors.error, key: Key('approvalLate_$id')),
                    if (v.days.any((d) => d.warnings.contains(ApprovalWarning.overCapacity) && d.decided == null))
                      _chip('定員を超える日', AppColors.error, strong: true, key: Key('approvalOver_$id')),
                  ]),
                  if (notes.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(notes.join('・'),
                        key: Key('approvalNotes_$id'),
                        style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
                  ],
                  if (stopped)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text('保護者への知らせを送れませんでした（LINE の月の上限）',
                          key: Key('approvalNoticeStopped_$id'),
                          style: const TextStyle(fontSize: 12, color: AppColors.error)),
                    ),
                ]),
              ),
              const Icon(Icons.chevron_right),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _all(),
      builder: (context, _) {
        final svc = WeeklySubmissionService.instance;
        _ensure(svc.weekKey);
        final list = WeeklyApprovalService.instance.children();
        final bulk = list.fold<int>(0, (a, v) => a + v.bulkCount);
        final monday = svc.monday;
        final isTarget = svc.weekKey == svc.targetWeekKey;
        final pending = list.where((v) => v.state.waitingApproval).length;
        return Scaffold(
          appBar: AppBar(title: const Text('週の申請の承認')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    Row(children: [
                      IconButton(
                        key: const Key('approvalPrev'),
                        tooltip: '前の週',
                        icon: const Icon(Icons.chevron_left),
                        onPressed: () => svc.showWeek(
                            WeekUtil.weekKeyFromDate(WeekUtil.previousWeekStart(monday))),
                      ),
                      Expanded(
                        child: Text(
                          '${_dayLabel(monday)}〜${_dayLabel(monday.add(const Duration(days: 5)))}'
                          '${isTarget ? '　来週' : ''}',
                          key: const Key('approvalRange'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        key: const Key('approvalNext'),
                        tooltip: '次の週',
                        icon: const Icon(Icons.chevron_right),
                        onPressed: isTarget
                            ? null
                            : () => svc.showWeek(
                                WeekUtil.weekKeyFromDate(WeekUtil.nextWeekStart(monday))),
                      ),
                    ]),
                    const Text(
                      '承認した日だけ予定に入れます（使わない日は「お休み」）。見送り・直しがあれば、'
                      'すべての日を決めたときに保護者へ 1 通で知らせます。',
                      style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      _chip('承認待ち $pending名', pending > 0 ? AppColors.info : AppColors.onSurfaceVariant,
                          key: const Key('approvalPendingCount')),
                      FilledButton.icon(
                        key: const Key('approvalBulk'),
                        style: _approveStyle,
                        onPressed: _busy || bulk == 0 ? null : () => _bulk(list),
                        icon: const Icon(Icons.done_all, size: 18),
                        label: Text('注意の無い日をまとめて承認（$bulk日）'),
                      ),
                    ]),
                    const SizedBox(height: 12),
                    if (list.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(child: Text('この週の申請はまだありません')),
                      ),
                    for (final v in list) _row(v),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 1 人分の承認（日ごと）
class WeeklyApprovalDetailScreen extends StatelessWidget {
  const WeeklyApprovalDetailScreen({super.key, required this.customerId});
  final String customerId;

  @override
  Widget build(BuildContext context) =>
      StandardDensity(child: _ApprovalDetailPage(customerId: customerId));
}

class _ApprovalDetailPage extends StatefulWidget {
  const _ApprovalDetailPage({required this.customerId});
  final String customerId;
  @override
  State<_ApprovalDetailPage> createState() => _ApprovalDetailPageState();
}

class _ApprovalDetailPageState extends State<_ApprovalDetailPage> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadWeek(WeeklySubmissionService.instance.weekKey).then((_) {
      if (mounted) setState(() {});
    }).catchError((Object _) {});
  }

  Future<void> _run(Future<ApprovalOutcome> Function() f) async {
    setState(() => _busy = true);
    try {
      final r = await f();
      if (mounted) _snack(context, r);
    } on StaffNotSelectedException {
      // 担当者を選ばなかった
    } on WeeklyApprovalConflict catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('決められませんでした（$e）')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _decide(ApprovalChildView v, ApprovalDayView d, WeeklyDayDecision dec) =>
      _run(() => WeeklyApprovalService.instance
          .decide(v.submission, {d.dateKey: dec}, expected: {d.dateKey: d.decided}));

  Future<void> _modify(ApprovalChildView v, ApprovalDayView d) async {
    final dec = await showDialog<WeeklyDayDecision>(
      context: context,
      builder: (_) => _ModifyDialog(view: v, day: d),
    );
    if (dec != null && mounted) _decide(v, d, dec);
  }

  /// 「申請: 祖父母宅 → 今の予定: 自宅」（申請に場所が無ければ「申請: 指定なし（今の予定のまま）」）
  String _placeCompare(Customer? c, ApprovalDayView d) {
    final r = d.request!;
    final asked = r.pickup == null
        ? '指定なし（今の予定のまま）'
        : pickupPlaceLabel(c, r.pickup!, snapshot: r.pickupLabel);
    final cur = d.currentPickup == null ? '—' : pickupPlaceLabel(c, d.currentPickup!);
    return '申請: $asked ／ 今の予定: $cur';
  }

  Widget _line(String label, String text, {Key? key, Color? color}) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
              width: 72,
              child: Text(label, style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant))),
          Expanded(child: Text(text, key: key, style: TextStyle(fontSize: 14, color: color))),
        ]),
      );

  Widget _day(ApprovalChildView v, ApprovalDayView d) {
    final k = d.dateKey;
    final over = d.warnings.contains(ApprovalWarning.overCapacity);
    return Card(
      key: Key('approvalDay_$k'),
      margin: const EdgeInsets.only(bottom: 8),
      shape: over && d.decided == null
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: AppColors.error.withValues(alpha: 0.7), width: 1.5))
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(_dayLabel(d.date), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            if (d.request != null && d.decided == null)
              _chip(d.change.label, d.change == ApprovalChange.none ? AppColors.onSurfaceVariant : AppColors.info,
                  key: Key('approvalChange_$k')),
            // お迎え先も変わる（足す・時刻が変わるの日。お迎え先だけが変わる日は上の印）
            if (d.request != null && d.decided == null && d.placeChanged && d.change != ApprovalChange.place)
              _chip(ApprovalChange.place.label, AppColors.info, key: Key('approvalPlaceChange_$k')),
            for (final w in d.warnings)
              if (d.decided == null)
                _chip(
                    w == ApprovalWarning.overCapacity ? '${w.label}（${d.countAfter}/${d.capacity}名）' : w.label,
                    w == ApprovalWarning.overCapacity ? AppColors.error : AppColors.warning,
                    strong: w == ApprovalWarning.overCapacity,
                    key: Key('approvalWarn_${k}_${w.name}')),
            if (d.decided != null)
              _chip('決めた：${d.decided!.decision.label}',
                  d.decided!.skipped ? AppColors.primaryDark : AppColors.success,
                  key: Key('approvalDecided_$k')),
          ]),
          const SizedBox(height: 4),
          _line('申請', d.request?.text ?? '申請なし', key: Key('approvalRequest_$k')),
          _line('今の予定', d.currentText, key: Key('approvalCurrent_$k')),
          // お迎え先（2026-12-13）: 申請の場所と今の予定の場所を並べる（使う日だけ）
          if (d.request?.use == true)
            _line('お迎え先', _placeCompare(v.customer, d),
                key: Key('approvalPlace_$k'), color: d.placeChanged && d.decided == null ? AppColors.info : null),
          if (d.decided != null)
            _line('決めた内容',
                '${d.decided!.text}${d.decided!.use && d.decided!.pickup != null ? '・お迎え先 ${pickupPlaceLabel(v.customer, d.decided!.pickup!, snapshot: d.decided!.pickupLabel)}' : ''}',
                key: Key('approvalDecidedText_$k')),
          if (d.previous != null && v.submission.resubmittedAfterApproval)
            _line('前の承認', '${d.previous!.text}${d.changedSincePrevious ? '（申請が変わった）' : ''}',
                key: Key('approvalPrevious_$k'),
                color: d.changedSincePrevious ? AppColors.error : null),
          if (d.request != null && d.decided == null && d.proposed?.use == true && d.proposed?.pickupTime == null)
            _line('', 'お迎えの時刻は入れません（今の予定・前の週の時刻のまま）',
                color: AppColors.onSurfaceVariant),
          if (d.request != null) ...[
            const SizedBox(height: 4),
            Wrap(spacing: 8, runSpacing: 4, children: [
              // 押せるときは濃い色の塗り、押せないとき（処理中・すでに申請どおり）は灰色（見分けがつくように）
              FilledButton.icon(
                key: Key('approvalApprove_$k'),
                style: _approveStyle,
                icon: const Icon(Icons.check, size: 18),
                onPressed: _busy || (d.decided != null && d.decided == d.proposed)
                    ? null
                    : () => _decide(v, d, d.proposed!),
                label: Text(d.decided == null
                    ? '承認'
                    : d.decided == d.proposed
                        ? '申請どおりに決めました'
                        : '申請どおりに決め直す'),
              ),
              OutlinedButton(
                key: Key('approvalModify_$k'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: _busy ? null : () => _modify(v, d),
                child: const Text('直す'),
              ),
              TextButton(
                key: Key('approvalSkip_$k'),
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: _busy || d.decided?.skipped == true
                    ? null
                    : () => _decide(v, d,
                        WeeklyDayDecision(decision: WeeklyDecisionKind.skipped, use: d.request!.use,
                            typeId: d.request!.typeId, typeName: d.request!.typeName, time: d.request!.time)),
                child: const Text('見送る'),
              ),
            ]),
          ],
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _all(),
      builder: (context, _) {
        final rec = WeeklySubmissionService.instance.recordOf(widget.customerId);
        final v = rec == null || !rec.isSubmitted ? null : WeeklyApprovalService.instance.viewOf(rec);
        return Scaffold(
          appBar: AppBar(title: Text(v == null ? '申請の承認' : '${v.name}さんの申請')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: v == null
                    ? const Center(child: Text('この週の申請はありません'))
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                        children: [
                          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                            _chip(v.state.label, _stateColor(v.state), key: const Key('approvalDetailState')),
                            if (v.submission.late)
                              _chip('期日のあとに届いた（遅れ）', AppColors.error, key: const Key('approvalDetailLate')),
                            if (v.submission.submittedAt != null)
                              Text('提出 ${weeklyDateTimeLabel(v.submission.submittedAt!)}'
                                  '${v.submission.revision > 1 ? '（${v.submission.revision}回目）' : ''}',
                                  style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
                          ]),
                          if (v.submission.resubmittedAfterApproval)
                            Container(
                              key: const Key('approvalResubmitted'),
                              margin: const EdgeInsets.only(top: 8),
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: AppColors.warning.withValues(alpha: 0.10),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: AppColors.warning.withValues(alpha: 0.4)),
                              ),
                              child: const Text('承認のあとに保護者が出し直しました。前に承認して入れた予定は、'
                                  '新しく承認するまでそのままです。「前の承認」と見比べてください。'),
                            ),
                          if (v.submission.resultNotice?.stopped == true)
                            const Padding(
                              padding: EdgeInsets.only(top: 8),
                              child: Text('保護者への知らせを送れませんでした（LINE の月の上限）。承認は済んでいます。',
                                  key: Key('approvalDetailNoticeStopped'),
                                  style: TextStyle(color: AppColors.error)),
                            ),
                          const SizedBox(height: 8),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            FilledButton.icon(
                              key: const Key('approvalChildBulk'),
                              style: _approveStyle,
                              onPressed: _busy || v.bulkCount == 0
                                  ? null
                                  : () => _run(() => WeeklyApprovalService.instance.approveClean([v])),
                              icon: const Icon(Icons.done_all, size: 18),
                              label: Text('注意の無い日を承認（${v.bulkCount}日）'),
                            ),
                            if (v.submission.resultNotice?.stopped == true)
                              OutlinedButton(
                                key: const Key('approvalNoticeRetry'),
                                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                                onPressed: _busy
                                    ? null
                                    : () => _run(() async => ApprovalOutcome(
                                        0,
                                        const [],
                                        await WeeklyApprovalService.instance
                                            .sendNotice(v.submission.weekKey, [v.submission.customerId]))),
                                child: const Text('知らせを送り直す'),
                              ),
                          ]),
                          const SizedBox(height: 12),
                          for (final d in v.days) _day(v, d),
                        ],
                      ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 直す（使う／使わないと、型か時刻）
class _ModifyDialog extends StatefulWidget {
  const _ModifyDialog({required this.view, required this.day});
  final ApprovalChildView view;
  final ApprovalDayView day;
  @override
  State<_ModifyDialog> createState() => _ModifyDialogState();
}

class _ModifyDialogState extends State<_ModifyDialog> {
  late bool _use = widget.day.request?.use ?? true;
  late String? _typeId = widget.day.request?.typeId;
  late String? _time = widget.day.request?.time;

  /// お迎え先（2026-12-13）。null は「今の予定のまま」（申請に場所が無いときだけ選べる）
  late PickupChoice? _pickup =
      WeeklyApprovalService.usablePickup(widget.view.customer, widget.day.request?.pickup) ??
          (widget.day.request?.pickup == null ? null : widget.day.currentPickup);

  /// 申請に場所がある（「今の予定のまま」を出さない。保護者の申請に答えるため、場所を決める）
  bool get _askedPlace => widget.day.request?.pickup != null;

  Widget _placeChips(Customer? c) {
    final opts = <(String, PickupChoice?)>[
      if (!_askedPlace) ('今の予定のまま', null),
      for (var i = 0; i < (c?.transportLocations.length ?? 0); i++)
        (c!.transportPlaceName(i), PickupChoice.location(i)),
      (PickupChoice.noneLabel, const PickupChoice.none()),
    ];
    return Wrap(spacing: 8, runSpacing: 4, children: [
      for (final (label, value) in opts)
        ChoiceChip(
          key: Key(value == null ? 'modifyPlaceKeep' : value.isNone ? 'modifyPlaceNone' : 'modifyPlace_${value.index}'),
          label: Text(label),
          selected: _pickup == value,
          onSelected: (_) => setState(() => _pickup = value),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.view.customer;
    final school = SchoolService.instance.byName(c?.school);
    final types = school?.types ?? const [];
    return AlertDialog(
      key: const Key('approvalModifyDialog'),
      title: Text('${_dayLabel(widget.day.date)}を直す'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('申請: ${widget.day.request?.text ?? 'なし'}',
              style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            ChoiceChip(
              key: const Key('modifyUse'),
              label: const Text('利用'),
              selected: _use,
              onSelected: (_) => setState(() => _use = true),
            ),
            ChoiceChip(
              key: const Key('modifyRest'),
              label: const Text('お休み'),
              selected: !_use,
              onSelected: (_) => setState(() => _use = false),
            ),
          ]),
          if (_use) ...[
            const SizedBox(height: 8),
            DropdownButton<String?>(
              key: const Key('modifyType'),
              isExpanded: true,
              value: types.any((t) => t.id == _typeId) ? _typeId : null,
              hint: const Text('時間割の型（選ばなくてもよい）'),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('型を選ばない')),
                for (final t in types) DropdownMenuItem<String?>(value: t.id, child: Text(t.name)),
              ],
              onChanged: (v) => setState(() {
                _typeId = v;
                if (v != null) _time = null;
              }),
            ),
            const SizedBox(height: 4),
            OutlinedButton.icon(
              key: const Key('modifyTime'),
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
              icon: const Icon(Icons.schedule, size: 18),
              label: Text(_time == null ? 'お迎えの時刻を入れる' : 'お迎え $_time'),
              onPressed: () async {
                final r = await showClockTimePicker(context, title: 'お迎えの時刻', initial: _time);
                if (r == null || !mounted) return;
                setState(() {
                  _time = r.time;
                  if (_time != null) _typeId = null;
                });
              },
            ),
            const SizedBox(height: 8),
            const Text('お迎え先', style: TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
            const SizedBox(height: 4),
            _placeChips(c),
          ],
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('やめる')),
        FilledButton(
          key: const Key('modifyOk'),
          onPressed: () {
            final t = types.where((x) => x.id == _typeId).firstOrNull;
            Navigator.pop(
              context,
              _use
                  ? WeeklyDayDecision(
                      decision: WeeklyDecisionKind.modified,
                      use: true,
                      typeId: t?.id,
                      typeName: t?.name,
                      time: _time,
                      pickupTime: WeeklyApprovalService.pickupTimeOf(c, typeId: t?.id, time: _time),
                      pickup: _pickup,
                      pickupLabel: _pickup == null ? null : pickupPlaceLabel(c, _pickup!),
                    )
                  : const WeeklyDayDecision(decision: WeeklyDecisionKind.modified, use: false),
            );
          },
          child: const Text('直して承認'),
        ),
      ],
    );
  }
}
