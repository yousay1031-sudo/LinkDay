// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 折りたためる欄を「すべて開く」で開く（設定: 'settings'、LINE の自動送信: 'lineAuto'）。
/// 欄の中身を操作するテストで、画面を開いた直後に呼ぶ。
Future<void> openAllFolds(WidgetTester t, String prefix) async {
  final f = find.byKey(Key('${prefix}OpenAll'));
  await t.ensureVisible(f);
  await t.tap(f);
  await t.pump();
}
