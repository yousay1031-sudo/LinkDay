@Timeout(Duration(seconds: 180))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
// Flutter 3.50 で material.dart 全体が非推奨（既存テストと同じ読み込みに揃える）
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/data/staff_session.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/shift.dart';
import 'package:linkday_app/models/staff.dart';
import 'package:linkday_app/screens/home_screen.dart';
import 'package:linkday_app/screens/shift_screen.dart';
import 'package:linkday_app/screens/time_sheet_screen.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:linkday_app/services/shift_pdf_service.dart';
import 'package:linkday_app/services/shift_service.dart';
import 'package:linkday_app/services/time_clock_service.dart';
import 'package:linkday_app/theme/app_theme.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_bar_checks.dart';
import '../support/fake_backend.dart';

/// シフトの表と事業所の暦（2026-12-14 段B0・B1）
void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() async {
    TimeClockService.instance.now = DateTime.now;
    await FakeBackend.detach();
  });

  const fuyu = Staff(id: 's-a', name: '職員 冬子', workDays: [1, 2, 3, 4]);
  const haru = Staff(id: 's-h', name: '職員 春子', loginEnabled: true, hasGoogleEmail: true);
  const admin = FakeBackend.adminStaff;
  const gone = Staff(id: 's-g', name: '職員 去子', isActive: false);
  final jan = DateTime(2027, 1);

  Future<T> io<T>(WidgetTester t, Future<T> Function() f) async =>
      (await t.runAsync(() async {
        final v = await f();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        return v;
      })) as T;

  DocumentReference<Map<String, dynamic>> monthDoc(String col, String id) {
    final b = FakeBackend.current;
    return b.db.collection(FsPaths.facilities).doc(b.facilityId).collection(col).doc(id);
  }

  Future<Map<String, dynamic>> shiftDoc(WidgetTester t, [String id = '2027-01']) async =>
      (await io(t, () => monthDoc(FsPaths.shiftMonths, id).get())).data() ?? {};

  Future<Map<String, dynamic>> calDoc(WidgetTester t, [String id = '2027-01']) async =>
      (await io(t, () => monthDoc(FsPaths.calendarMonths, id).get())).data() ?? {};

  /// [personal] が null なら共用の端末（担当者は冬子）
  Future<void> setUpData(WidgetTester t, {String? personal, bool enabled = true}) => io(t, () async {
        await FakeBackend.attach(
          staff: const [fuyu, haru, admin, gone],
          currentStaffId: personal == null ? fuyu.id : null,
          personalStaffId: personal,
        );
        if (personal != null) {
          StaffSession.instance.debugSet(facilityId: FakeBackend.defaultFacilityId, fixedStaffId: personal);
        }
        SettingsService.instance.debugSetSettings(AppSettings(
          shiftEnabled: enabled,
          holidaysAdded: const {},
          shiftKinds: const [ShiftKind(code: 'c1', label: '研修', key: 'T', countsAsWork: true)],
        ));
      });

  Future<void> open(WidgetTester t, Widget home, {Size size = const Size(1280, 900)}) async {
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
    await t.pumpAndSettle();
  }

  Future<void> key(WidgetTester t, LogicalKeyboardKey k) async {
    await t.sendKeyEvent(k);
    await io(t, () async {});
    await t.pumpAndSettle();
  }

  Text cellText(WidgetTester t, String k) => t.widget<Text>(
      find.descendant(of: find.byKey(Key(k)), matching: find.byType(Text)).first);

  testWidgets('管理者・1280: 上に開所日と予定の行、職員 × 日付、下に出勤の人数。マスを押して「休」を選ぶ', (t) async {
    await setUpData(t, personal: admin.id);
    await io(t, () => monthDoc(FsPaths.calendarMonths, '2027-01').set({
          'days': {
            '03': {'open': true, 'event': '架空の新年会'},
          },
        }));
    await open(t, ShiftScreen(initialMonth: jan));
    expect(find.text('2027年1月'), findsOneWidget);
    // 1/1 は祝日（元日）→「祝」。1/3 は日曜でも行事で開所（○）。1/10 は日曜（休業）
    expect(cellText(t, 'calOpen_1').data, '○');
    expect(cellText(t, 'calOpen_3').data, '○');
    expect(cellText(t, 'calEvent_3').data, '架空の新年会');
    expect(cellText(t, 'calOpen_10').data, '');
    // 在籍終了の職員は、入力の無い月は出さない
    expect(find.text('職員 去子（在籍終了）'), findsNothing);
    expect(cellText(t, 'shiftCount_4').data, '3');
    expect(cellText(t, 'shiftCount_10').data, '0');

    await tap(t, find.byKey(const Key('shiftCell_s-a_4')));
    expect(find.text('職員 冬子　1月4日（月）'), findsOneWidget);
    await tap(t, find.byKey(const Key('shiftKind_off')));
    await tap(t, find.byKey(const Key('shiftCellSave')));
    expect((await shiftDoc(t))['cells'], {
      's-a': {
        '04': {'k': 'off'}
      }
    });
    expect(cellText(t, 'shiftCell_s-a_4').data, '休');
    expect(cellText(t, 'shiftCount_4').data, '2');
    expectAppBarReadable(t);
  });

  testWidgets('管理者・1280: キーボード（矢印で移る・キーで選ぶ・Delete で空・Enter で開く）と時刻', (t) async {
    await setUpData(t, personal: admin.id);
    await open(t, ShiftScreen(initialMonth: jan));
    // 最初は 1 行目（冬子）の 1 日
    await key(t, LogicalKeyboardKey.arrowRight); // 2 日
    await key(t, LogicalKeyboardKey.arrowDown); // 春子
    await key(t, LogicalKeyboardKey.keyU); // 有休 → 3 日へ
    await key(t, LogicalKeyboardKey.keyK); // 希望休 → 4 日へ
    await key(t, LogicalKeyboardKey.keyT); // 足した種類（研修）→ 5 日へ
    await key(t, LogicalKeyboardKey.keyQ); // 使っていないキーは何もしない
    var cells = (await shiftDoc(t))['cells'] as Map;
    expect(cells['s-h'], {
      '02': {'k': 'paid'},
      '03': {'k': 'wish'},
      '04': {'k': 'c1'},
    });
    expect(cellText(t, 'shiftCell_s-h_4').data, '研修');
    await key(t, LogicalKeyboardKey.arrowLeft); // 4 日
    await key(t, LogicalKeyboardKey.arrowLeft); // 3 日
    await key(t, LogicalKeyboardKey.delete); // 空 → 4 日へ
    cells = (await shiftDoc(t))['cells'] as Map;
    expect(cells['s-h'], {
      '02': {'k': 'paid'},
      '04': {'k': 'c1'},
    });
    // Enter で開いて時刻（早く帰る日）
    await key(t, LogicalKeyboardKey.enter);
    expect(find.text('職員 春子　1月4日（月）'), findsOneWidget);
    await tap(t, find.byKey(const Key('shiftKindClear')));
    await t.enterText(find.byKey(const Key('shiftTo')), '15時');
    await tap(t, find.byKey(const Key('shiftCellSave')));
    expect(find.byKey(const Key('shiftCellError')), findsOneWidget);
    await t.enterText(find.byKey(const Key('shiftTo')), '15:00');
    await tap(t, find.byKey(const Key('shiftCellSave')));
    cells = (await shiftDoc(t))['cells'] as Map;
    expect(cells['s-h']['04'], {'to': '15:00'});
    expect(find.text('〜15:00'), findsOneWidget);
  });

  testWidgets('2 人が同時に直しても、ほかのマス・日を消さない（1 マス・1 日ずつ書く）', (t) async {
    await setUpData(t, personal: admin.id);
    final svc = ShiftService.instance;
    await io(t, () async {
      await svc.setCell(2027, 1, 's-a', 5, const ShiftCell(kind: ShiftKind.off));
      await svc.setCell(2027, 1, 's-h', 5, const ShiftCell(kind: ShiftKind.paid, from: '9:00'));
      await svc.setCell(2027, 1, 's-a', 6, const ShiftCell(kind: ShiftKind.wish));
      // 時刻を外すと、その項目だけ消える
      await svc.setCell(2027, 1, 's-h', 5, const ShiftCell(kind: ShiftKind.paid));
      await svc.setCell(2027, 1, 's-a', 6, null);
      await svc.setOpen(2027, 1, 9, false);
      await svc.setEvent(2027, 1, 9, '架空の研修日');
      await svc.setEvent(2027, 1, 3, '架空の会');
      await svc.setOpen(2027, 1, 9, null);
    });
    expect((await shiftDoc(t))['cells'], {
      's-a': {
        '05': {'k': 'off'}
      },
      's-h': {
        '05': {'k': 'paid'}
      },
    });
    final days = (await calDoc(t))['days'] as Map;
    expect(days['09'], {'event': '架空の研修日'});
    expect(days['03'], {'event': '架空の会'});
    expect((await shiftDoc(t))['updatedByStaffName'], admin.name);
  });

  testWidgets('管理者: 開所日の行を押して休業日に・行事の名前。ふだんに戻すと切り替えは消える', (t) async {
    await setUpData(t, personal: admin.id);
    await open(t, ShiftScreen(initialMonth: jan));
    await tap(t, find.byKey(const Key('calOpen_9'))); // 1/9 土曜
    expect(find.text('ふだんの設定では開所日です'), findsOneWidget);
    await tap(t, find.byKey(const Key('calSetClosed')));
    await t.enterText(find.byKey(const Key('calEventField')), '架空の大掃除');
    await tap(t, find.byKey(const Key('calSave')));
    expect((await calDoc(t))['days'], {
      '09': {'open': false, 'event': '架空の大掃除'}
    });
    expect(cellText(t, 'calOpen_9').data, '');
    expect(cellText(t, 'shiftCount_9').data, '0');
    await tap(t, find.byKey(const Key('calEvent_9')));
    await tap(t, find.byKey(const Key('calSetOpen')));
    await tap(t, find.byKey(const Key('calSave')));
    expect((await calDoc(t))['days'], {
      '09': {'event': '架空の大掃除'}
    });
    expect(cellText(t, 'calOpen_9').data, '○');
  });

  testWidgets('共用の端末: 全員分の表を見るだけ（押しても開かない・写す・並び順は無い）。書こうとしても断る', (t) async {
    await setUpData(t);
    await io(t, () => monthDoc(FsPaths.shiftMonths, '2027-01').set({
          'cells': {
            's-h': {
              '05': {'k': 'off'}
            },
            's-g': {
              '06': {'k': 'paid'}
            },
          },
        }));
    await open(t, ShiftScreen(initialMonth: jan));
    expect(cellText(t, 'shiftCell_s-h_5').data, '休');
    // 在籍終了でも、その月に入力があれば出す
    expect(find.text('職員 去子（在籍終了）'), findsOneWidget);
    expect(find.textContaining('シフトを直せるのは管理者です'), findsOneWidget);
    expect(find.byKey(const Key('shiftMenu')), findsNothing);
    await t.tap(find.byKey(const Key('shiftCell_s-h_6')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('shiftCellSave')), findsNothing);
    await t.tap(find.byKey(const Key('calOpen_6')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('calSave')), findsNothing);
    expect(ShiftService.canEdit, isFalse);
    final refused = await io(t, () async {
      try {
        await ShiftService.instance.setCell(2027, 1, 's-h', 7, null);
        return false;
      } on StateError {
        return true;
      }
    });
    expect(refused, isTrue);
    expectAppBarReadable(t);
  });

  testWidgets('管理者でない個人アカウント: 見るだけ', (t) async {
    await setUpData(t, personal: haru.id);
    await open(t, ShiftScreen(initialMonth: jan));
    expect(ShiftService.canEdit, isFalse);
    expect(find.byKey(const Key('shiftMenu')), findsNothing);
    expect(find.textContaining('シフトを直せるのは管理者です'), findsOneWidget);
  });

  testWidgets('390・管理者: 表は見るだけ。日ごとの一覧・人ごとの一覧から直す', (t) async {
    await setUpData(t, personal: admin.id);
    await open(t, ShiftScreen(initialMonth: jan), size: const Size(390, 844));
    expect(find.textContaining('表は見るだけです'), findsOneWidget);
    // 横に動かしても、名前の列は止まったまま（誰の行か分かる）
    final nameX = t.getTopLeft(find.text('職員 春子').first).dx;
    final day1X = t.getTopLeft(find.byKey(const Key('shiftCell_s-h_1'))).dx;
    await t.drag(find.byKey(const Key('shiftGrid')), const Offset(-300, 0));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('職員 春子').first).dx, nameX);
    expect(t.getTopLeft(find.byKey(const Key('shiftCell_s-h_1'))).dx, lessThan(day1X - 200));
    // 表のマスを押しても開かない
    await t.tap(find.byKey(const Key('shiftCell_s-a_10')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('shiftCellSave')), findsNothing);
    // 日ごと: 1/1（祝日・開所）→ 次の日 → 春子を押して「休」
    expect(find.text('1月1日（金・祝）'), findsOneWidget);
    await tap(t, find.byKey(const Key('shiftDayNext')));
    expect(find.text('1月2日（土）'), findsOneWidget);
    await tap(t, find.byKey(const Key('shiftDayStaff_s-h')));
    await tap(t, find.byKey(const Key('shiftKind_off')));
    await tap(t, find.byKey(const Key('shiftCellSave')));
    expect(((await shiftDoc(t))['cells'] as Map)['s-h'], {
      '02': {'k': 'off'}
    });
    // その日を休業日に（日ごとの見出しから）
    await tap(t, find.byKey(const Key('shiftDayCal')));
    await tap(t, find.byKey(const Key('calSetClosed')));
    await tap(t, find.byKey(const Key('calSave')));
    expect((await calDoc(t))['days'], {
      '02': {'open': false}
    });
    // 人ごと: 冬子 → 1/5 に「有休」
    await tap(t, find.byKey(const Key('shiftByStaff')));
    await tap(t, find.byKey(const Key('shiftPickStaff_s-a')));
    await t.scrollUntilVisible(find.byKey(const Key('shiftStaffDay_5')), 200,
        scrollable: find.byType(Scrollable).first);
    await tap(t, find.byKey(const Key('shiftStaffDay_5')));
    await tap(t, find.byKey(const Key('shiftKind_paid')));
    await tap(t, find.byKey(const Key('shiftCellSave')));
    expect(((await shiftDoc(t))['cells'] as Map)['s-a'], {
      '05': {'k': 'paid'}
    });
    expectAppBarReadable(t);
  });

  testWidgets('前の月から同じ曜日の並びで写す・勤務日から下書き（入っているマス・休業日はそのまま）', (t) async {
    await setUpData(t, personal: admin.id);
    await io(t, () async {
      await monthDoc(FsPaths.shiftMonths, '2026-12').set({
        'cells': {
          's-h': {
            '03': {'k': 'off'}, // 1 回目の木曜
            '06': {'k': 'wish'}, // 1 回目の日曜
          },
        },
      });
      await monthDoc(FsPaths.shiftMonths, '2027-01').set({
        'cells': {
          's-a': {
            '01': {'k': 'paid'}
          },
        },
      });
    });
    await open(t, ShiftScreen(initialMonth: jan));
    await tap(t, find.byKey(const Key('shiftMenu')));
    await tap(t, find.byKey(const Key('shiftCopyPrev')));
    await tap(t, find.byKey(const Key('shiftConfirmOk')));
    expect(find.text('1 マスに入れました'), findsOneWidget);
    var cells = (await shiftDoc(t))['cells'] as Map;
    expect(cells['s-h'], {
      '07': {'k': 'off'}
    });
    // 勤務日（冬子は月〜木）から: 金・土に「休」。1/1 は入っている
    await t.pump(const Duration(seconds: 5));
    await tap(t, find.byKey(const Key('shiftMenu')));
    await tap(t, find.byKey(const Key('shiftDraftWorkDays')));
    await tap(t, find.byKey(const Key('shiftConfirmOk')));
    cells = (await shiftDoc(t))['cells'] as Map;
    expect((cells['s-a'] as Map).keys.toList()..sort(),
        ['01', '02', '08', '09', '15', '16', '22', '23', '29', '30']);
    expect(cells['s-a']['01'], {'k': 'paid'});
    expect(cells['s-a']['08'], {'k': 'off'});
    // 勤務日の登録が無い春子・管理者には入れない
    expect(cells['s-h'], {
      '07': {'k': 'off'}
    });
    expect(cells.containsKey(admin.id), isFalse);
  });

  testWidgets('職員の並び順: 手で並べ替える・登録の順に戻す', (t) async {
    await setUpData(t, personal: admin.id);
    await open(t, ShiftScreen(initialMonth: jan));
    double y(String id) => t.getTopLeft(find.byKey(Key('shiftCell_${id}_1'))).dy;
    expect(y('s-a') < y('s-h'), isTrue);
    await tap(t, find.byKey(const Key('shiftMenu')));
    await tap(t, find.byKey(const Key('shiftOrder')));
    await tap(t, find.byKey(const Key('shiftOrderDown_s-a')));
    await tap(t, find.byKey(const Key('shiftOrderSave')));
    expect(SettingsService.instance.getSettings().shiftStaffOrder, ['s-h', 's-a', admin.id]);
    expect(y('s-h') < y('s-a'), isTrue);
    await tap(t, find.byKey(const Key('shiftMenu')));
    await tap(t, find.byKey(const Key('shiftOrder')));
    await tap(t, find.byKey(const Key('shiftOrderReset')));
    expect(SettingsService.instance.getSettings().shiftStaffOrder, isEmpty);
    expect(y('s-a') < y('s-h'), isTrue);
  });

  testWidgets('印刷: 表と同じ並び（開所日・予定・職員・出勤の人数）。A4 横 1 枚の PDF', (t) async {
    await setUpData(t);
    await io(t, () async {
      await monthDoc(FsPaths.shiftMonths, '2027-01').set({
        'cells': {
          's-h': {
            '04': {'k': 'off'},
            '05': {'to': '15:00'},
          },
        },
      });
      await monthDoc(FsPaths.calendarMonths, '2027-01').set({
        'days': {
          '03': {'open': true, 'event': '架空の新年会'}
        },
      });
    });
    ShiftPrintData? printed;
    await open(t, ShiftScreen(initialMonth: jan, printer: (d) async => printed = d));
    await tap(t, find.byKey(const Key('shiftPrint')));
    final d = printed!;
    expect(d.title, 'シフト表　2027年1月');
    expect(d.days.length, 31);
    expect(ShiftPrintData.weekdayCell(d.days[0]), '祝');
    expect(ShiftPrintData.openCell(d.days[2]), '○');
    expect(d.days[2].event, '架空の新年会');
    expect([for (final s in d.staff) s.name], ['職員 冬子', '職員 春子', admin.name]);
    expect(d.staff[1].cells[3], '休');
    expect(d.staff[1].cells[4], '〜15:00');
    expect(d.counts[3], 2);
    expect(d.counts[2], 3);

    // 印刷のマスは数字の途中で折り返さない（種類と時刻の間・「〜」のあとで改行）
    expect(ShiftPrintData.cellLines('休'), '休');
    expect(ShiftPrintData.cellLines('〜15:00'), '〜15:00');
    expect(ShiftPrintData.cellLines('9:00〜15:00'), '9:00〜\n15:00');
    expect(ShiftPrintData.cellLines('有休 〜15:00'), '有休\n〜15:00');
    expect(ShiftPrintData.cellLines('出勤 9:00〜15:00'), '出勤\n9:00〜15:00');

    final path = Platform.environment['LINKDAY_PDF_FONT'];
    final font = path != null && File(path).existsSync()
        ? pw.Font.ttf(ByteData.sublistView(Uint8List.fromList(File(path).readAsBytesSync())))
        : null;
    final bytes = await io(t, () => ShiftPdfService.buildPdf(d,
        regular: font ?? pw.Font.helvetica(), bold: font ?? pw.Font.helveticaBold()));
    final text = String.fromCharCodes(bytes);
    expect(text.startsWith('%PDF-'), isTrue);
    // A4 横（842 x 595）で 1 枚
    expect(RegExp(r'/MediaBox\s*\[\s*0\s+0\s+841\.\d+\s+595\.\d+').hasMatch(text), isTrue);
    expect(RegExp(r'/Type\s*/Page(?![s\w])').allMatches(text).length, 1);
    final out = Platform.environment['LINKDAY_PDF_OUT'];
    if (out != null) File('$out/shift.pdf').writeAsBytesSync(bytes);
  });

  testWidgets('使わない設定ではホームにシフトを出さない。使う設定では出す（共用の端末でも）', (t) async {
    await setUpData(t, enabled: false);
    await open(t, const HomeScreen());
    expect(find.text('シフト'), findsNothing);
    SettingsService.instance.debugSetSettings(AppSettings(shiftEnabled: true));
    await t.pumpAndSettle();
    await t.scrollUntilVisible(find.text('シフト'), 200, scrollable: find.byType(Scrollable).last);
    expect(find.text('シフト'), findsOneWidget);
  });

  testWidgets('月の出勤簿: シフトを使う設定のとき、各行にシフトの予定を薄く並べる', (t) async {
    await setUpData(t, personal: haru.id);
    TimeClockService.instance.now = () => DateTime(2027, 1, 20, 9);
    SettingsService.instance.debugSetSettings(AppSettings(timeClockEnabled: true, shiftEnabled: true));
    await io(t, () async {
      await monthDoc(FsPaths.shiftMonths, '2027-01').set({
        'cells': {
          's-h': {
            '04': {'k': 'off'},
            '05': {'k': 'paid'},
            '06': {'to': '15:00'},
          },
        },
      });
      await monthDoc(FsPaths.calendarMonths, '2027-01').set({
        'days': {
          '09': {'open': false}
        },
      });
    });
    await open(t, TimeSheetScreen(staffId: haru.id, staffName: haru.name, initialMonth: jan, printer: (d, y, m) async {}));
    expect(find.text('シフトの予定'), findsOneWidget);
    String plan(String day) => cellText(t, 'sheetPlan_2027-01-$day').data!;
    expect(plan('04'), '休');
    expect(plan('05'), '有休');
    expect(plan('06'), '出勤 〜15:00');
    expect(plan('07'), '出勤');
    expect(plan('09'), '休業日');
    expect(plan('10'), '休業日');

    // 使わない設定では出さない
    SettingsService.instance.debugSetSettings(AppSettings(timeClockEnabled: true));
    await open(t, TimeSheetScreen(staffId: haru.id, staffName: haru.name, initialMonth: jan, printer: (d, y, m) async {}));
    expect(find.text('シフトの予定'), findsNothing);
  });
}
