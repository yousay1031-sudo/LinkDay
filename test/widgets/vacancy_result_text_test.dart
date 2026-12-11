// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/notification_log.dart';
import 'package:linkday_app/services/vacancy_notification_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/widgets/vacancy_notice_dialog.dart';

import '../support/layout_checks.dart';

/// 空き枠の通知の結果の言葉（2026-12-11）
///  - 職員に分かる文（起きたこと・次にすること）。「LINE ID」「HTTP」などの言葉を出さない
///  - 細かい番号は「くわしく（問い合わせ用）」を押したときだけ小さく出す
/// 名前はすべて架空
void main() {
  group('文', () {
    String h(NotificationStatus s, {int? http, String? error}) =>
        VacancyResultText.headline(s, httpStatus: http, error: error);

    test('起きたことと次にすること', () {
      expect(h(NotificationStatus.sent), '送りました');
      expect(h(NotificationStatus.duplicate), contains('前に送ってあります'));
      expect(h(NotificationStatus.invalidLineUserId, error: 'LINE の連携の記録が正しくありません（形式）。'),
          'LINE の連携が正しくありません。連携し直してください');
      expect(h(NotificationStatus.invalidLineUserId, error: 'LINE未連携のため送信しませんでした。'),
          contains('保護者に LINE の連携をしてもらってください'));
      expect(h(NotificationStatus.invalidLineUserId, error: 'LINE が連携されていません。'),
          contains('LINE の連携がないため'));
      expect(h(NotificationStatus.invalidLineUserId, error: 'この事業所の在籍中の児童ではありません。'),
          contains('在籍中の児童ではない'));
      expect(h(NotificationStatus.failed, http: 500), 'LINE に送れませんでした。時間をおいてもう一度お試しください');
      expect(h(NotificationStatus.failed), 'LINE に送れませんでした。時間をおいてもう一度お試しください');
      expect(h(NotificationStatus.failed, http: 429), contains('時間をおいて'));
      expect(h(NotificationStatus.failed, http: 400), contains('連携し直して'));
      expect(h(NotificationStatus.failed, error: '月の通数の上限に達したため送りませんでした。'), contains('月の通数の上限'));
      for (final s in NotificationStatus.values) {
        for (final http in [null, 0, 400, 429, 500]) {
          final t = h(s, http: http, error: 'x');
          expect(t, isNot(matches(RegExp(r'HTTP|LINE ID|ID不正|User ID|API'))), reason: '$s $http');
        }
      }
    });

    test('問い合わせ用の細かい情報（番号と応答の中身）。無ければ null', () {
      expect(VacancyResultText.detail(httpStatus: 400, error: 'bad request'), '応答の番号 400 ・ bad request');
      expect(VacancyResultText.detail(httpStatus: 0, error: null), isNull);
      expect(VacancyResultText.detail(), isNull);
    });

    test('まとめの行と履歴の状態にも開発の言葉を出さない', () {
      const r = VacancySendResult(items: [
        VacancySendResultItem(customerId: 'a', childName: '架空 一', status: NotificationStatus.sent),
        VacancySendResultItem(
            customerId: 'b', childName: '架空 二', status: NotificationStatus.failed, httpStatus: 400),
        VacancySendResultItem(
            customerId: 'c', childName: '架空 三', status: NotificationStatus.invalidLineUserId),
      ]);
      expect(r.summaryLabel, '送った 1件 / 送れなかった 1件 / LINE の連携がなく送っていない 1件');
      for (final s in NotificationStatus.values) {
        final log = NotificationLog(customerId: 'a', childName: '架空 一', dateKey: '2026-12-11', status: s);
        expect(log.statusLabel, isNot(matches(RegExp(r'HTTP|LINE ID|ID不正'))));
      }
    });
  });

  for (final w in [390.0, 820.0]) {
    testWidgets('幅 $w: 結果の画面。番号は「くわしく」を押したときだけ出る', (t) async {
      t.view.physicalSize = Size(w, 1400);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      const result = VacancySendResult(items: [
        VacancySendResultItem(customerId: 'a', childName: '架空 一', status: NotificationStatus.sent),
        VacancySendResultItem(
            customerId: 'b',
            childName: '架空 二',
            status: NotificationStatus.failed,
            httpStatus: 400,
            error: 'The request body has 1 error(s)'),
        VacancySendResultItem(
            customerId: 'c',
            childName: '架空 三',
            status: NotificationStatus.invalidLineUserId,
            error: 'LINE の連携の記録が正しくありません（形式）。'),
      ]);
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: const Scaffold(body: VacancySendResultDialog(result: result)),
      ));
      await t.pump();
      expect(t.takeException(), isNull);
      String text(String k) => t.widget<Text>(find.byKey(Key(k))).data!;
      expect(text('vacancyResult_a'), '架空 一 — 送りました');
      expect(text('vacancyResult_b'), contains('LINE に送れませんでした'));
      expect(text('vacancyResult_c'), '架空 三 — LINE の連携が正しくありません。連携し直してください');
      expect(find.textContaining('HTTP'), findsNothing);
      expect(find.textContaining('LINE ID'), findsNothing);
      expect(find.textContaining('応答の番号'), findsNothing, reason: '閉じているときは出さない');
      expect(find.byKey(const Key('vacancyResultDetail_a')), findsNothing, reason: '送れたものには出さない');
      checkTapTargets(t, find.byType(VacancySendResultDialog));
      await t.tap(find.byKey(const Key('vacancyResultDetail_b')));
      await t.pump();
      expect(find.text('応答の番号 400 ・ The request body has 1 error(s)'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
