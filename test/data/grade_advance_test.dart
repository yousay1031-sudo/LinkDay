import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/screens/grade_check_screen.dart';
import 'package:linkday_app/services/customer_export_service.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/utils/school_year.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 4 月の進級（段2 の 3。2026-12-05）。日付は時計を差し替えて確かめる
Customer _kid(String grade,
        {int? year,
        String? school = '架空第一小学校',
        bool noAuto = false,
        bool keep = false,
        String id = 'c1'}) =>
    Customer(
      id: id,
      name: '架空 $id',
      nameKana: 'カクウ $id',
      school: school,
      grade: grade,
      gradeYear: year,
      noAutoAdvanceGrade: noAuto,
      keepSchoolOnAdvance: keep,
    );

void at(DateTime d) => SchoolYear.now = () => d;

void main() {
  tearDown(() => SchoolYear.now = DateTime.now);

  test('年度は 4 月 1 日に切り替わる。3 月 31 日から 4 月 1 日をまたぐと学年が上がる', () {
    expect(SchoolYear.of(DateTime(2027, 3, 31)), 2026);
    expect(SchoolYear.of(DateTime(2027, 4, 1)), 2027);
    at(DateTime(2027, 3, 31, 23, 59));
    final c = _kid('小3', year: 2026);
    expect(c.grade, '小3');
    at(DateTime(2027, 4, 1));
    expect(c.grade, '小4');
    at(DateTime(2029, 4, 1));
    expect(c.grade, '小6');
  });

  test('年度の無い今のデータは 2026 年度の学年として読む（読むだけで書き換えない）', () {
    at(DateTime(2026, 12, 5));
    final old = Customer.fromFirestore('x', const {'name': '架空', 'nameKana': 'カクウ', 'grade': '小学3年', 'school': '架空第一小学校'});
    expect(old.gradeYear, 2026);
    expect(old.grade, '小3');
    // 保存の形は同じ（差分が出ない = 読んだだけで書かない）
    final again = Customer.fromFirestore('x', old.toFirestoreData());
    expect(again.toFirestoreData(), old.toFirestoreData());
    at(DateTime(2027, 4, 1));
    final later = Customer.fromFirestore('x', const {'name': '架空', 'nameKana': 'カクウ', 'grade': '小3'});
    expect(later.grade, '小4');
    // 学校・学年の無いデータは今までどおり
    final none = Customer.fromFirestore('y', const {'name': '架空', 'nameKana': 'カクウ'});
    expect([none.school, none.grade, none.needsSchoolCheck, none.isGraduated], [null, null, false, false]);
    expect(none.toFirestoreData()['gradeYear'], isNull);
  });

  test('小6 の次は中1、中3 の次は高1。そのとき学校は未設定として扱い、学校の確認が必要になる', () {
    at(DateTime(2027, 4, 1));
    final p6 = _kid('小6', year: 2026);
    expect(p6.grade, '中1');
    expect(p6.school, isNull);
    expect(p6.needsSchoolCheck, isTrue);
    expect(p6.previousSchool, '架空第一小学校');
    expect(p6.storedSchool, '架空第一小学校', reason: '保存の値は消さない');
    final j3 = _kid('中3', year: 2026, school: '架空中学校');
    expect(j3.grade, '高1');
    expect(j3.needsSchoolCheck, isTrue);
    // 同じ段の中は学校のまま
    final p5 = _kid('小5', year: 2026);
    expect([p5.grade, p5.school, p5.needsSchoolCheck], ['小6', '架空第一小学校', false]);
    // 進学しても学校は変わらない児童
    final keep = _kid('小6', year: 2026, school: '架空義務教育学校', keep: true);
    expect([keep.grade, keep.school, keep.needsSchoolCheck], ['中1', '架空義務教育学校', false]);
  });

  test('高3 の次は「卒業」。その他と「自動で上げない」は動かさない', () {
    at(DateTime(2027, 4, 1));
    final h3 = _kid('高3', year: 2026, school: '架空高校');
    expect(h3.isGraduated, isTrue);
    expect(h3.grade, isNull);
    expect(h3.gradeLabel, '卒業');
    expect(h3.needsSchoolCheck, isFalse);
    final other = _kid('その他', year: 2026);
    expect([other.grade, other.school, other.isGraduated], ['その他', '架空第一小学校', false]);
    final fixed = _kid('小6', year: 2026, noAuto: true);
    expect([fixed.grade, fixed.school, fixed.needsSchoolCheck], ['小6', '架空第一小学校', false]);
  });

  test('学校か学年を直すと今の年度の値として保存し直し、学校の確認の印が消える。直さなければ保存の値のまま',
      () {
    at(DateTime(2027, 4, 1));
    final p6 = _kid('小6', year: 2026);
    final untouched = p6.copyWith(name: '架空 改名');
    expect(untouched.storedGrade, '小6');
    expect(untouched.gradeYear, 2026);
    expect(untouched.needsSchoolCheck, isTrue);
    final fixed = p6.copyWith(school: '架空中学校');
    expect([fixed.storedGrade, fixed.gradeYear, fixed.school, fixed.grade], ['中1', 2027, '架空中学校', '中1']);
    expect(fixed.needsSchoolCheck, isFalse);
  });

  test('新しく入れた学年（取り込み・顧客の登録）は、今の年度の学年として持つ', () {
    at(DateTime(2027, 6, 1));
    final c = Customer(name: '架空', nameKana: 'カクウ', grade: '小3', school: '架空第一小学校');
    expect(c.gradeYear, 2027);
    expect(c.grade, '小3');
    expect(c.toFirestoreData()['gradeYear'], 2027);
  });

  group('一覧・書き出し', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await FakeBackend.attachWithStaff();
    });
    tearDown(FakeBackend.detach);

    test('学校の確認が必要な児童・卒業の学年の児童の一覧（在籍中だけ）。書き出しは今の年度の学年', () async {
      at(DateTime(2026, 12, 5));
      final svc = CustomerService.instance;
      await svc.addCustomer(_kid('小6', year: 2026, id: 'p6'));
      await svc.addCustomer(_kid('高3', year: 2026, id: 'h3', school: '架空高校'));
      await svc.addCustomer(_kid('小2', year: 2026, id: 'p2'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(GradeCheckScreen.schoolCheck(), isEmpty);
      expect(GradeCheckScreen.graduates(), isEmpty);
      at(DateTime(2027, 4, 1));
      expect([for (final c in GradeCheckScreen.schoolCheck()) c.id], ['p6']);
      expect([for (final c in GradeCheckScreen.graduates()) c.id], ['h3']);
      final row = CustomerExportService.customerToRow(svc.getCustomerById('p2')!);
      expect(row.last, '小3');
      expect(row[row.length - 2], '架空第一小学校');
      final p6row = CustomerExportService.customerToRow(svc.getCustomerById('p6')!);
      expect(p6row.last, '中1');
      expect(p6row[p6row.length - 2], isNull, reason: '学校は未設定として書き出す');
    });
  });
}
