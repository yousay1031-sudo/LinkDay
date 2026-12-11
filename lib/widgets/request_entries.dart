// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../screens/pickup_confirm_screen.dart';
import '../screens/weekly_approval_screen.dart';
import '../screens/weekly_submission_screen.dart';
import '../services/customer_service.dart';
import '../services/line_service.dart';
import '../services/pickup_confirm_service.dart';
import '../services/weekly_submission_service.dart';
import '../theme/app_theme.dart';

/// 週の提出状況・承認と、当日の確認を、ふだん使う画面から開く入口（2026-12-11）
///
/// 使わない設定の事業所には出さない（画面がうるさくならないように）。ただし、使わない設定に
/// したあとも承認待ち・電話待ち・当日の中止が残っていれば、それを片づけられるように出す。

/// 週間利用計画の上の「保護者の提出状況」「申請の承認」。表示している週を開く。
/// 人数は、表示している週がアプリの読み込んでいる週（ふだんは依頼の対象の週＝来週）のときだけ出す。
class WeeklyRequestButtons extends StatelessWidget {
  const WeeklyRequestButtons({super.key, required this.weekKey});

  /// 週間利用計画で表示している週
  final String weekKey;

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
        if (!svc.showEntries) return const SizedBox.shrink();
        final c = svc.weekKey == weekKey ? svc.counts : null;
        final overdue = c != null && svc.deadlinePassed && c.unsubmitted > 0;
        final pending = c?.pending ?? 0;
        // 詰めた表示（パソコンのブラウザ）でも、押せる範囲を 48 にする
        final style = OutlinedButton.styleFrom(
          minimumSize: const Size(48, 48),
          visualDensity: VisualDensity.standard,
          tapTargetSize: MaterialTapTargetSize.padded,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        );
        return Container(
          key: const Key('planWeeklyEntries'),
          width: double.infinity,
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Wrap(spacing: 8, runSpacing: 6, children: [
            OutlinedButton.icon(
              key: const Key('planWeeklySubmissions'),
              style: style.copyWith(
                foregroundColor: overdue ? const WidgetStatePropertyAll(AppColors.error) : null,
                side: overdue
                    ? const WidgetStatePropertyAll(BorderSide(color: AppColors.error))
                    : null,
              ),
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => WeeklySubmissionScreen(weekKey: weekKey))),
              icon: const Icon(Icons.date_range_outlined, size: 18),
              label: Text(
                c == null
                    ? '保護者の提出状況'
                    : '保護者の提出状況　提出 ${c.submitted}/${c.requested}名'
                        '${c.unsubmitted > 0 ? '・未提出 ${c.unsubmitted}名' : ''}',
                key: const Key('planWeeklySubmissionsText'),
              ),
            ),
            OutlinedButton.icon(
              key: const Key('planWeeklyApproval'),
              style: style.copyWith(
                foregroundColor: pending > 0 ? const WidgetStatePropertyAll(AppColors.info) : null,
                side: pending > 0
                    ? const WidgetStatePropertyAll(BorderSide(color: AppColors.info, width: 1.5))
                    : null,
                textStyle: pending > 0
                    ? const WidgetStatePropertyAll(TextStyle(fontWeight: FontWeight.w700))
                    : null,
              ),
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => WeeklyApprovalScreen(weekKey: weekKey))),
              icon: const Icon(Icons.fact_check_outlined, size: 18),
              label: Text(
                c == null ? '申請の承認' : '申請の承認　承認待ち $pending名',
                key: const Key('planWeeklyApprovalText'),
              ),
            ),
          ]),
        );
      },
    );
  }
}

/// 当日の確認（今日）の帯: 「電話待ち N名」「当日の中止 N名」。押すと当日の確認の一覧。
/// ホーム・翌日予約選択・送迎計画で使う。keyPrefix で Key を分ける（ホームは 'home'）
class PickupConfirmBanner extends StatelessWidget {
  const PickupConfirmBanner({
    super.key,
    required this.keyPrefix,
    this.title = '当日の確認',
    this.margin = EdgeInsets.zero,
  });

  final String keyPrefix;
  final String title;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([PickupConfirmService.instance, LineService.instance]),
      builder: (context, _) {
        final svc = PickupConfirmService.instance;
        final wait = svc.phoneWaitCount;
        final cancelled = svc.cancelledCount;
        if (!svc.enabled && wait == 0 && cancelled == 0) return const SizedBox.shrink();
        final alert = wait > 0 || cancelled > 0;
        final color = alert ? AppColors.error : AppColors.info;
        Widget mark(String keyName, String text, bool on) => Container(
              key: Key(keyName),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: on ? AppColors.error.withValues(alpha: 0.12) : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                    color: (on ? AppColors.error : AppColors.onSurfaceVariant)
                        .withValues(alpha: 0.5)),
              ),
              child: Text(text,
                  style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: on ? AppColors.error : AppColors.onSurfaceVariant)),
            );
        return Padding(
          padding: margin,
          child: Material(
            color: color.withValues(alpha: 0.06),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: color.withValues(alpha: 0.4)),
            ),
            child: InkWell(
              key: Key('${keyPrefix}PickupConfirm'),
              borderRadius: BorderRadius.circular(12),
              onTap: () => Navigator.push(context,
                  MaterialPageRoute<void>(builder: (_) => const PickupConfirmScreen())),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(children: [
                    Icon(Icons.fact_check_outlined, size: 18, color: color),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
                          mark('${keyPrefix}PhoneWait', '電話待ち $wait名', wait > 0),
                          mark('${keyPrefix}DayCancel', '当日の中止 $cancelled名', cancelled > 0),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right, color: color),
                  ]),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
