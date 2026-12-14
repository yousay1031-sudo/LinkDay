import 'dart:io';

// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:linkday_app/widgets/app_bar_buttons.dart';

import '../support/app_bar_checks.dart';

/// 帯（AppBar）の上のボタンの色（2026-12-14）。
///
/// アプリの決まりで TextButton などの文字はオレンジ（帯と同じ色）になるため、帯の上に素のまま
/// 置くと見えない（運転日誌の「月の一覧」・出勤簿の「印刷」など）。
/// - コードを読んで、帯の actions に素の文字のボタンが無いこと・オレンジを指定していないこと
/// - 実際に作った帯の上で、文字と印の色が帯の色と見分けられること
void main() {
  group('コード: 帯の actions のボタン', () {
    // 帯の actions に置くと、帯と同じ色の文字になるもの（AppBarTextButton を使う）
    final plainButton = RegExp(r'\b(TextButton|OutlinedButton|ElevatedButton|FilledButton)(\.\w+)?\(');
    // 帯の上の色の指定に、帯と同じ系統の色を使っていないか
    final barColor = RegExp(r'AppColors\.primary\w*');
    final ownerName = RegExp(r'([A-Za-z_]\w*)(\.\w+)?\s*$');

    /// actions: を引数に持つ部品の名前。かっこを数えて、actions: を囲む「(」の前の名前を返す
    String ownerOf(String s, int at) {
      var depth = 0;
      for (var x = at - 1; x >= 0; x--) {
        final c = s[x];
        if (c == ')' || c == ']' || c == '}') depth++;
        if (c == '(' || c == '[' || c == '{') {
          if (depth == 0) {
            if (c != '(') return '';
            return ownerName.firstMatch(s.substring(0, x))?.group(1) ?? '';
          }
          depth--;
        }
      }
      return '';
    }

    /// lib の中の、帯（AppBar）の actions: [ … ] の中身（ファイル名:行 → 中身）
    Map<String, String> barActions() {
      final out = <String, String>{};
      final files = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));
      for (final f in files) {
        final s = f.readAsStringSync();
        var i = 0;
        while ((i = s.indexOf('actions:', i)) >= 0) {
          final j = s.indexOf('[', i);
          if (j < 0 || j - i > 20) {
            i += 8;
            continue;
          }
          var d = 0, k = j;
          for (; k < s.length; k++) {
            if (s[k] == '[') d++;
            if (s[k] == ']' && --d == 0) break;
          }
          // 持ち主が AppBar のものだけ（ダイアログ・空の画面の actions は対象外）
          if (const {'AppBar', 'SliverAppBar'}.contains(ownerOf(s, i))) {
            final line = '\n'.allMatches(s.substring(0, i)).length + 1;
            out['${f.path}:$line'] = s.substring(j, k + 1);
          }
          i = k;
        }
      }
      return out;
    }

    test('帯の actions を見つけられる（調べる仕組みが動いている）', () {
      final all = barActions();
      expect(all.keys.where((k) => k.contains('driving_log_screen.dart')), isNotEmpty);
      expect(all.keys.where((k) => k.contains('time_sheet_screen.dart')), isNotEmpty);
      expect(all.length, greaterThan(15));
    });

    test('帯の actions に素の TextButton・OutlinedButton・ElevatedButton・FilledButton を置かない', () {
      final bad = [
        for (final e in barActions().entries)
          for (final m in plainButton.allMatches(e.value)) '${e.key}: ${m.group(0)}',
      ];
      expect(bad, isEmpty, reason: '帯の上の文字のボタンは AppBarTextButton を使う');
    });

    test('帯の actions で帯と同じ系統の色（AppColors.primary…）を指定しない', () {
      final bad = [
        for (final e in barActions().entries)
          for (final m in barColor.allMatches(e.value)) '${e.key}: ${m.group(0)}',
      ];
      expect(bad, isEmpty);
    });
  });

  group('画面: 帯の上の文字と印の色', () {
    Future<void> pumpBar(WidgetTester t, List<Widget> actions) async {
      await t.binding.setSurfaceSize(const Size(1280, 400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(appBar: AppBar(title: const Text('帯'), actions: actions)),
      ));
      await t.pump();
    }

    testWidgets('帯の上の文字のボタン・印のボタン・選ぶ印・数の印は帯の上で読める', (t) async {
      await pumpBar(t, [
        AppBarTextButton(onPressed: () {}, icon: const Icon(Icons.table_chart_outlined), label: const Text('月の一覧')),
        IconButton(onPressed: () {}, icon: const Icon(Icons.refresh)),
        IconButton(
            style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: () {},
            icon: const Icon(Icons.print_outlined)),
        PopupMenuButton<String>(
          icon: const Icon(Icons.download_outlined),
          itemBuilder: (_) => const [PopupMenuItem(value: 'a', child: Text('a'))],
        ),
        IconButton(onPressed: () {}, icon: const Badge(label: Text('3'), child: Icon(Icons.restore))),
      ]);
      expectAppBarReadable(t);
    });

    testWidgets('調べる仕組みが動いている: 素の TextButton は帯の上で読めないと出る', (t) async {
      await pumpBar(t, [
        TextButton.icon(onPressed: () {}, icon: const Icon(Icons.table_chart_outlined), label: const Text('月の一覧')),
      ]);
      final bad = unreadableAppBarItems(t);
      expect(bad.any((b) => b.contains('月の一覧')), isTrue, reason: '$bad');
      expect(bad.any((b) => b.contains('の帯の印')), isTrue, reason: '$bad');
    });
  });
}
