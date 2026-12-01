// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/staff_session.dart';
import 'package:linkday_app/models/staff.dart';
import 'package:linkday_app/widgets/staff_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 担当者を選ぶ画面（2026-12-01）
///
/// - 閉じる前に自分が一番上の画面かを確かめ、下の画面まで閉じない
///   （続けて 2 回押したとき、2 回目が下の画面を閉じていた）
/// - 記録しようとして選ぶ画面が出たとき、担当者を選んだ処理が 2 回走っていた
///   （選ぶ画面と、記録の入口の両方で選んでいた）
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    StaffSession.instance.prompter = null;
    StaffSession.instance.pinVerifier = null;
    await FakeBackend.detach();
  });

  /// 選択の保存に時間がかかる状態を作る（暗証番号の確かめが終わるまで選択が終わらない。
  /// 実機では端末への保存や暗証番号の入力で、選んでから閉じるまでに間がある）
  Future<Completer<bool>> slowSelect(WidgetTester t, String staffId) async {
    final gate = Completer<bool>();
    await t.runAsync(() async {
      await FakeBackend.current.staffCol.doc(staffId).update({Staff.fPinHash: 'x'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    StaffSession.instance.pinVerifier = (_) => gate.future;
    return gate;
  }

  Future<void> attachNoStaff(WidgetTester t) => t.runAsync(() async {
        await FakeBackend.attach(
            staff: const [FakeBackend.staffA, FakeBackend.staffB],
            currentStaffId: null);
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });

  /// 「下の画面」（ホームの上に開いた画面）から担当者を選ぶ画面を開く
  Future<void> openFromLowerScreen(
      WidgetTester t, Future<void> Function(BuildContext) onOpen,
      {bool expectDialog = true}) async {
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (home) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.of(home).push(MaterialPageRoute<void>(
                builder: (ctx) => Scaffold(
                  body: Center(
                    child: TextButton(
                      onPressed: () => onOpen(ctx),
                      child: const Text('下の画面'),
                    ),
                  ),
                ),
              )),
              child: const Text('ホーム'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('ホーム'));
    await t.pumpAndSettle();
    await t.tap(find.text('下の画面'));
    await t.pumpAndSettle();
    if (expectDialog) {
      expect(find.byKey(const Key('staffPickerDialog')), findsOneWidget);
    }
  }

  testWidgets('職員を続けて 2 回押しても、下の画面は閉じない', (t) async {
    await attachNoStaff(t);
    final gate = await slowSelect(t, FakeBackend.staffA.id);
    await openFromLowerScreen(t, (ctx) => showStaffPicker(ctx));
    final tile = find.byKey(Key('staffPick_${FakeBackend.staffA.id}'));
    // 1 回目の選択が終わる前に、もう 1 回押す
    await t.tap(tile);
    await t.pump();
    await t.tap(tile);
    await t.pump();
    gate.complete(true);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('staffPickerDialog')), findsNothing);
    expect(find.text('下の画面'), findsOneWidget, reason: '下の画面まで閉じていない');
    expect(StaffSession.instance.current?.id, FakeBackend.staffA.id);
  });

  testWidgets('職員を押したあと、保存の途中で「閉じる」を押しても、下の画面は閉じない', (t) async {
    await attachNoStaff(t);
    final gate = await slowSelect(t, FakeBackend.staffB.id);
    await openFromLowerScreen(t, (ctx) => showStaffPicker(ctx));
    await t.tap(find.byKey(Key('staffPick_${FakeBackend.staffB.id}')));
    await t.pump();
    await t.tap(find.text('閉じる'));
    await t.pump();
    gate.complete(true);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('staffPickerDialog')), findsNothing);
    expect(find.text('下の画面'), findsOneWidget, reason: '下の画面まで閉じていない');
  });

  testWidgets('記録しようとして選ぶ画面が出たとき、担当者を選んだ処理は 1 回だけ', (t) async {
    await attachNoStaff(t);
    final selected = <String>[];
    final original = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) {
      if (m != null && m.startsWith('[StaffSession] selected')) selected.add(m);
    };
    addTearDown(() => debugPrint = original);

    late BuildContext lower;
    await openFromLowerScreen(t, (ctx) async {
      lower = ctx;
    }, expectDialog: false);
    StaffSession.instance.prompter = () => showStaffPicker(lower);
    Future<Object?>? stamp;
    await t.runAsync(() async {
      stamp = StaffSession.instance.requireStamp();
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await t.pumpAndSettle();
    await t.tap(find.byKey(Key('staffPick_${FakeBackend.staffA.id}')));
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await stamp;
    });
    await t.pumpAndSettle();
    expect(StaffSession.instance.current?.id, FakeBackend.staffA.id);
    expect(selected, hasLength(1), reason: '選んだ処理（保存）が 2 回走っていない');
    expect(find.text('下の画面'), findsOneWidget);
  });

  testWidgets('担当者の帯から開いて選んだときも 1 回だけ（従来どおり）', (t) async {
    await attachNoStaff(t);
    final selected = <String>[];
    final original = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) {
      if (m != null && m.startsWith('[StaffSession] selected')) selected.add(m);
    };
    addTearDown(() => debugPrint = original);
    await openFromLowerScreen(t, (ctx) => showStaffPicker(ctx));
    await t.tap(find.byKey(Key('staffPick_${FakeBackend.staffB.id}')));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await t.pumpAndSettle();
    expect(StaffSession.instance.current?.id, FakeBackend.staffB.id);
    expect(selected, hasLength(1));
  });
}
