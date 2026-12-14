// 検証用の事業所の設定（架空）。facilities/{facilityId}/settings/app に置く。
//
// 以前 lib/verify/verify_seed.dart が Hive に入れていたものと同じ値（設定は段階7で
// Firestore へ移した）。Maps の API キーは設定に置かない（端末の SharedPreferences）。
// 値の形は lib/models/app_settings.dart の toFirestoreData と同じ。
import { DEMO_SHIFT_KINDS } from './dummy_shift.mjs';

export function buildDemoSettings() {
  return {
    facilityName: '検証用デイサービス（ダミー）',
    facilityAddress: '北海道帯広市（検証用ダミー住所）',
    facilityLat: 42.9236,
    facilityLng: 143.1946,
    vehicleCount: 3,
    vehicleNames: ['車両A', '車両B', '車両C'],
    // 2026-12-02: 8・8・6（22 席）。火・土は 1 便で足り、水は 2 便が要る日になる
    vehicleCapacities: [8, 8, 6],
    maxStudentsPerDay: 20,
    defaultPickupStart: '08:30',
    defaultDropoffEnd: '16:30',
    vacancyReplyDeadline: '13:00',
    vacancyMessageTemplate:
      '【{facility}】\n' +
      '本日（{date}）、急なキャンセルにより空き枠が出ました。\n' +
      'ご利用を希望される場合は {deadline} までにお電話でご連絡ください。\n' +
      '※先着順となりますのでご了承ください。',
    slotTtlHours: 6,
    adminLineUserId: null,
    staffPinEnabled: false,
    // 帰りのお送りも行う（2026-12-01）。既定どおり「行わない」。お送りのルートは
    // dummy_transport.mjs が作るが、画面には出ない（設定で「行う」にすると出る）
    dropoffEnabled: false,
    // お迎えの便（2026-12-02）。最初の値のまま
    tripWindowMinutes: 20,
    maxWaitMinutes: 15,
    vehicleTurnaroundMinutes: 40,
    maxTripsPerVehicle: 2,
    // 運転日誌（2026-12-13）。検証では「使う」（ホームと送迎計画のルートに入口が出る）
    drivingLogEnabled: true,
    odometerJumpKm: 100,
    // 出勤簿（2026-12-14）。検証では「使う」（ホームに入口・個人のスマホのボタンが出る）
    timeClockEnabled: true,
    defaultBreakMinutes: 60,
    breakInputMode: 'minutes',
    clockSkewMinutes: 10,
    noOutHours: 16,
    holidaysAdded: [],
    holidaysRemoved: [],
    // シフトと事業所の暦（2026-12-14）。検証では「使う」（ホームに「シフト」が出る）
    shiftEnabled: true,
    openWeekdays: [1, 2, 3, 4, 5, 6],
    holidayClosed: false,
    shiftKinds: DEMO_SHIFT_KINDS,
    shiftStaffOrder: [],
  };
}
