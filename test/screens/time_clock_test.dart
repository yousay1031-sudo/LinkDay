@Timeout(Duration(seconds: 180))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/data/staff_session.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/staff.dart';
import 'package:linkday_app/models/time_punch.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/time_clock_screen.dart';
import 'package:linkday_app/screens/time_sheet_screen.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/time_clock_service.dart';
import 'package:linkday_app/services/time_sheet_pdf_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_bar_checks.dart';
import '../support/fake_backend.dart';

/// 出勤簿（2026-12-14 段A1・A2）: 打刻・今日の状態・月の出勤簿・直し・印刷
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    TimeClockService.instance.now = DateTime.now;
    await FakeBackend.detach();
  });

  const fuyu = Staff(id: 's-a', name: '職員 冬子');
  const haru = Staff(id: 's-h', name: '職員 春子', loginEnabled: true, hasGoogleEmail: true);
  const admin = FakeBackend.adminStaff;
  DateTime at(int d, int h, int m) => DateTime(2026, 12, d, h, m);

  Future<T> io<T>(WidgetTester t, Future<T> Function() f) async =>
      (await t.runAsync(() async {
        final v = await f();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return v;
      })) as T;

  CollectionReference<Map<String, dynamic>> col(String name) {
    final b = FakeBackend.current;
    return b.db.collection(FsPaths.facilities).doc(b.facilityId).collection(name);
  }

  Future<List<Map<String, dynamic>>> docs(WidgetTester t, String name) async =>
      [for (final d in (await io(t, () => col(name).get())).docs) {...d.data(), '_id': d.id}];

  Future<void> setUpData(WidgetTester t,
          {String? personal, bool enabled = true, bool press = false}) =>
      io(t, () async {
        await FakeBackend.attach(
          staff: const [fuyu, haru, admin],
          currentStaffId: personal == null ? fuyu.id : null,
          personalStaffId: personal,
        );
        if (personal != null) {
          StaffSession.instance.debugSet(
              facilityId: FakeBackend.defaultFacilityId, fixedStaffId: personal);
        }
        TimeClockService.instance.now = () => at(14, 8, 58);
        SettingsService.instance.debugSetSettings(AppSettings(
            timeClockEnabled: enabled,
            breakInputMode: press ? AppSettings.breakModePress : AppSettings.breakModeMinutes));
      });

  Future<void> open(WidgetTester t, Widget home, {Size size = const Size(390, 844)}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: home));
    await io(t, () async {});
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await io(t, () async {});
    await t.pump();
  }

  /// 前からある押した記録（[serverLag] 分あとに受け取った）
  Future<void> seedPunch(WidgetTester t, String id, Staff s, String workDate, PunchKind k,
          DateTime when, {int? br, int serverLag = 0}) =>
      io(t, () => col(FsPaths.timePunches).doc(id).set({
            ...TimePunch(
                    id: id,
                    staffId: s.id,
                    staffName: s.name,
                    workDate: workDate,
                    kind: k,
                    deviceAt: when,
                    breakMinutes: br)
                .toFirestoreData(),
            'serverAt': Timestamp.fromDate(when.add(Duration(minutes: serverLag))),
            'updatedByStaffName': s.name,
          }));

  testWidgets('幅 390・共用の端末: 名前 → 出勤（押せるのは出勤だけ）→ 記録と今日の状態 → 取り消す', (t) async {
    await setUpData(t);
    await open(t, const TimeClockScreen());
    expect(find.textContaining('今日 12月14日（月）の出勤の状況'), findsOneWidget);
    expect(find.text('職員 春子'), findsOneWidget);
    // 共用の端末では月の出勤簿の入口を出さない
    expect(find.byKey(const Key('timeClockMySheet')), findsNothing);
    expect(find.byKey(const Key('timeClockAllSheets')), findsNothing);

    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punchStaffName')), findsOneWidget);
    expect(find.byKey(const Key('punch_in')), findsOneWidget);
    expect(find.byKey(const Key('punch_out')), findsNothing);
    expect(find.byKey(const Key('breakMinutes')), findsNothing);

    await tap(t, find.byKey(const Key('punch_in')));
    expect(find.text('出勤 8:58 を記録しました'), findsOneWidget);
    final ps = await docs(t, FsPaths.timePunches);
    expect(ps.single['staffId'], 's-h');
    expect(ps.single['kind'], 'in');
    expect(ps.single['source'], 'shared');
    expect(ps.single['workDate'], '2026-12-14');
    expect(ps.single['updatedByStaffId'], 's-h'); // 記録した人は押した職員
    expect(ps.single['serverAt'], isNotNull);
    final pr = (await io(t, () => col(FsPaths.staffPresence).doc('s-h').get())).data()!;
    expect(pr['state'], 'working');
    expect(pr['lastRefId'], ps.single['_id']);

    // 取り消す（取り消しの記録を足し、状態を前に戻す）
    await tap(t, find.byKey(const Key('punchUndo')));
    expect(find.text('取り消しました'), findsOneWidget);
    final ps2 = await docs(t, FsPaths.timePunches);
    expect(ps2.length, 2);
    final cancel = ps2.firstWhere((p) => p['kind'] == 'void');
    expect(cancel['voidsPunchId'], ps.single['_id']);
    final pr2 = (await io(t, () => col(FsPaths.staffPresence).doc('s-h').get())).data()!;
    expect(pr2['state'], 'off');
    expect(pr2['lastRefId'], cancel['_id']);
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punchStaffName')), findsNothing); // 一覧に戻った
  });

  testWidgets('幅 390: 出勤中 → 退勤（休憩の分の欄にいつもの 60 分）→ 45 分に直して退勤。数秒で一覧に戻る', (t) async {
    await setUpData(t);
    await open(t, const TimeClockScreen());
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('punch_in')));
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punchStaffName')), findsNothing);
    expect(find.textContaining('出勤中 8:58〜'), findsOneWidget);

    TimeClockService.instance.now = () => at(14, 17, 30);
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punch_in')), findsNothing);
    expect(find.byKey(const Key('punch_breakStart')), findsNothing); // 分で入れる形
    final field = find.byKey(const Key('breakMinutes'));
    expect((t.widget<TextField>(field)).controller!.text, '60');
    await t.enterText(field, '45');
    await tap(t, find.byKey(const Key('punch_out')));
    expect(find.text('退勤 17:30 を記録しました（休憩 45分）'), findsOneWidget);
    final out = (await docs(t, FsPaths.timePunches)).firstWhere((p) => p['kind'] == 'out');
    expect(out['breakMinutes'], 45);
    expect(out['workDate'], '2026-12-14');
    final pr = (await io(t, () => col(FsPaths.staffPresence).doc('s-h').get())).data()!;
    expect(pr['state'], 'done');
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    expect(find.textContaining('退勤済み 8:58〜17:30'), findsOneWidget);
  });

  testWidgets('押して記録する設定: 出勤中は「退勤」と「休憩に入る」、休憩中は「休憩から戻る」だけ', (t) async {
    await setUpData(t, press: true);
    await open(t, const TimeClockScreen());
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('punch_in')));
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punch_out')), findsOneWidget);
    expect(find.byKey(const Key('punch_breakStart')), findsOneWidget);
    expect(find.byKey(const Key('breakMinutes')), findsNothing);
    await tap(t, find.byKey(const Key('punch_breakStart')));
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('punch_breakEnd')), findsOneWidget);
    expect(find.byKey(const Key('punch_out')), findsNothing);
  });

  testWidgets('前回の退勤なし: 出勤はそのまま押せて、知らせを出す', (t) async {
    await setUpData(t);
    await io(t, () async {
      // 2 日前に出勤したまま
      TimeClockService.instance.now = () => at(12, 9, 0);
      TimeClockService.instance.punch(haru, PunchKind.clockIn, noOutHours: 16);
      TimeClockService.instance.now = () => at(14, 8, 58);
    });
    await open(t, const TimeClockScreen());
    expect(find.text('前回の退勤が押されていません'), findsOneWidget);
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    expect(find.textContaining('前回（12/12）の退勤が押されていません'), findsOneWidget);
    expect(find.byKey(const Key('punch_in')), findsOneWidget);
    await tap(t, find.byKey(const Key('punch_in')));
    expect(find.textContaining('前回の退勤が押されていません。あとで直して'), findsOneWidget);
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
  });

  testWidgets('個人のスマホ: ホームのいちばん上に今押せるボタン 1 つ。押すと自分の記録（個人のスマホ）', (t) async {
    await setUpData(t, personal: haru.id);
    await open(t, const HomeScreen());
    expect(find.byKey(const Key('homePunch_in')), findsOneWidget);
    await tap(t, find.byKey(const Key('homePunch_in')));
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('出勤 8:58 を記録しました'), findsOneWidget);
    final p = (await docs(t, FsPaths.timePunches)).single;
    expect(p['source'], 'personal');
    expect(p['staffId'], 's-h');
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('homePunch_out')), findsOneWidget);
    // 退勤は休憩の分を確かめてから
    TimeClockService.instance.now = () => at(14, 17, 30);
    await tap(t, find.byKey(const Key('homePunch_out')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('homeBreakOk')), findsOneWidget);
    await tap(t, find.byKey(const Key('homeBreakOk')));
    await t.pump(const Duration(milliseconds: 500));
    final out = (await docs(t, FsPaths.timePunches)).firstWhere((p) => p['kind'] == 'out');
    expect(out['breakMinutes'], 60);
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    // 個人のスマホは他人の分を押せない
    expect(() => TimeClockService.instance.punch(fuyu, PunchKind.clockIn, noOutHours: 16),
        throwsStateError);
  });

  testWidgets('使わない設定: ホームに出勤簿も打刻のボタンも出さない。使う設定ではホームに出す', (t) async {
    await setUpData(t, personal: haru.id, enabled: false);
    await open(t, const HomeScreen(), size: const Size(1280, 900));
    expect(find.text('出勤簿'), findsNothing);
    expect(find.byKey(const Key('homePunch_in')), findsNothing);
    SettingsService.instance.debugSetSettings(AppSettings(timeClockEnabled: true));
    await t.pumpAndSettle();
    await io(t, () async {});
    await t.pumpAndSettle();
    expect(find.text('出勤簿'), findsOneWidget);
    expect(find.byKey(const Key('homePunch_in')), findsOneWidget);
  });

  testWidgets('本人: 自分の月の出勤簿。行を押して押し忘れの退勤を足す（理由が要る）→ 直しの記録・印刷', (t) async {
    await setUpData(t, personal: haru.id);
    TimeClockService.instance.now = () => at(20, 9, 0);
    await seedPunch(t, 'a1', haru, '2026-12-01', PunchKind.clockIn, at(1, 9, 0));
    await seedPunch(t, 'a2', haru, '2026-12-01', PunchKind.clockOut, at(1, 18, 0), br: 60);
    await seedPunch(t, 'b1', haru, '2026-12-02', PunchKind.clockIn, at(2, 9, 0), serverLag: 40);
    await seedPunch(t, 'c1', fuyu, '2026-12-02', PunchKind.clockIn, at(2, 9, 0));
    List<TimeSheetPrintData>? printed;
    await open(
        t,
        TimeSheetScreen(
            staffId: haru.id,
            staffName: haru.name,
            initialMonth: DateTime(2026, 12),
            printer: (d, y, m) async => printed = d),
        size: const Size(1280, 900));
    expect(find.text('出勤日数　2日'), findsOneWidget);
    expect(find.text('働いた時間　8:00'), findsOneWidget);
    expect(find.text('退勤なし　1回'), findsOneWidget);
    expect(find.text('退勤なし・あとで送った'), findsOneWidget);

    await tap(t, find.byKey(const Key('sheetRow_2026-12-02')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('editKind_out')));
    await t.enterText(find.byKey(const Key('editTime')), '18:00');
    await tap(t, find.byKey(const Key('editSave')));
    expect(find.text('理由を書いてください'), findsOneWidget);
    await t.enterText(find.byKey(const Key('editReason')), '退勤を押し忘れた');
    await tap(t, find.byKey(const Key('editSave')));
    await t.pumpAndSettle();
    final e = (await docs(t, FsPaths.timePunchEdits)).single;
    expect(e['action'], 'addPunch');
    expect(e['punchKind'], 'out');
    expect(e['byRole'], 'self');
    expect(e['reason'], '退勤を押し忘れた');
    expect(e['updatedByStaffId'], 's-h');
    expect((e['at'] as Timestamp).toDate(), at(2, 18, 0));
    await io(t, () async {});
    await t.pumpAndSettle();
    expect(find.text('退勤なし　1回'), findsNothing);
    // 下の「直しの記録」まで動かして確かめる
    final editLine = find.textContaining('押し忘れを足す：退勤 18:00 を足す');
    await t.scrollUntilVisible(editLine, 400, scrollable: find.byType(Scrollable).first);
    expect(editLine, findsOneWidget);

    await tap(t, find.byKey(const Key('sheetPrint')));
    await t.pumpAndSettle();
    expect(printed!.single.staffName, '職員 春子');
    expect(printed!.single.editRows.single[2], '退勤を押し忘れた');
    // 本人の画面では、ほかの職員の記録は出ない（読み方も本人の分だけ）
    expect(printed!.single.rows.where((r) => r.dayKey == '2026-12-02').single.cells[3], '9:00');
  });

  testWidgets('退勤: 休憩の分が出勤から退勤までの時間以上なら確かめる。「直す」なら記録しない・「このまま」なら記録する', (t) async {
    await setUpData(t);
    await open(t, const TimeClockScreen());
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('punch_in')));
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();

    TimeClockService.instance.now = () => at(14, 8, 59); // 出勤 8:58 から 1 分
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('breakMinutes')), '55');
    await tap(t, find.byKey(const Key('punch_out')));
    await t.pumpAndSettle();
    expect(find.text('休憩 55分は、働いた時間 1分より長くなっています。このまま記録しますか'), findsOneWidget);
    await tap(t, find.byKey(const Key('breakLongBack')));
    await t.pumpAndSettle();
    expect((await docs(t, FsPaths.timePunches)).where((p) => p['kind'] == 'out'), isEmpty);
    expect(find.byKey(const Key('punch_out')), findsOneWidget); // 押す前の画面のまま

    await tap(t, find.byKey(const Key('punch_out')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('breakLongOk')));
    await t.pumpAndSettle();
    final out = (await docs(t, FsPaths.timePunches)).singleWhere((p) => p['kind'] == 'out');
    expect(out['breakMinutes'], 55);
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
  });

  testWidgets('退勤: 休憩が短いときは聞かない。個人のスマホでも「直す」なら休憩の欄に戻る', (t) async {
    await setUpData(t, personal: haru.id);
    await open(t, const HomeScreen());
    await tap(t, find.byKey(const Key('homePunch_in')));
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    TimeClockService.instance.now = () => at(14, 9, 58); // 1 時間
    await tap(t, find.byKey(const Key('homePunch_out')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('homeBreakOk'))); // いつもの 60 分 = 1 時間
    await t.pumpAndSettle();
    expect(find.text('休憩 60分は、働いた時間 1時間と同じです。このまま記録しますか'), findsOneWidget);
    await tap(t, find.byKey(const Key('breakLongBack')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('homeBreakOk')), findsOneWidget); // 休憩の欄にもう一度
    await t.enterText(find.byKey(const Key('breakMinutes')), '15');
    await tap(t, find.byKey(const Key('homeBreakOk')));
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const Key('breakLongOk')), findsNothing);
    final out = (await docs(t, FsPaths.timePunches)).singleWhere((p) => p['kind'] == 'out');
    expect(out['breakMinutes'], 15);
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
  });

  test('職員ごとの色: 赤・ピンク・オレンジ・黄（エラー・注意・帯の色）を候補に入れない', () {
    double hue(Color c) => HSVColor.fromColor(c).hue;
    expect(staffColors.length, greaterThanOrEqualTo(6));
    for (final c in staffColors) {
      expect(c, isNot(anyOf(AppColors.error, AppColors.warning, AppColors.primary,
          AppColors.primaryDark, AppColors.primaryLight)));
      final h = hue(c);
      // 赤〜黄（0〜65 度）と、赤紫〜赤（320〜360 度）は使わない
      expect(h > 65 && h < 320, isTrue, reason: '色 ${c.toARGB32().toRadixString(16)} は赤〜黄に近い');
    }
    for (final id in ['dummy-s001', 'dummy-s002', 'dummy-s003', 's-a', 's-h']) {
      expect(staffColors, contains(staffColorOf(id)));
    }
  });

  testWidgets('出勤・退勤の画面の帯はふだんの色（職員ごとの色で塗らない）', (t) async {
    await setUpData(t);
    await open(t, const TimeClockScreen());
    await tap(t, find.byKey(const Key('timeClockStaff_s-h')));
    await t.pumpAndSettle();
    final bar = t.widget<AppBar>(find.byType(AppBar).last);
    expect(bar.backgroundColor, isNull);
    expect(bar.foregroundColor, isNull);
  });

  testWidgets('帯の上のボタン（自分の出勤簿・全員の出勤簿・印刷・全員分を印刷）が帯の色の上で読める', (t) async {
    await setUpData(t, personal: admin.id);
    await open(t, const TimeClockScreen(), size: const Size(1280, 900));
    expect(find.byKey(const Key('timeClockAllSheets')), findsOneWidget);
    expect(find.byKey(const Key('timeClockMySheet')), findsOneWidget);
    expectAppBarReadable(t);
    await open(t, TimeSheetAllScreen(initialMonth: DateTime(2026, 12), printer: (d, y, m) async {}),
        size: const Size(1280, 900));
    expect(find.byKey(const Key('sheetPrintAll')), findsOneWidget);
    expectAppBarReadable(t);
    await open(
        t,
        TimeSheetScreen(
            staffId: admin.id, staffName: admin.name, initialMonth: DateTime(2026, 12), printer: (d, y, m) async {}),
        size: const Size(1280, 900));
    expect(find.byKey(const Key('sheetPrint')), findsOneWidget);
    expectAppBarReadable(t);
  });

  testWidgets('管理者: 全員の出勤簿 → 職員の月の出勤簿 → 直す（印は管理者）。全員分をまとめて印刷', (t) async {
    await setUpData(t, personal: admin.id);
    TimeClockService.instance.now = () => at(20, 9, 0);
    await seedPunch(t, 'a1', haru, '2026-12-01', PunchKind.clockIn, at(1, 9, 0));
    await seedPunch(t, 'a2', haru, '2026-12-01', PunchKind.clockOut, at(1, 18, 0), br: 60);
    await seedPunch(t, 'c1', fuyu, '2026-12-03', PunchKind.clockIn, at(3, 9, 0));
    List<TimeSheetPrintData>? printed;
    await open(t, TimeSheetAllScreen(initialMonth: DateTime(2026, 12), printer: (d, y, m) async => printed = d),
        size: const Size(1280, 900));
    expect(find.byKey(const Key('sheetAll_s-h')), findsOneWidget);
    expect(find.byKey(const Key('sheetAll_s-a')), findsOneWidget);
    await tap(t, find.byKey(const Key('sheetPrintAll')));
    await t.pumpAndSettle();
    expect(printed!.map((p) => p.staffName), containsAll(['職員 春子', '職員 冬子', '管理 一郎']));

    await tap(t, find.byKey(const Key('sheetAll_s-a')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('sheetRow_2026-12-03')));
    await t.pumpAndSettle();
    await tap(t, find.byKey(const Key('editAction_setLeave')));
    await tap(t, find.byKey(const Key('editLeave_paid')));
    await t.enterText(find.byKey(const Key('editReason')), '有休の申し出');
    await tap(t, find.byKey(const Key('editSave')));
    await t.pumpAndSettle();
    final e = (await docs(t, FsPaths.timePunchEdits)).single;
    expect(e['staffId'], 's-a');
    expect(e['byRole'], 'admin');
    expect(e['leaveKind'], 'paid');
    expect(e['updatedByStaffId'], admin.id);
  });

  test('印刷の PDF: A4 縦。職員 1 人 1 枚（2 人なら 2 ページ以上）', () async {
    final ps = [
      for (var d = 1; d <= 28; d++) ...[
        TimePunch(id: 'i$d', staffId: 's-h', staffName: '', workDate: '2026-12-${d.toString().padLeft(2, '0')}',
            kind: PunchKind.clockIn, deviceAt: at(d, 9, 0), serverAt: at(d, 9, 0)),
        TimePunch(id: 'o$d', staffId: 's-h', staffName: '', workDate: '2026-12-${d.toString().padLeft(2, '0')}',
            kind: PunchKind.clockOut, deviceAt: at(d, 18, 0), serverAt: at(d, 18, 0), breakMinutes: 60),
      ],
    ];
    TimeSheetPrintData sheet(String name) => TimeSheetPrintData.from(
        TimeSheetMonth.build(staffId: 's-h', staffName: name, year: 2026, month: 12, punches: ps,
            edits: const [], holidays: const {}, now: at(31, 23, 0), noOutHours: 16, skewMinutes: 10),
        facilityName: '架空の事業所');
    final path = Platform.environment['LINKDAY_PDF_FONT'];
    final font = path != null && File(path).existsSync()
        ? pw.Font.ttf(ByteData.sublistView(Uint8List.fromList(File(path).readAsBytesSync())))
        : null;
    final bytes = await TimeSheetPdfService.buildPdf([sheet('職員 春子'), sheet('職員 夏男')],
        regular: font ?? pw.Font.helvetica(), bold: font ?? pw.Font.helveticaBold());
    expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
    final text = String.fromCharCodes(bytes);
    // A4 縦（595 x 842）
    expect(RegExp(r'/MediaBox\s*\[\s*0\s+0\s+595\.\d+\s+841\.\d+').hasMatch(text), isTrue);
    expect(RegExp(r'/Type\s*/Page(?![s\w])').allMatches(text).length, greaterThanOrEqualTo(2));
    final out = Platform.environment['LINKDAY_PDF_OUT'];
    if (out != null) File('$out/time_sheet.pdf').writeAsBytesSync(bytes);
  });
}
