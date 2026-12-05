// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// 押せる範囲を 48 に保つ（段2。2026-12-05）。
///
/// パソコンのブラウザでは、Flutter の既定の密度が「詰める」になり、ボタンの高さが 48 → 40 になる
/// （テストの環境は詰めないので気づきにくい）。この下の画面・ダイアログ・下から出る選択は詰めない
class StandardDensity extends StatelessWidget {
  const StandardDensity({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Theme(
      data: t.copyWith(
        visualDensity: VisualDensity.standard,
        // 上のバーの「戻る」などのアイコンのボタンも 48（パソコンでは 40 になる）
        iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(minimumSize: const Size(48, 48))
              .merge(t.iconButtonTheme.style),
        ),
      ),
      child: child,
    );
  }
}
