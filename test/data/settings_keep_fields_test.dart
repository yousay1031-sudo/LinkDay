import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkday_app/data/facility_context.dart';
import 'package:linkday_app/models/app_settings.dart';
import 'package:linkday_app/models/shift.dart';
import 'package:linkday_app/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';

/// 回帰: 設定のどの項目を保存しても、ほかの項目が既定値に戻らない。
///
/// 以前は、事業所情報・車両・時間・受付時間・管理者の LINE・空き枠通知の保存が、
/// 予約の項目 `staffPinEnabled` を引き継がずに既定値（false）へ戻していた
/// （保存は「変わった項目だけを書く」ので、戻った値が「変わった項目」として書かれる）。
DocumentReference<Map<String, dynamic>> _doc() =>
    FacilityContext.instance.col(FsPaths.settings).doc(FsPaths.settingsDocId);
Future<Map<String, dynamic>> _stored() async => (await _doc().get()).data()!;
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

/// すべての項目を既定値と違う値にした設定
final Map<String, dynamic> _nonDefault = {
  'facilityName': '架空の事業所',
  'facilityAddress': '架空の住所',
  'facilityLat': 42.5,
  'facilityLng': 143.5,
  'vehicleCount': 3,
  'vehicleNames': ['車1', '車2', '車3'],
  'vehicleCapacities': [4, 5, 6],
  'maxStudentsPerDay': 17,
  'defaultPickupStart': '09:15',
  'defaultDropoffEnd': '17:45',
  'vacancyReplyDeadline': '11:30',
  'vacancyMessageTemplate': '架空の文面',
  'slotTtlHours': 9,
  'adminLineUserId': 'U${'a' * 32}',
  'staffPinEnabled': true,
  'journalActivityOptions': ['架空の内容'],
  // 2026-12-01: 帰りのお送りも行う（既定は false）
  'dropoffEnabled': true,
  // 2026-12-02: お迎えの便（既定は 20・15・40・2）
  'tripWindowMinutes': 30,
  'maxWaitMinutes': 10,
  'vehicleTurnaroundMinutes': 60,
  'maxTripsPerVehicle': 3,
  // 2026-12-04: 待ち時間が長すぎる児童は乗せない（既定は false）
  'dropLongWaitTrips': true,
  // 2026-12-05: 下校から迎えに行くまで（既定は 10 分）
  'pickupAfterDismissalMinutes': 25,
  // 2026-12-13: 運転日誌（既定は使わない・100km）
  'drivingLogEnabled': true,
  'odometerJumpKm': 250,
  // 2026-12-14: 出勤簿（既定は使わない・60 分・分で入れる・10 分・16 時間・足し外しなし）
  'timeClockEnabled': true,
  'defaultBreakMinutes': 45,
  'breakInputMode': 'press',
  'clockSkewMinutes': 5,
  'noOutHours': 12,
  'holidaysAdded': [
    {'date': '2026-12-28', 'name': '架空の休み'}
  ],
  'holidaysRemoved': ['2026-11-23'],
  'shiftEnabled': true,
  'openWeekdays': [1, 3, 5],
  'holidayClosed': true,
  'shiftKinds': [
    {'code': 'c1', 'label': '研修', 'key': 'T', 'counts': true}
  ],
  'shiftStaffOrder': ['s-b', 's-a'],
};

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await FakeBackend.attachWithStaff();
    await _doc().set({..._nonDefault, 'updatedByStaffName': '検証データ'});
    await _settle();
  });
  tearDown(FakeBackend.detach);

  final svc = SettingsService.instance;

  // 保存の処理ごとに、変える項目と、その保存
  final cases = <String, (Set<String>, Future<void> Function())>{
    '事業所情報（住所は同じ）': (
      {'facilityName'},
      () => svc.updateFacility('別の架空の事業所', '架空の住所'),
    ),
    '車両': (
      {'vehicleCount', 'vehicleNames', 'vehicleCapacities'},
      () => svc.updateVehicles(2, ['車A', '車B'], [3, 3]),
    ),
    '送迎の時間・定員': (
      {'defaultPickupStart', 'defaultDropoffEnd', 'maxStudentsPerDay'},
      () => svc.updateOperatingHours('08:00', '16:00', 12),
    ),
    '事業所の位置': (
      {'facilityLat', 'facilityLng'},
      () => svc.saveFacilityGeocode(42.9, 143.2),
    ),
    'LINE 応募の受付時間': ({'slotTtlHours'}, () => svc.updateSlotTtlHours(4)),
    '管理者の LINE': (
      {'adminLineUserId'},
      () => svc.updateAdminLineUserId('U${'b' * 32}').then((_) {}),
    ),
    '空き枠通知': (
      {'vacancyReplyDeadline', 'vacancyMessageTemplate'},
      () => svc.updateVacancyNotice(deadline: '12:00', template: '別の文面'),
    ),
    'お迎えの便': (
      {'tripWindowMinutes', 'maxWaitMinutes', 'vehicleTurnaroundMinutes', 'maxTripsPerVehicle',
        'dropLongWaitTrips'},
      () => svc.updatePickupTrips(
          tripWindowMinutes: 25,
          maxWaitMinutes: 20,
          vehicleTurnaroundMinutes: 45,
          maxTripsPerVehicle: 2,
          dropLongWaitTrips: false),
    ),
    '下校から迎えに行くまで': (
      {'pickupAfterDismissalMinutes'},
      () => svc.updatePickupAfterDismissal(15),
    ),
    '帰りのお送り': ({'dropoffEnabled'}, () => svc.updateDropoffEnabled(false)),
    '運転日誌': (
      {'drivingLogEnabled', 'odometerJumpKm'},
      () => svc.updateDrivingLog(enabled: false, odometerJumpKm: 120),
    ),
    '出勤簿': (
      {'timeClockEnabled', 'defaultBreakMinutes', 'breakInputMode', 'clockSkewMinutes',
        'noOutHours'},
      () => svc.updateTimeClock(
          enabled: false,
          defaultBreakMinutes: 30,
          breakInputMode: 'minutes',
          clockSkewMinutes: 15,
          noOutHours: 20),
    ),
    'シフト': (
      {'shiftEnabled', 'openWeekdays', 'holidayClosed', 'shiftKinds'},
      () => svc.updateShift(
          enabled: false,
          openWeekdays: [1, 2],
          holidayClosed: false,
          kinds: const [ShiftKind(code: 'c2', label: '外勤', key: 'G', countsAsWork: true)]),
    ),
    'シフトの職員の並び': (
      {'shiftStaffOrder'},
      () => svc.updateShift(staffOrder: ['s-a']),
    ),
    '祝日': (
      {'holidaysRemoved'},
      () => svc.setHoliday('2027-01-11', null),
    ),
    '業務日誌の選択肢': (
      {'journalActivityOptions'},
      () => svc.updateJournalActivityOptions(['別の内容']),
    ),
  };

  test('見本の設定は、保存する全部の項目を既定値と違う値で持っている（項目を足したらここにも足す）', () {
    final defaults = AppSettings().toFirestoreData();
    expect(_nonDefault.keys.toSet(), defaults.keys.toSet());
    for (final k in defaults.keys) {
      expect(_nonDefault[k], isNot(defaults[k]), reason: k);
    }
  });

  test('一部の項目だけを変えた写し（copyWithData）は、ほかの全部の項目を保つ', () {
    final base = AppSettings.fromFirestore(_nonDefault);
    final copy = base.copyWithData({'maxStudentsPerDay': 3}).toFirestoreData();
    for (final k in _nonDefault.keys) {
      expect(copy[k], k == 'maxStudentsPerDay' ? 3 : _nonDefault[k], reason: k);
    }
  });

  for (final MapEntry(key: name, value: (changed, save)) in cases.entries) {
    test('$name を保存しても、ほかの項目（staffPinEnabled を含む）は変わらない', () async {
      expect(svc.getSettings().staffPinEnabled, isTrue); // 前提: 読み込めている
      await save();
      await _settle();
      final d = await _stored();
      for (final k in _nonDefault.keys) {
        if (changed.contains(k)) {
          expect(d[k], isNot(_nonDefault[k]), reason: '$k は変わるはず');
        } else {
          expect(d[k], _nonDefault[k], reason: '$k が変わった');
        }
      }
      expect(svc.getSettings().staffPinEnabled, isTrue);
    });
  }
}
