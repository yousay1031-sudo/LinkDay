// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/day_ticker.dart';
import '../data/staff_session.dart';
import '../models/pickup_confirmation.dart';
import '../services/attendance_service.dart';
import '../services/customer_service.dart';
import '../services/line_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/vacancy_notification_service.dart';
import '../services/weekly_schedule_service.dart';
import '../theme/app_theme.dart';
import '../widgets/standard_density.dart';
import '../widgets/vacancy_notice_dialog.dart';
import 'line_automation_screen.dart';

/// 利用当日の確認の一覧（段3-C。2026-12-10）
///
/// 児童ごとに、送る前／送った／再送した／はい／中止／電話待ち／LINE 未連携 と、送ったお迎えの時刻・
/// 答えた時刻を出す。職員は「電話で確認した」「電話で中止」を付けられる（担当者の記録付き）。
/// 中止の児童からは、今ある空き枠のお知らせの画面を開ける（自動では送らない）。
class PickupConfirmScreen extends StatelessWidget {
  const PickupConfirmScreen({super.key});

  @override
  Widget build(BuildContext context) => const StandardDensity(child: _PickupConfirmPage());
}

class _PickupConfirmPage extends StatefulWidget {
  const _PickupConfirmPage();

  @override
  State<_PickupConfirmPage> createState() => _PickupConfirmPageState();
}

class _PickupConfirmPageState extends State<_PickupConfirmPage> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    DayTicker.instance.ensureStarted();
    // 今日の予定と出席を読み込んでから一覧を出す（読み込み済みならすぐ）
    final day = PickupConfirmService.instance.today;
    WeeklyScheduleService.instance
        .ensurePickupHistory(day)
        .then((_) => AttendanceService.instance.ensureDate(day))
        .then((_) {
      if (mounted) setState(() {});
    }).catchError((Object _) {});
  }

  static final _hm = DateFormat('H:mm');

  static Color colorOf(PickupConfirmState s) {
    switch (s) {
      case PickupConfirmState.phoneWait:
        return AppColors.error;
      case PickupConfirmState.cancelled:
        return const Color(0xFFB71C1C);
      case PickupConfirmState.confirmingNo:
        return AppColors.warning;
      case PickupConfirmState.yes:
      case PickupConfirmState.phoneOk:
        return AppColors.success;
      case PickupConfirmState.sent:
      case PickupConfirmState.resent:
        return AppColors.info;
      case PickupConfirmState.beforeSend:
      case PickupConfirmState.notLinked:
        return AppColors.onSurfaceVariant;
    }
  }

  Widget _badge(PickupConfirmState s, {Key? key}) => Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: colorOf(s).withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: colorOf(s).withValues(alpha: 0.5)),
        ),
        child: Text(s.label,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: colorOf(s))),
      );

  String _details(PickupConfirmRow row) {
    final r = row.record;
    final parts = <String>['お迎え ${row.pickupLabel}'];
    if (r?.firstSentAt != null) {
      parts.add('送った ${_hm.format(r!.firstSentAt!)}');
      if (r.sendCount >= 2 && r.lastSentAt != null) parts.add('再送 ${_hm.format(r.lastSentAt!)}');
    }
    if (r?.answeredAt != null) parts.add('答えた ${_hm.format(r!.answeredAt!)}');
    return parts.join('・');
  }

  String? _note(PickupConfirmRow row) {
    final r = row.record;
    final sa = r?.staffAction;
    if (sa != null) {
      final t = sa.at == null ? '' : ' ${_hm.format(sa.at!)}';
      return sa.isCancel ? '電話で中止（${sa.staffName}$t）' : '電話で確認（${sa.staffName}$t）';
    }
    if (row.state == PickupConfirmState.cancelled) return 'LINE で中止。予定はお休み、出席の記録があれば欠席にしました';
    if (r?.phoneWaitReasonLabel != null) return r!.phoneWaitReasonLabel;
    if (row.legacyOnly) return '古い形の連携のため当日の確認は送りません（連携し直しが要ります）';
    if (row.state == PickupConfirmState.confirmingNo) return '「いいえ」を押して、中止するかを確かめています';
    return null;
  }

  Future<void> _phoneOk(PickupConfirmRow row) async {
    try {
      await PickupConfirmService.instance.markPhoneOk(row);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('${row.name}さん: 電話で確認しました')));
    } on StaffNotSelectedException {
      // 担当者を選ばなかった（書かない）
    }
  }

  Future<void> _phoneCancel(PickupConfirmRow row) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${row.name}さんを本日中止にしますか'),
        content: const Text('電話で中止と分かったときに使います。\n'
            '予定をお休みにし、出席の記録があれば欠席（保護者から電話で中止（当日））にします。\n'
            '送迎計画は自動では組み直しません。'),
        actions: [
          TextButton(
              key: const Key('pickupCancelNo'),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('やめる')),
          FilledButton(
            key: const Key('pickupCancelYes'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('中止にする'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await PickupConfirmService.instance.cancelByPhone(row);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('${row.name}さん: 本日を中止にしました')));
    } on StaffNotSelectedException {
      // 担当者を選ばなかった
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 空き枠のお知らせの画面を開く（今ある流れ。送るのは職員が「送信する」を押したときだけ）
  Future<void> _vacancy(PickupConfirmRow row) async {
    final svc = VacancyNotificationService.instance;
    final day = PickupConfirmService.instance.today;
    VacancyCandidateResult candidates;
    try {
      candidates = await svc.findCandidates(date: day, absentCustomerIds: [row.customerId]);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('空き枠の候補を探せませんでした')));
      return;
    }
    if (!mounted) return;
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('本日、空き枠を埋められる候補のご家庭はありませんでした')));
      return;
    }
    final result = await VacancyNoticeDialog.show(context,
        candidates: candidates, absentChildName: row.name);
    if (!mounted || !result.shouldSend || result.selected.isEmpty) return;
    setState(() => _busy = true);
    final sent = await svc.sendNotices(
      date: day,
      candidates: result.selected,
      messageOverride: result.message.isEmpty ? null : result.message,
      sourceAbsentCustomerId: row.customerId,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    await VacancySendResultDialog.show(context, sent);
  }

  Widget _row(PickupConfirmRow row) {
    final note = _note(row);
    final id = row.customerId;
    return Card(
      key: Key('pickupRow_$id'),
      margin: const EdgeInsets.only(bottom: 8),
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
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                _badge(row.state, key: Key('pickupState_$id')),
              ],
            ),
            const SizedBox(height: 4),
            Text(_details(row),
                key: Key('pickupDetail_$id'),
                style: const TextStyle(fontSize: 13, color: AppColors.onSurfaceVariant)),
            if (note != null) ...[
              const SizedBox(height: 2),
              Text(note,
                  key: Key('pickupNote_$id'),
                  style: TextStyle(
                      fontSize: 12,
                      color: row.state == PickupConfirmState.phoneWait
                          ? AppColors.error
                          : AppColors.onSurfaceVariant)),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (row.state.canMarkPhoneOk)
                  OutlinedButton.icon(
                    key: Key('pickupPhoneOk_$id'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: _busy ? null : () => _phoneOk(row),
                    icon: const Icon(Icons.phone_in_talk_outlined, size: 18),
                    label: const Text('電話で確認した'),
                  ),
                if (row.state.canCancelByPhone)
                  TextButton.icon(
                    key: Key('pickupPhoneCancel_$id'),
                    style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48), foregroundColor: AppColors.error),
                    onPressed: _busy ? null : () => _phoneCancel(row),
                    icon: const Icon(Icons.event_busy_outlined, size: 18),
                    label: const Text('電話で中止'),
                  ),
                if (row.state == PickupConfirmState.cancelled)
                  FilledButton.tonalIcon(
                    key: Key('pickupVacancy_$id'),
                    style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: _busy ? null : () => _vacancy(row),
                    icon: const Icon(Icons.campaign_outlined, size: 18),
                    label: const Text('空き枠のお知らせ'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _summary(List<PickupConfirmRow> rows) {
    final counts = <PickupConfirmState, int>{};
    for (final r in rows) {
      counts[r.state] = (counts[r.state] ?? 0) + 1;
    }
    return Wrap(
      key: const Key('pickupSummary'),
      spacing: 8,
      runSpacing: 6,
      children: [
        for (final s in PickupConfirmState.values)
          if ((counts[s] ?? 0) > 0)
            Chip(
              visualDensity: VisualDensity.compact,
              side: BorderSide(color: colorOf(s).withValues(alpha: 0.5)),
              backgroundColor: colorOf(s).withValues(alpha: 0.08),
              label: Text('${s.label} ${counts[s]}名',
                  style: TextStyle(color: colorOf(s), fontWeight: FontWeight.w700)),
            ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        PickupConfirmService.instance,
        LineService.instance,
        WeeklyScheduleService.instance,
        AttendanceService.instance,
        CustomerService.instance,
      ]),
      builder: (context, _) {
        final svc = PickupConfirmService.instance;
        final rows = svc.rows();
        final day = svc.today;
        return Scaffold(
          appBar: AppBar(
              title: Text('当日の確認（${DateFormat('M/d').format(day)}）')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    if (!svc.enabled)
                      Container(
                        key: const Key('pickupDisabled'),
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
                            const Text('当日の確認は「使わない」設定です。保護者には何も送りません。'),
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
                    Text(
                      '送る時刻 ${LineService.instance.automation.dayConfirmTime}。'
                      '返事が無いと再送し、それでも無ければ「電話待ち」になります。'
                      '中止になっても送迎計画は自動では組み直しません。',
                      style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    _summary(rows),
                    const SizedBox(height: 12),
                    if (rows.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Center(child: Text('今日の利用の予定はありません')),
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
