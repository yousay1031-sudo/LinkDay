// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../models/customer.dart';
import '../services/customer_service.dart';
import '../theme/app_theme.dart';
import '../utils/school_year.dart';
import '../widgets/standard_density.dart';
import 'customer_edit_screen.dart';

/// 4 月の進級で確かめる児童（段2 の 3。2026-12-05）
///
/// - 学校の確認が必要な児童: 小6 → 中1、中3 → 高1 に進んだ（学校は未設定として扱う）。
///   新しい学校を入れ、お迎え先も見直す
/// - 卒業の学年の児童: 高3 の次の年度になった。利用が続くかを確かめる
class GradeCheckScreen extends StatelessWidget {
  const GradeCheckScreen({super.key});

  /// 学校の確認が必要な在籍中の児童
  static List<Customer> schoolCheck() => [
        for (final c in CustomerService.instance.getAllCustomers())
          if (c.needsSchoolCheck) c,
      ]..sort((a, b) => a.nameKana.compareTo(b.nameKana));

  /// 卒業の学年になった在籍中の児童
  static List<Customer> graduates() => [
        for (final c in CustomerService.instance.getAllCustomers())
          if (c.isGraduated) c,
      ]..sort((a, b) => a.nameKana.compareTo(b.nameKana));

  @override
  Widget build(BuildContext context) => StandardDensity(child: Builder(builder: _build));

  Widget _build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${SchoolYear.current}年度の進級の確認')),
      body: ListenableBuilder(
        listenable: CustomerService.instance,
        builder: (context, _) {
          final check = schoolCheck(), grads = graduates();
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _header('学校の確認が必要な児童 ${check.length}名',
                      '小学校から中学校、中学校から高校に進んだ児童です。学校は「未設定」として扱っています。'
                      '新しい学校を入れてください。お迎え先も見直してください。'
                      '学校が変わらない児童（義務教育学校など）は「進学しても学校は変わらない」を選びます。'),
                  if (check.isEmpty) _empty(),
                  for (final c in check)
                    _row(context, c,
                        '${c.grade} に進学・前の学校: ${c.previousSchool ?? 'なし'}', 'gradeCheckSchool'),
                  const SizedBox(height: 16),
                  _header('卒業の学年の児童 ${grads.length}名',
                      '高3 の次の年度になった児童です。利用が続くか確かめてください。続かないときは顧客の編集で'
                      '「在籍終了」にします。'),
                  if (grads.isEmpty) _empty(),
                  for (final c in grads)
                    _row(context, c, '卒業（${c.storedSchool ?? '学校なし'}）', 'gradeCheckGrad'),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _header(String title, String help) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          Text(help, style: const TextStyle(fontSize: 12, color: AppColors.onSurfaceVariant)),
        ]),
      );

  Widget _empty() => const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: Text('いません', style: TextStyle(color: AppColors.onSurfaceVariant)),
      );

  Widget _row(BuildContext context, Customer c, String sub, String keyPrefix) => Card(
        key: ValueKey('${keyPrefix}_${c.id}'),
        child: ListTile(
          minTileHeight: 56,
          title: Text(c.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(sub, style: const TextStyle(fontSize: 12)),
          trailing: TextButton(
            key: ValueKey('${keyPrefix}Edit_${c.id}'),
            style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => CustomerEditScreen(customer: c))),
            child: const Text('顧客の編集'),
          ),
        ),
      );
}
