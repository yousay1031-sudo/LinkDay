// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 問い合わせのときに使う細かい情報を、「くわしく（問い合わせ用）」を押したときだけ小さく出す
class InquiryDetails extends StatefulWidget {
  final String text;
  /// 「くわしく」のボタンのキー（テスト用）
  final Key? toggleKey;
  const InquiryDetails(this.text, {super.key, this.toggleKey});

  @override
  State<InquiryDetails> createState() => _InquiryDetailsState();
}

class _InquiryDetailsState extends State<InquiryDetails> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        TextButton.icon(
          key: widget.toggleKey,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            foregroundColor: AppColors.onSurfaceVariant,
            textStyle: const TextStyle(fontSize: 11),
          ),
          onPressed: () => setState(() => _open = !_open),
          icon: Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16),
          label: Text(_open ? 'くわしくを閉じる' : 'くわしく（問い合わせ用）'),
        ),
        if (_open)
          SelectableText(
            widget.text,
            style: const TextStyle(fontSize: 10, color: AppColors.onSurfaceVariant),
          ),
      ],
    );
  }
}
