// 検証用の運転日誌（架空。2026-12-13 段1）。facilities/{facilityId}/drivingLogs/{ID}・vehicleOdometers/{車}。
//
// 今日: お迎え 2 台（車両A は帰社済み・乗った児童が計画と 1 人違う、車両B は運行中）と、
// 手で始めた送り（車両A・運行中）。車両C のお迎えは出発前のまま（メーターの記録が無いので、
// 帰社のときに「最初の 1 回」の入れ方が出る）。
// 今月の前の日（日曜を除く最大 6 日）: お迎え 2 台と送り 1 本（帰社済み）。1 行は直しの記録つき、
// 1 行は取り消しの印つき。メーターは車ごとに続いた数字。
// 値の形は lib/models/driving_log.dart の toFirestoreData と同じ。名前は架空の検証データのもの。
import { buildCustomer } from './dummy_customers.mjs';
import { buildDemoTransport } from './dummy_transport.mjs';
import { ymd } from './dummy_schedule.mjs';

const NAMES = ['車両A', '車両B', '車両C'];
const DRIVERS = [
  { staffId: 'dummy-s001', name: '職員 春子' },
  { staffId: 'dummy-s002', name: '職員 夏男' },
  { staffId: 'dummy-s003', name: '職員 秋子' },
];

const at = (d, h, m) => new Date(d.getFullYear(), d.getMonth(), d.getDate(), h, m);

function base(date, kind, v, extra) {
  return {
    date: ymd(date),
    kind,
    vehicleIndex: v,
    vehicleName: NAMES[v],
    trip: 1,
    source: 'plan',
    routeId: `dummy-route-${kind}-${v}`,
    driverStaffId: DRIVERS[v].staffId,
    driverName: DRIVERS[v].name,
    departedAt: null,
    returnedAt: null,
    odometer: null,
    prevOdometer: null,
    riders: [],
    planned: [],
    note: '',
    voided: false,
    editCount: 0,
    lastEditId: null,
    ...extra,
  };
}

const rider = (n, today) => {
  const c = buildCustomer(n, today);
  return { customerId: c.id, name: c.data.name };
};

/** → { logs: [{ id, data }], edits: [{ path, data }], odometers: [{ id, data }] } */
export function buildDemoDrivingLogs(today) {
  const logs = [];
  const edits = [];
  const odo = [12000, 34500, null];
  const lastLog = [null, null, null];
  // 今月の前の日（日曜を除く。古い順）
  const days = [];
  for (let i = 1; days.length < 6 && i <= 31; i++) {
    const d = new Date(today.getFullYear(), today.getMonth(), today.getDate() - i);
    if (d.getMonth() !== today.getMonth()) break;
    if (d.getDay() !== 0) days.unshift(d);
  }
  days.forEach((d, k) => {
    for (const v of [0, 1]) {
      const km = 9 + ((k + v) % 4) * 3;
      const riders = [1, 2, 3].map((j) => rider(((k * 3 + j + v * 5) % 20) + 1, today));
      const id = `${ymd(d)}_pickup_${v}`;
      logs.push({
        id,
        data: base(d, 'pickup', v, {
          departedAt: at(d, 14, 40 + v * 10),
          returnedAt: at(d, 15, 30 + v * 10),
          prevOdometer: odo[v],
          odometer: odo[v] + km,
          riders,
          planned: riders,
        }),
      });
      odo[v] += km;
      lastLog[v] = id;
    }
    // 送り（手で始めた運行。車両A）
    const dropRiders = [4, 5].map((j) => rider(((k * 2 + j) % 20) + 1, today));
    const did = `${ymd(d)}_manual_dummydrop${String(k).padStart(4, '0')}`;
    const voided = k === 1;
    logs.push({
      id: did,
      data: base(d, 'dropoff', 0, {
        source: 'manual',
        routeId: null,
        departedAt: at(d, 17, 30),
        returnedAt: at(d, 18, 5),
        prevOdometer: odo[0],
        odometer: odo[0] + 7,
        riders: dropRiders,
        planned: dropRiders,
        voided,
        editCount: voided ? 1 : 0,
        lastEditId: voided ? 'dummy-edit-void' : null,
      }),
    });
    if (voided) {
      edits.push({
        path: `${did}/edits/dummy-edit-void`,
        data: { logId: did, reason: '検証用：間違えて作った行',
          changes: [{ field: 'voided', before: '取り消しなし', after: '取り消し' }] },
      });
    } else {
      odo[0] += 7;
      lastLog[0] = did;
    }
  });
  // 1 行を直した（メーターの読み間違い）
  if (days.length > 0) {
    const first = logs.find((l) => l.id === `${ymd(days[0])}_pickup_1`);
    first.data.editCount = 1;
    first.data.lastEditId = 'dummy-edit-odo';
    edits.push({
      path: `${first.id}/edits/dummy-edit-odo`,
      data: { logId: first.id, reason: '検証用：メーターの読み間違い',
        changes: [{ field: 'odometer', before: String(first.data.odometer - 1), after: String(first.data.odometer) }] },
    });
  }

  // 今日: 送迎計画のルートの児童
  const routes = buildDemoTransport(today);
  const planned = (v) => {
    const r = routes.find((x) => x.id === `${ymd(today)}_pickup_${v}`);
    return r ? r.data.stops.map((s) => ({ customerId: s.customerId, name: s.customerName })) : [];
  };
  const p0 = planned(0);
  const a = `${ymd(today)}_pickup_0`;
  logs.push({
    id: a,
    data: base(today, 'pickup', 0, {
      departedAt: at(today, 14, 50),
      returnedAt: at(today, 15, 40),
      prevOdometer: odo[0],
      odometer: odo[0] + 11,
      // 1 人乗らなかった（計画と違う）
      riders: p0.slice(0, Math.max(0, p0.length - 1)),
      planned: p0,
    }),
  });
  odo[0] += 11;
  lastLog[0] = a;
  logs.push({
    id: `${ymd(today)}_pickup_1`,
    data: base(today, 'pickup', 1, { departedAt: at(today, 15, 0), planned: planned(1) }),
  });
  const drop = [6, 9].map((n) => rider(n, today));
  logs.push({
    id: `${ymd(today)}_manual_dummydroptoday`,
    data: base(today, 'dropoff', 0, {
      source: 'manual',
      routeId: null,
      departedAt: at(today, 17, 30),
      planned: drop,
    }),
  });

  const odometers = [0, 1].map((v) => ({
    id: String(v),
    data: { vehicleIndex: v, vehicleName: NAMES[v], odometer: odo[v], at: at(today, 15, 40), logId: lastLog[v] },
  }));
  return { logs, edits, odometers };
}
