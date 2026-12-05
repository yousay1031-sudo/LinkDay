// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 画面の中に見えている、押せるもの（ボタン・チップ）の大きさが 48 以上か（段2 で追加）。
/// 文字だけのボタン（TextButton）は高さだけを見る
void checkTapTargets(WidgetTester t, Finder scope) {
  final screen = Offset.zero & t.view.physicalSize / t.view.devicePixelRatio;
  final types = <Type, bool>{
    IconButton: true,
    OutlinedButton: false,
    FilledButton: false,
    ElevatedButton: false,
    TextButton: false,
    InputChip: false,
    ActionChip: false,
    FilterChip: false,
    PopupMenuButton: true,
  };
  for (final MapEntry(key: type, value: square) in types.entries) {
    final f = find.descendant(of: scope, matching: find.byType(type));
    for (final e in f.evaluate()) {
      final box = e.renderObject;
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final r = box.localToGlobal(Offset.zero) & box.size;
      if (!screen.overlaps(r) || r.height < 1) continue;
      // スクロールの外で切れているものは見ない
      if (r.top < screen.top || r.bottom > screen.bottom) continue;
      expect(r.height, greaterThanOrEqualTo(47.5), reason: '$type の高さ ${r.height} (${e.widget.key})');
      if (square) {
        expect(r.width, greaterThanOrEqualTo(47.5), reason: '$type の幅 ${r.width} (${e.widget.key})');
      }
    }
  }
}

/// 並べたものが重ならないか
void checkNoOverlap(WidgetTester t, List<Finder> items) {
  final rects = [for (final f in items) t.getRect(f)];
  for (var i = 0; i < rects.length; i++) {
    for (var j = i + 1; j < rects.length; j++) {
      final o = rects[i].intersect(rects[j]);
      expect(o.width > 0.5 && o.height > 0.5, isFalse,
          reason: '${items[i]} と ${items[j]} が重なる');
    }
  }
}
