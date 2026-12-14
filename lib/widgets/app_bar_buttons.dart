// Flutter 3.50 で material.dart 全体が非推奨（ほかの画面と同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// 画面の帯（AppBar）の右に置く、文字つきのボタン。
///
/// ふつうの TextButton は、アプリの決まりで文字がオレンジ（帯と同じ色）になり、
/// 帯の上では見えなくなる（2026-12-14 運転日誌の「月の一覧」）。帯の上の文字のボタンは
/// これを使う（帯の文字の色＝白で書く）。テスト test/ui/app_bar_buttons_test.dart で
/// 帯の上に素の TextButton などが無いことを確かめている。
class AppBarTextButton extends StatelessWidget {
  const AppBarTextButton({
    super.key,
    required this.onPressed,
    required this.icon,
    required this.label,
  });

  final VoidCallback? onPressed;
  final Widget icon;
  final Widget label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = theme.appBarTheme.foregroundColor ?? theme.colorScheme.onPrimary;
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: fg,
        disabledForegroundColor: fg.withValues(alpha: 0.5),
        minimumSize: const Size(48, 48),
      ),
      onPressed: onPressed,
      icon: icon,
      label: label,
    );
  }
}
