// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../models/weekly_submission.dart';
import '../services/customer_service.dart';
import '../services/line_service.dart';
import '../services/weekly_submission_service.dart';
import '../theme/app_theme.dart';
import '../utils/week_util.dart';
import '../widgets/standard_density.dart';
import 'line_automation_screen.dart';
import 'weekly_approval_screen.dart';

/// 週の提出状況（段3-A。2026-12-10）
///
/// 児童（保護者）ごとに、未提出／提出済み（承認待ち）／LINE 未連携、提出日時、遅れ、知らせの回数。
/// 期日を過ぎた未提出は上にまとめて赤で出す。提出された中身（日ごとの使う／使わないと時間割）を読め、
/// 未提出の保護者へ手で知らせを送り直せる（1 人 1 日 1 回まで）。承認は承認の画面（weekly_approval_screen.dart）。
///
/// weekKey を渡すとその週を開く（週間利用計画で表示している週。2026-12-11）。
class WeeklySubmissionScreen extends StatelessWidget {
  const WeeklySubmissionScreen({super.key, this.weekKey});

  /// 開く週（null なら今の表示のまま。ふだんは依頼の対象の週）
  final String? weekKey;

  @override
  Widget build(BuildContext context) =>
      StandardDensity(child: _WeeklySubmissionPage(weekKey: weekKey));
}

class _WeeklySubmissionPage extends StatefulWidget {
  const _WeeklySubmissionPage({this.weekKey});
  final String? weekKey;

  @override
  State<_WeeklySubmissionPage> createState() => _WeeklySubmissionPageState();
}

class _WeeklySubmissionPageState extends State<_WeeklySubmissionPage> {
  final Set<String> _busy = {};
  static final _md = DateFormat('M/d');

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

  static Color colorOf(WeeklySubmissionState s) {
    switch (s) {
      case WeeklySubmissionState.overdue:
        return AppColors.error;
      case WeeklySubmissionState.notSubmitted:
        return AppColors.warning;
      case WeeklySubmissionState.submitted:
      case WeeklySubmissionState.resubmitted:
        return AppColors.info;
      case WeeklySubmissionState.approved:
        return AppColors.success;
      case WeeklySubmissionState.partial:
      case WeeklySubmissionState.skipped:
        return AppColors.primaryDark;
      case WeeklySubmissionState.notLinked:
        return AppColors.onSurfaceVariant;
    }
  }

  Widget _badge(String text, Color c, {Key? key}) => Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        decoration: BoxDecoration(
          color: c.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: c.withValues(alpha: 0.5)),
        ),
        child: Text(text, style: TextStyle(color: c, fontWeight: FontWeight.w700, fontSize: 13)),
      );

  String _details(WeeklySubmissionRow row) {
    final parts = <String>[];
    final at = row.submittedAt;
    if (row.state.hasRequest && at != null) {
      parts.add('提出 ${weeklyDateTimeLabel(at)}');
      if ((row.record?.revision ?? 0) > 1) parts.add('${row.record!.revision}回目');
    }
    if (row.state != WeeklySubmissionState.notLinked || row.noticeCount > 0) {
      parts.add('知らせ ${row.noticeCount}回');
    }
    return parts.join('・');
  }

  Future<void> _resend(WeeklySubmissionRow row) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('知らせを送り直しますか'),
        content: Text('${row.name}さんの保護者へ、来週の利用予定の入力を LINE でもう一度頼みます。'
            '保護者 1 人につき 1 日 1 回までです。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('やめる')),
          FilledButton(
              key: const Key('weeklyResendConfirm'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('送り直す')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy.add(row.customerId));
    String msg;
    try {
      msg = (await WeeklySubmissionService.instance.resend(row.customerId)).message;
    } catch (e) {
      msg = WeeklySubmissionService.describeError(e);
    }
    if (!mounted) return;
    setState(() => _busy.remove(row.customerId));
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  void _showDetail(WeeklySubmissionRow row) {
    final rec = row.record;
    final days = rec?.days ?? const <WeeklySubmissionDay>[];
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('weeklyDetail'),
        title: Text('${row.name}さんの来週の予定（申請）'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (rec?.submittedAt != null)
                  Text(
                      '提出 ${weeklyDateTimeLabel(rec!.submittedAt!)}'
                      '${rec.late ? '（遅れ）' : ''}',
                      style: TextStyle(
                          fontSize: 13,
                          color: rec.late ? AppColors.error : AppColors.onSurfaceVariant)),
                const SizedBox(height: 8),
                for (final d in days)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(width: 84, child: Text(_dayLabel(d.date), style: const TextStyle(fontWeight: FontWeight.w700))),
                      Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(d.text, style: TextStyle(color: d.use ? null : AppColors.onSurfaceVariant)),
                        // お迎え場所（2026-12-13。申請に場所が無ければ「指定なし」）
                        if (d.use)
                          Text(
                              'お迎え場所: ${d.pickup == null ? '指定なし' : pickupPlaceLabel(CustomerService.instance.getCustomerById(row.customerId), d.pickup!, snapshot: d.pickupLabel)}',
                              key: Key('weeklyDetailPlace_${d.date}'),
                              style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
                      ])),
                    ]),
                  ),
                const SizedBox(height: 8),
                const Text('承認と予定への書き込みは「承認する」から行います。',
                    style: TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('閉じる')),
        ],
      ),
    );
  }

  static String _dayLabel(String date) {
    final d = DateTime.tryParse(date);
    if (d == null) return date;
    return '${_md.format(d)}（${WeekUtil.dayOfWeekJp(d.weekday)}）';
  }

  Widget _row(WeeklySubmissionRow row) {
    final id = row.customerId;
    final details = _details(row);
    final overdue = row.state == WeeklySubmissionState.overdue;
    return Card(
      key: Key('weeklyRow_$id'),
      margin: const EdgeInsets.only(bottom: 8),
      shape: overdue
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: AppColors.error.withValues(alpha: 0.6)))
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('${row.name}さん',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: overdue ? AppColors.error : null)),
                _badge(row.state.label, colorOf(row.state), key: Key('weeklyState_$id')),
                if (row.late) _badge('遅れ', AppColors.error, key: Key('weeklyLate_$id')),
              ],
            ),
            if (details.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(details,
                  key: Key('weeklyDetail_$id'),
                  style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (row.state.hasRequest)
                  OutlinedButton.icon(
                    key: Key('weeklyOpen_$id'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: () => _showDetail(row),
                    icon: const Icon(Icons.event_note_outlined, size: 18),
                    label: const Text('中身を見る'),
                  ),
                if (row.state.hasRequest)
                  FilledButton.tonalIcon(
                    key: Key('weeklyApprove_$id'),
                    style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) => WeeklyApprovalDetailScreen(customerId: id))),
                    icon: const Icon(Icons.fact_check_outlined, size: 18),
                    label: Text(row.state.waitingApproval ? '承認する' : '承認を見る'),
                  ),
                if (row.canResend)
                  TextButton.icon(
                    key: Key('weeklyResend_$id'),
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: _busy.contains(id) || !WeeklySubmissionService.instance.enabled
                        ? null
                        : () => _resend(row),
                    icon: const Icon(Icons.send_outlined, size: 18),
                    label: const Text('知らせを送り直す'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _summary(List<WeeklySubmissionRow> rows) {
    final counts = <WeeklySubmissionState, int>{};
    for (final r in rows) {
      counts[r.state] = (counts[r.state] ?? 0) + 1;
    }
    final late = rows.where((r) => r.late).length;
    Widget chip(String text, Color c, {Key? key}) => Chip(
          key: key,
          visualDensity: VisualDensity.compact,
          side: BorderSide(color: c.withValues(alpha: 0.5)),
          backgroundColor: c.withValues(alpha: 0.08),
          label: Text(text, style: TextStyle(color: c, fontWeight: FontWeight.w700)),
        );
    return Wrap(
      key: const Key('weeklySummary'),
      spacing: 8,
      runSpacing: 6,
      children: [
        for (final s in WeeklySubmissionState.values)
          if ((counts[s] ?? 0) > 0) chip('${s.label} ${counts[s]}名', colorOf(s)),
        if (late > 0) chip('うち遅れ $late名', AppColors.error),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        WeeklySubmissionService.instance,
        LineService.instance,
        CustomerService.instance,
      ]),
      builder: (context, _) {
        final svc = WeeklySubmissionService.instance;
        final rows = svc.rows();
        final monday = svc.monday;
        final saturday = monday.add(const Duration(days: 5));
        final isTarget = svc.weekKey == svc.targetWeekKey;
        return Scaffold(
          appBar: AppBar(title: const Text('週の提出状況')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    if (!svc.enabled)
                      Container(
                        key: const Key('weeklyDisabled'),
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.warning.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: AppColors.warning.withValues(alpha: 0.4)),
                        ),
                        child: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            const Text('週の依頼は「使わない」設定です。保護者には何も送りません。'),
                            TextButton(
                              style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                              onPressed: () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                      builder: (_) => const LineAutomationScreen())),
                              child: const Text('設定を開く'),
                            ),
                          ],
                        ),
                      ),
                    Row(children: [
                      IconButton(
                        key: const Key('weeklyPrev'),
                        tooltip: '前の週',
                        icon: const Icon(Icons.chevron_left),
                        onPressed: () => svc.showWeek(
                            WeekUtil.weekKeyFromDate(WeekUtil.previousWeekStart(monday))),
                      ),
                      Expanded(
                        child: Text(
                          '${_md.format(monday)}（月）〜${_md.format(saturday)}（土）'
                          '${isTarget ? '　来週' : ''}',
                          key: const Key('weeklyRange'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        key: const Key('weeklyNext'),
                        tooltip: '次の週',
                        icon: const Icon(Icons.chevron_right),
                        onPressed: isTarget
                            ? null
                            : () => svc.showWeek(
                                WeekUtil.weekKeyFromDate(WeekUtil.nextWeekStart(monday))),
                      ),
                    ]),
                    Text(
                      '期日 ${weeklyDateTimeLabel(svc.deadline)}。'
                      '期日を過ぎた入力も受け付けて「遅れ」と記録します。承認は「承認の画面を開く」から。',
                      key: const Key('weeklyDeadline'),
                      style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        key: const Key('weeklyOpenApproval'),
                        style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                        onPressed: () => Navigator.push(context,
                            MaterialPageRoute<void>(builder: (_) => const WeeklyApprovalScreen())),
                        icon: const Icon(Icons.fact_check_outlined, size: 18),
                        label: const Text('承認の画面を開く'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    _summary(rows),
                    const SizedBox(height: 12),
                    if (rows.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(child: Text('在籍の児童がいません')),
                      ),
                    for (final r in rows) _row(r),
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

