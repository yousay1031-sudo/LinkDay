// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 帯（AppBar）の上の文字と印が、帯の色の上で読めるか（2026-12-14 運転日誌の「月の一覧」が
/// 帯と同じオレンジで見えなかった）。
///
/// 帯の白い文字（オレンジの上で約 2.7:1。アプリの見出しと同じ）を基準に、2.5:1 より低い色を
/// 見えにくいとする（帯と同じ色・近い色を見つける）。
const double minAppBarContrast = 2.5;

/// 2 色のコントラスト比（1〜21）
double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

Color _over(Color fg, Color bg) => Color.alphaBlend(fg, bg);

/// 画面にあるすべての帯について、帯の中の文字と印の色が読めるかを確かめる。
/// 読めないものを「どの帯の・何が・何色か」の一覧で返す（空なら OK）
List<String> unreadableAppBarItems(WidgetTester t) {
  final bad = <String>[];
  for (final barEl in find.byType(AppBar).evaluate()) {
    final bar = barEl.widget as AppBar;
    final theme = Theme.of(barEl);
    final bg = bar.backgroundColor ?? theme.appBarTheme.backgroundColor ?? theme.colorScheme.surface;
    final title = bar.title is Text ? (bar.title as Text).data : '${bar.title?.runtimeType}';
    for (final el in find.descendant(of: find.byWidget(bar), matching: find.byType(RichText)).evaluate()) {
      final rt = el.widget as RichText;
      final c = rt.text.style?.color;
      final label = rt.text.toPlainText();
      // 印（アイコンの字形）は下の Icon で見る
      if (c == null || label.trim().isEmpty || label.runes.every((r) => r >= 0xE000 && r <= 0xF8FF)) continue;
      final r = contrastRatio(_over(c, bg), bg);
      if (r < minAppBarContrast) bad.add('「$title」の帯の文字「$label」: ${r.toStringAsFixed(2)}:1');
    }
    for (final el in find.descendant(of: find.byWidget(bar), matching: find.byType(Icon)).evaluate()) {
      final icon = el.widget as Icon;
      final c = icon.color ?? IconTheme.of(el).color;
      if (c == null) continue;
      final r = contrastRatio(_over(c, bg), bg);
      if (r < minAppBarContrast) {
        bad.add('「$title」の帯の印 ${icon.icon?.codePoint.toRadixString(16)}: ${r.toStringAsFixed(2)}:1');
      }
    }
  }
  return bad;
}

void expectAppBarReadable(WidgetTester t) {
  expect(find.byType(AppBar), findsWidgets);
  expect(unreadableAppBarItems(t), isEmpty);
}
