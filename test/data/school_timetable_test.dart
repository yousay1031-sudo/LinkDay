import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/customer.dart';
import 'package:linkday_app/models/school_timetable.dart';
import 'package:linkday_app/services/customer_service.dart';
import 'package:linkday_app/services/school_service.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 学校ごとの下校時刻の表（段2 の 1。2026-12-05）
Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  test('最初の型は 4・5・6 時間。まとまりは「全学年」1 つ。時刻が空の型は時刻なし', () {
    final s = SchoolTimetable.create('x', '  架空第一小学校 ');
    expect(s.name, '架空第一小学校');
    expect([for (final t in s.types) t.name], ['4時間', '5時間', '6時間']);
    expect(s.bands.length, 1);
    expect(s.dismissalOf('小3', 't5'), isNull);
    expect(s.pickupTimeOf('小3', 't5', 10), isNull);
  });

  test('お迎えの時刻 = 下校時刻 + 迎えに行くまで（全体 10 分。学校ごとに変えられる）', () {
    var s = SchoolTimetable.create('x', '架空第一小学校');
    s = s.copyWith(bands: [s.bands.first.withTime('t5', '14:25')]);
    expect(s.pickupTimeOf('小3', 't5', 10), '14:35');
    expect(s.copyWith(offsetMinutes: 20).pickupTimeOf('小3', 't5', 10), '14:45');
    expect(s.copyWith(offsetMinutes: 20).copyWith(clearOffset: true).pickupTimeOf('小3', 't5', 10),
        '14:35');
  });

  test('学年のまとまり: 2 つ目からは対象の学年。どれにも入らない学年は 1 つ目', () {
    var s = SchoolTimetable.create('x', '架空第一小学校');
    s = s.copyWith(bands: [
      s.bands.first.copyWith(name: '高学年').withTime('t5', '14:50'),
      const GradeBand(id: 'b2', name: '低学年', grades: ['小1', '小2'], times: {'t5': '14:00'}),
    ]);
    expect(s.dismissalOf('小1', 't5'), '14:00');
    expect(s.dismissalOf('小2', 't5'), '14:00');
    expect(s.dismissalOf('小5', 't5'), '14:50');
    expect(s.dismissalOf(null, 't5'), '14:50');
  });

  test('型を足す・名前を変える。保存の形で往復する。読めない値は捨てる', () {
    var s = SchoolTimetable.create('x', '架空第一小学校');
    final id = s.newTypeId();
    s = s.copyWith(types: [
      for (final t in s.types) t.id == 't4' ? t.rename('短縮') : t,
      DismissalType(id: id, name: '午前授業'),
    ]);
    s = s.copyWith(bands: [s.bands.first.withTime(id, '11:50').withTime('t6', '9:05')]);
    final back = SchoolTimetable.fromFirestore('x', s.toFirestoreData());
    expect([for (final t in back.types) t.name], ['短縮', '5時間', '6時間', '午前授業']);
    expect(back.dismissalOf('小1', id), '11:50');
    expect(back.dismissalOf('小1', 't6'), '09:05');
    final odd = SchoolTimetable.fromFirestore('y', {
      'name': '架空',
      'bands': [
        {'id': 'all', 'name': '全学年', 'grades': [], 'times': {'t5': '25:99', 't4': 3}},
      ],
    });
    expect(odd.types.length, 3);
    expect(odd.bands.first.times, isEmpty);
  });

  group('保存先', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await FakeBackend.attachWithStaff();
    });
    tearDown(FakeBackend.detach);

    test('児童に入っている学校名は、登録していなくても一覧に出る。登録すると schools に 1 校 1 文書', () async {
      await CustomerService.instance.addCustomer(
          Customer(id: 'c1', name: '架空 一', nameKana: 'カクウ イチ', school: '架空第一小学校 ', grade: '小1'));
      await CustomerService.instance.addCustomer(
          Customer(id: 'c2', name: '架空 二', nameKana: 'カクウ ニ', school: '架空中学校', grade: '中1'));
      await _settle();
      final svc = SchoolService.instance;
      expect(svc.allSchoolNames(), ['架空中学校', '架空第一小学校']);
      expect(svc.schools, isEmpty);
      final s = await svc.ensure('架空第一小学校');
      expect(identical(await svc.ensure(' 架空第一小学校'), s), isTrue);
      await svc.save(s.copyWith(bands: [s.bands.first.withTime('t5', '14:25')]));
      await _settle();
      final docs = await FacilityContext.instance.col(FsPaths.schools).get();
      expect(docs.docs.length, 1);
      final d = docs.docs.single.data();
      expect(d['name'], '架空第一小学校');
      expect(d['updatedByStaffName'], FakeBackend.staffA.name);
      expect(((d['bands'] as List).first as Map)['times'], {'t5': '14:25'});
      expect(svc.byName('架空第一小学校')!.dismissalOf('小1', 't5'), '14:25');
    });

    test('全体の「迎えに行くまで」: 最初は 10 分。保存できて、項目の無い古い設定は 10 分', () async {
      expect(SettingsService.instance.getSettings().pickupAfterDismissalMinutes, 10);
      expect(AppSettings.fromFirestore(const {}).pickupAfterDismissalMinutes, 10);
      await SettingsService.instance.updatePickupAfterDismissal(15);
      await _settle();
      expect(SchoolService.instance.globalOffset, 15);
      final d = (await FacilityContext.instance
              .col(FsPaths.settings)
              .doc(FsPaths.settingsDocId)
              .get())
          .data()!;
      expect(d['pickupAfterDismissalMinutes'], 15);
    });
  });
}
