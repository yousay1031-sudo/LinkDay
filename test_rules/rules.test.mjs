// firestore.rules のテスト（ローカルの Firestore エミュレータ専用）。
//
// 実行: tool/verify/test_rules.sh
//   - 起動中のエミュレータ（127.0.0.1:8080）に、検証データとは別のプロジェクトID
//     demo-linkday-rules で接続する。検証用データ（demo-linkday）は消さない。
//   - 本番プロジェクトには接続しない（demo- 以外・ループバック以外は中断）。
import { after, before, beforeEach, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} from '@firebase/rules-unit-testing';
import {
  deleteDoc,
  doc,
  getDoc,
  getDocs,
  collection,
  query,
  where,
  serverTimestamp,
  setDoc,
  updateDoc,
  writeBatch,
  Timestamp,
} from 'firebase/firestore';

const PROJECT = 'demo-linkday-rules';
const HOST = process.env.LINKDAY_VERIFY_HOST || '127.0.0.1';
const PORT = Number(process.env.LINKDAY_VERIFY_FIRESTORE_PORT || 8080);
if (!PROJECT.startsWith('demo-')) throw new Error('demo- プロジェクト以外では実行しません');
if (!['127.0.0.1', 'localhost', '::1'].includes(HOST)) {
  throw new Error(`ループバック以外のホストでは実行しません: ${HOST}`);
}

const here = path.dirname(fileURLToPath(import.meta.url));
const rules = fs.readFileSync(path.join(here, '..', 'firestore.rules'), 'utf8');

const FAC = 'fac-a';
const OTHER = 'fac-b';
const BUSINESS = [
  'customers',
  'scheduleEntries',
  'scheduleWeeks',
  'attendance',
  'transportRoutes',
  'settings',
  'staff',
];

let env;

// ステップ2: 個人アカウントにひも付く職員（在籍・ログインの許可の組み合わせ）
const PERSONAL_STAFF = {
  haru: { name: '職員 春子', isActive: true, loginEnabled: true, isAdmin: false },
  natsu: { name: '職員 夏男', isActive: true, loginEnabled: false, isAdmin: false },
  aki: { name: '職員 秋子', isActive: false, loginEnabled: true, isAdmin: false },
  boss: { name: '管理 一郎', isActive: true, loginEnabled: true, isAdmin: true },
};

/** 個人アカウント id 本人の担当者の記録付きの書き込みデータ */
const by = (id, extra = {}) => ({
  ...extra,
  updatedAt: serverTimestamp(),
  updatedByStaffId: id,
  updatedByStaffName: id,
});

// クライアントが触れうる最上位のコレクション（firestore.rules に書いたものすべて）
const TOP_LEVEL = [
  'line_linkage',
  'linking_codes',
  'notification_logs',
  'slots',
  'webhook_processed',
  'slot_audit',
  'slot_admin_targets',
];

/** Google でログインしたアカウントの認証トークン */
const googleToken = (email) => ({
  email,
  email_verified: true,
  firebase: { sign_in_provider: 'google.com' },
});

/** 担当者の記録付きの書き込みデータ */
const audited = (extra = {}) => ({
  ...extra,
  updatedAt: serverTimestamp(),
  updatedByStaffId: 's-1',
  updatedByStaffName: '職員 冬子',
});

// ── ステップ3: 業務日誌 ──────────────────────────────────
/** 日本時間で今日から [days] 日後の "YYYY-MM-DD" */
const jstDay = (days = 0) => {
  const d = new Date(Date.now() + 9 * 3600 * 1000 + days * 86400 * 1000);
  return d.toISOString().slice(0, 10);
};
const JOURNAL_PAST = '2026-11-20';
/** 日誌の業務データ（記録欄なし） */
const journalDoc = (date, extra = {}) => ({
  date,
  staff: [{ staffId: 's-1', name: '職員 冬子' }],
  activities: ['外遊び'],
  note: '',
  ...extra,
});

// ── ステップ3: 個別支援計画 ─────────────────────────────
/** 計画の業務データ（記録欄なし。架空の内容） */
const planDoc = (extra = {}) => ({
  customerId: 'c1',
  customerName: '架空 一郎',
  birthday: '2018-04-01',
  createdOn: '2026-05-01',
  managerStaffId: 's-1',
  managerName: '職員 冬子',
  texts: { intention: '架空の意向' },
  rows: [{ categories: ['self'], texts: { goal: '架空の目標' }, domains: ['health'], staff: [], priority: 1 }],
  explainedOn: null,
  agreedOn: null,
  status: 'draft',
  assessmentDoneOn: null,
  copiedFromPlanId: null,
  ...extra,
});

before(async () => {
  env = await initializeTestEnvironment({
    projectId: PROJECT,
    firestore: { rules, host: HOST, port: PORT },
  });
});

after(async () => {
  await env?.cleanup();
});

beforeEach(async () => {
  await env.clearFirestore();
  // 管理者権限（ルール無視）で前提データを置く
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'memberships/member-a'), { facilityId: FAC });
    await setDoc(doc(db, 'memberships/member-b'), { facilityId: OTHER });
    await setDoc(doc(db, `facilities/${FAC}`), { name: '事業所A' });
    await setDoc(doc(db, `facilities/${OTHER}`), { name: '事業所B' });
    for (const c of BUSINESS) {
      await setDoc(doc(db, `facilities/${FAC}/${c}/d1`), { v: 1 });
    }
    await setDoc(doc(db, 'notification_logs/2026-11-19_c1'), { status: 'sent' });
    await setDoc(doc(db, 'slots/2026-11-19_c1'), { status: 'open' });
    // ステップ2: 個人アカウント（Google）。職員の状態で所属の有効・無効が決まる
    for (const [id, s] of Object.entries(PERSONAL_STAFF)) {
      await setDoc(doc(db, `facilities/${FAC}/staff/${id}`), s);
      await setDoc(doc(db, `memberships/p-${id}`), {
        facilityId: FAC,
        kind: 'personal',
        staffId: id,
      });
    }
    for (const c of TOP_LEVEL) {
      await setDoc(doc(db, `${c}/x1`), { customerId: 'x1', v: 1 });
    }
    await setDoc(doc(db, `facilities/${FAC}/staffAccounts/haru`), {
      googleEmail: 'haruko@example.invalid',
      googleEmailLower: 'haruko@example.invalid',
    });
    await setDoc(doc(db, `facilities/${FAC}/loginHistory/h1`), { uid: 'member-a' });
    // ステップ3: 業務日誌（過去の日の 1 件）
    await setDoc(doc(db, `facilities/${FAC}/dailyJournals/${JOURNAL_PAST}`), journalDoc(JOURNAL_PAST));
    // ステップ3: 個別支援計画（作成中 1 件・同意済み 1 件）
    await setDoc(doc(db, `facilities/${FAC}/supportPlans/draft1`), planDoc());
    await setDoc(doc(db, `facilities/${FAC}/supportPlans/agreed1`), planDoc({
      status: 'agreed', explainedOn: '2026-05-10', agreedOn: '2026-05-12',
    }));
  });
});

const unauth = () => env.unauthenticatedContext().firestore();
const memberA = () => env.authenticatedContext('member-a').firestore();
const memberB = () => env.authenticatedContext('member-b').firestore();
const noMembership = () => env.authenticatedContext('stranger').firestore();
const personal = (id) =>
  env.authenticatedContext(`p-${id}`, googleToken(`${id}@example.invalid`)).firestore();
// 未登録の Google アカウント（登録済みの職員と同じアドレスでも、所属が無ければ同じ）
const unregisteredGoogle = () =>
  env.authenticatedContext('g-stranger', googleToken('haruko@example.invalid')).firestore();
// 自分で作ったメールアドレスとパスワードのアカウント
const selfMadePassword = () =>
  env
    .authenticatedContext('pw-stranger', {
      email: 'someone@example.invalid',
      email_verified: false,
      firebase: { sign_in_provider: 'password' },
    })
    .firestore();

describe('未認証は拒否', () => {
  for (const c of BUSINESS) {
    test(`${c}: 読み取り・書き込みとも拒否`, async () => {
      const db = unauth();
      await assertFails(getDoc(doc(db, `facilities/${FAC}/${c}/d1`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/${c}`)));
      await assertFails(setDoc(doc(db, `facilities/${FAC}/${c}/new`), audited()));
    });
  }
  test('事業所ドキュメント・所属ドキュメントも拒否', async () => {
    const db = unauth();
    await assertFails(getDoc(doc(db, `facilities/${FAC}`)));
    await assertFails(getDoc(doc(db, 'memberships/member-a')));
  });
});

describe('他事業所のアカウントは拒否', () => {
  for (const c of BUSINESS) {
    test(`${c}: 事業所Bのアカウントは事業所Aを読めない・書けない`, async () => {
      const db = memberB();
      await assertFails(getDoc(doc(db, `facilities/${FAC}/${c}/d1`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/${c}`)));
      await assertFails(setDoc(doc(db, `facilities/${FAC}/${c}/new`), audited()));
      await assertFails(updateDoc(doc(db, `facilities/${FAC}/${c}/d1`), audited({ v: 2 })));
    });
  }
  test('ログイン済みでも所属がなければ拒否（「ログイン済みなら誰でも」にしない）', async () => {
    const db = noMembership();
    await assertFails(getDoc(doc(db, `facilities/${FAC}/customers/d1`)));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/customers/new`), audited()));
  });
});

describe('所属アカウントは許可', () => {
  for (const c of BUSINESS) {
    test(`${c}: 読み取り・作成・更新できる`, async () => {
      const db = memberA();
      await assertSucceeds(getDoc(doc(db, `facilities/${FAC}/${c}/d1`)));
      await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/${c}`)));
      // ステップ2（判断点7）: 職員の登録は管理者だけ。共用端末は職員を作れない
      if (c === 'staff') {
        await assertFails(setDoc(doc(db, `facilities/${FAC}/${c}/new`), audited({ v: 1 })));
      } else {
        await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/${c}/new`), audited({ v: 1 })));
      }
      await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/${c}/d1`), audited({ v: 2 })));
    });
  }
  test('自動処理（担当者ID なし・名前「自動」）の書き込みも許可', async () => {
    const db = memberA();
    await assertSucceeds(
      setDoc(doc(db, `facilities/${FAC}/attendance/auto`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: null,
        updatedByStaffName: '自動',
      }),
    );
  });
  test('自分の事業所ドキュメントと自分の所属は読める', async () => {
    const db = memberA();
    await assertSucceeds(getDoc(doc(db, `facilities/${FAC}`)));
    await assertSucceeds(getDoc(doc(db, 'memberships/member-a')));
  });
});

describe('書き込みの条件', () => {
  test('担当者の記録がない書き込みは拒否', async () => {
    const db = memberA();
    await assertFails(setDoc(doc(db, `facilities/${FAC}/customers/x`), { name: 'a' }));
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/customers/x`), {
        name: 'a',
        updatedAt: serverTimestamp(),
        updatedByStaffName: '',
      }),
    );
    // updatedAt をクライアント時刻で偽装できない
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/customers/x`), {
        name: 'a',
        updatedAt: new Date(2020, 0, 1),
        updatedByStaffName: '職員 冬子',
      }),
    );
  });
  test('顧客・職員は削除できない。週間計画・送迎・出席は削除できる', async () => {
    const db = memberA();
    await assertFails(deleteDoc(doc(db, `facilities/${FAC}/customers/d1`)));
    await assertFails(deleteDoc(doc(db, `facilities/${FAC}/staff/d1`)));
    await assertSucceeds(deleteDoc(doc(db, `facilities/${FAC}/scheduleEntries/d1`)));
    await assertSucceeds(deleteDoc(doc(db, `facilities/${FAC}/transportRoutes/d1`)));
    await assertSucceeds(deleteDoc(doc(db, `facilities/${FAC}/attendance/d1`)));
  });
  test('事業所ドキュメントはクライアントから作成・変更できない', async () => {
    const db = memberA();
    await assertFails(setDoc(doc(db, `facilities/${FAC}`), { name: 'x' }));
    await assertFails(setDoc(doc(db, 'facilities/fac-new'), { name: 'x' }));
  });
});

describe('所属をクライアントから書き換えられない', () => {
  test('自分の所属を他事業所に変えられない・新規作成もできない', async () => {
    await assertFails(setDoc(doc(memberA(), 'memberships/member-a'), { facilityId: OTHER }));
    await assertFails(setDoc(doc(noMembership(), 'memberships/stranger'), { facilityId: FAC }));
    await assertFails(deleteDoc(doc(memberA(), 'memberships/member-a')));
  });
  test('他人の所属は読めない', async () => {
    await assertFails(getDoc(doc(memberA(), 'memberships/member-b')));
  });
});

describe('既存ルールの回帰（変えていないこと）', () => {
  test('notification_logs: クライアントから作成・更新・削除できない（読みは可）', async () => {
    const db = memberA();
    await assertSucceeds(getDoc(doc(db, 'notification_logs/2026-11-19_c1')));
    await assertFails(setDoc(doc(db, 'notification_logs/2026-11-20_c1'), { status: 'sent' }));
    await assertFails(updateDoc(doc(db, 'notification_logs/2026-11-19_c1'), { status: 'x' }));
    await assertFails(deleteDoc(doc(db, 'notification_logs/2026-11-19_c1')));
  });
  test('slots: クライアントから書けない（読みは可）', async () => {
    const db = memberA();
    await assertSucceeds(getDoc(doc(db, 'slots/2026-11-19_c1')));
    await assertFails(updateDoc(doc(db, 'slots/2026-11-19_c1'), { status: 'filled' }));
  });
  test('上記以外の最上位コレクションは拒否', async () => {
    const db = memberA();
    await assertFails(getDoc(doc(db, 'customers/c1')));
    await assertFails(setDoc(doc(db, 'customers/c1'), { name: 'x' }));
  });
});

// ════════════════════════════════════════════════════════════════
// ステップ2: Google ログインと所属
// ════════════════════════════════════════════════════════════════

describe('条件A: 誰でもアカウントを作れても、有効な所属が無ければ何も読めず何も書けない', () => {
  const FACILITY_COLS = [...BUSINESS, 'staffAccounts', 'loginHistory', 'dailyJournals', 'supportPlans', 'dayConfirmations',
    'drivingLogs', 'vehicleOdometers', 'timePunches', 'timePunchEdits', 'staffPresence',
    'calendarMonths', 'shiftMonths'];
  const existingId = (c) =>
    c === 'staffAccounts' ? 'haru' : c === 'loginHistory' ? 'h1' : c === 'dailyJournals' ? JOURNAL_PAST
      : c === 'supportPlans' ? 'agreed1' : 'd1';
  for (const [label, who, myUid] of [
    ['未登録の Google アカウント', unregisteredGoogle, 'g-stranger'],
    ['自分で作ったメールアドレスのアカウント', selfMadePassword, 'pw-stranger'],
  ]) {
    test(`${label}: 事業所の下の全コレクションを読めない・書けない`, async () => {
      const db = who();
      await assertFails(getDoc(doc(db, `facilities/${FAC}`)));
      for (const c of FACILITY_COLS) {
        const id = existingId(c);
        await assertFails(getDoc(doc(db, `facilities/${FAC}/${c}/${id}`)));
        await assertFails(getDocs(collection(db, `facilities/${FAC}/${c}`)));
        await assertFails(setDoc(doc(db, `facilities/${FAC}/${c}/new`), audited()));
        await assertFails(updateDoc(doc(db, `facilities/${FAC}/${c}/${id}`), audited({ v: 9 })));
        await assertFails(deleteDoc(doc(db, `facilities/${FAC}/${c}/${id}`)));
      }
      await assertFails(setDoc(doc(db, `facilities/${FAC}/customers/d1/sub/x`), { v: 1 }));
    });

    test(`${label}: 最上位の全コレクション（LINE 連携を含む）を読めない・書けない`, async () => {
      const db = who();
      for (const c of TOP_LEVEL) {
        await assertFails(getDoc(doc(db, `${c}/x1`)));
        await assertFails(getDocs(collection(db, c)));
        await assertFails(setDoc(doc(db, `${c}/new`), { customerId: 'new', v: 1 }));
        await assertFails(deleteDoc(doc(db, `${c}/x1`)));
      }
      // 形式の正しい連携コードの発行・連携の作成も不可
      await assertFails(
        setDoc(doc(db, 'linking_codes/ABC123'), {
          code: 'ABC123',
          customerId: 'c1',
          expiresAt: new Date(2030, 0, 1),
        }),
      );
      await assertFails(
        setDoc(doc(db, 'line_linkage/c1'), { customerId: 'c1', lineUserId: 'U' + 'a'.repeat(32) }),
      );
    });

    test(`${label}: 所属を自分で作れない・他人の所属を読めない`, async () => {
      const db = who();
      await assertFails(setDoc(doc(db, `memberships/${myUid}`), { facilityId: FAC }));
      await assertFails(
        setDoc(doc(db, `memberships/${myUid}`), { facilityId: FAC, kind: 'personal', staffId: 'haru' }),
      );
      await assertFails(getDoc(doc(db, 'memberships/member-a')));
      await assertFails(getDocs(collection(db, 'memberships')));
      await assertFails(getDoc(doc(db, 'other_top/x')));
      // 自分の所属（無い）を読むことだけはできる（アプリが「登録されていません」を出すため）
      await assertSucceeds(getDoc(doc(db, `memberships/${myUid}`)));
    });
  }
});

describe('個人アカウントの所属', () => {
  test('在籍中・ログイン許可の職員の個人アカウントは読み書きできる', async () => {
    const db = personal('haru');
    await assertSucceeds(getDoc(doc(db, `facilities/${FAC}/customers/d1`)));
    await assertSucceeds(
      setDoc(doc(db, `facilities/${FAC}/customers/p1`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: 'haru',
        updatedByStaffName: '職員 春子',
      }),
    );
    await assertSucceeds(getDoc(doc(db, 'line_linkage/x1')));
  });

  for (const [id, why] of [
    ['natsu', 'ログインの許可が外れた'],
    ['aki', '在籍終了になった'],
  ]) {
    test(`${why}職員の個人アカウントは、所属の文書が残っていても読み書きできない`, async () => {
      const db = personal(id);
      await assertFails(getDoc(doc(db, `facilities/${FAC}/customers/d1`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/customers`)));
      await assertFails(
        setDoc(doc(db, `facilities/${FAC}/customers/p1`), {
          updatedAt: serverTimestamp(),
          updatedByStaffId: id,
          updatedByStaffName: 'x',
        }),
      );
      await assertFails(getDoc(doc(db, 'line_linkage/x1')));
    });
  }

  test('所属が消えたアカウントは読み書きできない', async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      await deleteDoc(doc(ctx.firestore(), 'memberships/p-haru'));
    });
    const db = personal('haru');
    await assertFails(getDoc(doc(db, `facilities/${FAC}/customers/d1`)));
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/customers/p1`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: 'haru',
        updatedByStaffName: '職員 春子',
      }),
    );
    await assertFails(getDoc(doc(db, 'line_linkage/x1')));
  });

  test('職員の文書が無い個人アカウントは読めない', async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), 'memberships/p-ghost'), {
        facilityId: FAC,
        kind: 'personal',
        staffId: 'ghost',
      });
    });
    await assertFails(getDoc(doc(personal('ghost'), `facilities/${FAC}/customers/d1`)));
  });

  test('個人アカウントは本人の職員 ID でしか記録できない（自動処理は可）', async () => {
    const db = personal('haru');
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/customers/p2`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: 'natsu',
        updatedByStaffName: '職員 夏男',
      }),
    );
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/customers/p2`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: null,
        updatedByStaffName: '職員 夏男',
      }),
    );
    await assertSucceeds(
      setDoc(doc(db, `facilities/${FAC}/attendance/auto2`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: null,
        updatedByStaffName: '自動',
      }),
    );
  });

  test('共用端末アカウントは従来どおり、選んだ担当者の名前で記録できる', async () => {
    await assertSucceeds(
      setDoc(doc(memberA(), `facilities/${FAC}/customers/s1`), {
        updatedAt: serverTimestamp(),
        updatedByStaffId: 'natsu',
        updatedByStaffName: '職員 夏男',
      }),
    );
  });

  test('所属の無いアカウントは LINE 連携のコレクションを読めない（締めた）', async () => {
    await assertFails(getDoc(doc(noMembership(), 'line_linkage/x1')));
    await assertFails(getDoc(doc(noMembership(), 'notification_logs/2026-11-19_c1')));
    await assertSucceeds(getDoc(doc(memberA(), 'line_linkage/x1')));
  });
});

describe('管理者の権限（アカウントに関わる項目）', () => {
  const PROTECTED = {
    isAdmin: true,
    loginEnabled: true, // 夏男はログイン停止なので、許可に変える
    isActive: false,
    hasGoogleEmail: true,
    deactivatedAt: new Date(2026, 0, 1),
    otherAdminId: 'boss',
    pinHash: 'x',
  };
  const email = (addr) => ({ googleEmail: addr, googleEmailLower: addr.toLowerCase() });

  for (const [label, who, stamp] of [
    // 共用端末で担当者に管理者（管理 一郎）を選んでいる状態
    ['共用端末アカウント（担当者に管理者を選んでいても）', memberA, (x) => by('boss', x)],
    ['管理者でない個人アカウント', () => personal('haru'), (x) => by('haru', x)],
  ]) {
    test(`${label}: アカウントに関わる項目を1つも変えられない`, async () => {
      const db = who();
      for (const [k, v] of Object.entries(PROTECTED)) {
        await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/natsu`), stamp({ [k]: v })));
      }
    });
    test(`${label}: 職員を登録できない・メールアドレスを読めない・書けない`, async () => {
      const db = who();
      await assertFails(setDoc(doc(db, `facilities/${FAC}/staff/new`), stamp({ name: '新人' })));
      await assertFails(getDoc(doc(db, `facilities/${FAC}/staffAccounts/haru`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/staffAccounts`)));
      await assertFails(
        setDoc(doc(db, `facilities/${FAC}/staffAccounts/natsu`), stamp(email('n@example.invalid'))),
      );
    });
    test(`${label}: 氏名・ふりがな・役割・資格・勤務日・送迎の可否は変えられる`, async () => {
      await assertSucceeds(
        updateDoc(
          doc(who(), `facilities/${FAC}/staff/natsu`),
          stamp({
            name: '職員 夏男2',
            kana: 'なつお',
            role: 'driver',
            qualifications: '中型',
            workDays: [1, 2],
            canDrive: true,
          }),
        ),
      );
    });
  }

  test('自分で自分を管理者にできない（管理者でない個人アカウント）', async () => {
    const db = personal('haru');
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/haru`), by('haru', { isAdmin: true })));
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/staff/haru`), by('haru', { ...PERSONAL_STAFF.haru, isAdmin: true })),
    );
  });

  test('管理者（個人アカウント）は、アカウントに関わる項目を変えられる', async () => {
    const db = personal('boss');
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/staff/haru`), by('boss', { isAdmin: true })));
    // 春子は直前に管理者になったので、ログインの停止は「管理者を減らす変更」。残る管理者を示す
    await assertSucceeds(
      updateDoc(doc(db, `facilities/${FAC}/staff/haru`), by('boss', { loginEnabled: false, otherAdminId: 'boss' })),
    );
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/staff/natsu`), by('boss', { hasGoogleEmail: true })));
    await assertSucceeds(
      updateDoc(doc(db, `facilities/${FAC}/staff/natsu`), by('boss', { isActive: false, deactivatedAt: serverTimestamp() })),
    );
    await assertSucceeds(
      setDoc(doc(db, `facilities/${FAC}/staff/new`), by('boss', { name: '新人', isActive: true, isAdmin: false })),
    );
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/staffAccounts`)));
    await assertSucceeds(
      setDoc(doc(db, `facilities/${FAC}/staffAccounts/natsu`), by('boss', email('Natsuo@Example.invalid'))),
    );
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/staffAccounts/natsu`), by('boss', email(''))));
  });

  test('管理者でも: 小文字の照合用が合わない・形の違うアドレスは拒否。削除は誰もできない', async () => {
    const db = personal('boss');
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/staffAccounts/natsu`), by('boss', {
        googleEmail: 'Natsuo@Example.invalid',
        googleEmailLower: 'other@example.invalid',
      })),
    );
    await assertFails(setDoc(doc(db, `facilities/${FAC}/staffAccounts/natsu`), by('boss', email('not-an-address'))));
    await assertFails(deleteDoc(doc(db, `facilities/${FAC}/staffAccounts/haru`)));
    await assertFails(deleteDoc(doc(db, `facilities/${FAC}/staff/haru`)));
    // 在籍終了での登録は不可（在籍終了は更新で行う）
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/staff/new2`), by('boss', { name: 'x', isActive: false })),
    );
  });

  test('ログインを停止された管理者・在籍終了の管理者は管理者として扱わない', async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      await updateDoc(doc(ctx.firestore(), `facilities/${FAC}/staff/natsu`), { isAdmin: true });
    });
    // 夏男は管理者だがログイン停止 → 所属自体が無効
    const db = personal('natsu');
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/haru`), by('natsu', { isAdmin: true })));
    await assertFails(getDoc(doc(db, `facilities/${FAC}/staffAccounts/haru`)));
  });

  describe('最後の管理者', () => {
    test('別の管理者を示さないと、管理者を減らす変更はできない', async () => {
      const db = personal('boss');
      await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/boss`), by('boss', { isAdmin: false })));
      await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/boss`), by('boss', { loginEnabled: false })));
      await assertFails(updateDoc(doc(db, `facilities/${FAC}/staff/boss`), by('boss', { isActive: false })));
      // 示した職員が管理者でない・自分自身・存在しない
      for (const other of ['haru', 'boss', 'ghost']) {
        await assertFails(
          updateDoc(doc(db, `facilities/${FAC}/staff/boss`), by('boss', { isAdmin: false, otherAdminId: other })),
        );
      }
    });

    test('別の管理者（在籍中・ログイン許可）を示せば外せる', async () => {
      await env.withSecurityRulesDisabled(async (ctx) => {
        await setDoc(doc(ctx.firestore(), `facilities/${FAC}/staff/boss2`), {
          name: '管理 二郎', isActive: true, loginEnabled: true, isAdmin: true,
        });
      });
      const db = personal('boss');
      await assertSucceeds(
        updateDoc(doc(db, `facilities/${FAC}/staff/boss2`), by('boss', { isActive: false, otherAdminId: 'boss' })),
      );
      // boss2 が在籍終了になった後は、boss 自身を外すのに boss2 は使えない
      await assertFails(
        updateDoc(doc(db, `facilities/${FAC}/staff/boss`), by('boss', { isAdmin: false, otherAdminId: 'boss2' })),
      );
    });
  });
});

describe('ログイン履歴（追記だけ・自分の分だけ・読めるのは管理者だけ）', () => {
  const AUTH_TIME = 1764000000;
  // ログインした時刻（auth_time）付きのアカウント
  const withAuthTime = (uid, extra = {}) =>
    env.authenticatedContext(uid, { auth_time: AUTH_TIME, ...extra }).firestore();
  const personalAt = (id) => withAuthTime(`p-${id}`, googleToken(`${id}@example.invalid`));
  const entry = (uid, kind, staffId, staffName) => ({
    uid,
    kind,
    staffId,
    staffName,
    at: serverTimestamp(),
    authTime: AUTH_TIME,
  });
  const path = (uid) => `facilities/${FAC}/loginHistory/${uid}_${AUTH_TIME}`;

  test('個人アカウント・共用端末アカウントは、自分のログインを1件だけ記録できる', async () => {
    await assertSucceeds(setDoc(doc(personalAt('haru'), path('p-haru')), entry('p-haru', 'personal', 'haru', '職員 春子')));
    await assertSucceeds(setDoc(doc(withAuthTime('member-a'), path('member-a')), entry('member-a', 'shared', null, null)));
    // 同じログイン（同じ auth_time）でもう一度書く = 書き換え → 拒否（再読み込みで増えない）
    await assertFails(setDoc(doc(personalAt('haru'), path('p-haru')), entry('p-haru', 'personal', 'haru', '職員 春子')));
  });

  test('書き換え・削除はできない（管理者も）', async () => {
    await assertSucceeds(setDoc(doc(personalAt('haru'), path('p-haru')), entry('p-haru', 'personal', 'haru', '職員 春子')));
    for (const db of [personalAt('haru'), personalAt('boss'), withAuthTime('member-a')]) {
      await assertFails(updateDoc(doc(db, path('p-haru')), { staffName: 'x' }));
      await assertFails(deleteDoc(doc(db, path('p-haru'))));
    }
    await assertFails(deleteDoc(doc(personalAt('boss'), `facilities/${FAC}/loginHistory/h1`)));
  });

  test('自分以外の記録は作れない（他人の uid・別のログイン時刻・別の職員・種類の偽り）', async () => {
    const db = personalAt('haru');
    // 他人の uid の文書
    await assertFails(setDoc(doc(db, path('p-boss')), entry('p-boss', 'personal', 'boss', '管理 一郎')));
    // 自分の文書 ID だが中身の uid が他人
    await assertFails(setDoc(doc(db, path('p-haru')), entry('p-boss', 'personal', 'haru', '職員 春子')));
    // 別のログイン時刻の文書 ID
    await assertFails(
      setDoc(doc(db, `facilities/${FAC}/loginHistory/p-haru_123`), { ...entry('p-haru', 'personal', 'haru', 'x'), authTime: 123 }),
    );
    // 別の職員として
    await assertFails(setDoc(doc(db, path('p-haru')), entry('p-haru', 'personal', 'boss', '管理 一郎')));
    // 個人アカウントが共用端末と偽る・共用端末が個人と偽る
    await assertFails(setDoc(doc(db, path('p-haru')), entry('p-haru', 'shared', null, null)));
    await assertFails(
      setDoc(doc(withAuthTime('member-a'), path('member-a')), entry('member-a', 'personal', 'haru', '職員 春子')),
    );
    // 時刻をクライアントで決める・余計な項目
    await assertFails(
      setDoc(doc(db, path('p-haru')), { ...entry('p-haru', 'personal', 'haru', '職員 春子'), at: new Date(2020, 0, 1) }),
    );
    await assertFails(
      setDoc(doc(db, path('p-haru')), { ...entry('p-haru', 'personal', 'haru', '職員 春子'), extra: 1 }),
    );
  });

  test('所属の無い・無効なアカウントは記録できない', async () => {
    await assertFails(setDoc(doc(withAuthTime('stranger'), path('stranger')), entry('stranger', 'shared', null, null)));
    await assertFails(setDoc(doc(personalAt('natsu'), path('p-natsu')), entry('p-natsu', 'personal', 'natsu', '職員 夏男')));
  });

  test('読めるのは管理者だけ（共用端末・管理者でない個人アカウントは読めない）', async () => {
    await assertSucceeds(getDocs(collection(personalAt('boss'), `facilities/${FAC}/loginHistory`)));
    await assertSucceeds(getDoc(doc(personalAt('boss'), `facilities/${FAC}/loginHistory/h1`)));
    await assertFails(getDocs(collection(personalAt('haru'), `facilities/${FAC}/loginHistory`)));
    await assertFails(getDoc(doc(personalAt('haru'), `facilities/${FAC}/loginHistory/h1`)));
    await assertFails(getDocs(collection(withAuthTime('member-a'), `facilities/${FAC}/loginHistory`)));
  });
});

describe('事業所の下のさらに下の階層（ステップ3で拒否にした）', () => {
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      for (const c of BUSINESS) {
        await setDoc(doc(db, `facilities/${FAC}/${c}/d1/sub/s1`), { v: 1 });
        await setDoc(doc(db, `facilities/${FAC}/${c}/d1/sub/s1/deeper/z1`), { v: 1 });
      }
    });
  });

  // 共用端末・管理者でない個人アカウント・管理者（どれも有効な所属あり）
  const valid = [
    ['共用端末アカウント', () => memberA(), 's-1'],
    ['管理者でない個人アカウント', () => personal('haru'), 'haru'],
    ['管理者の個人アカウント', () => personal('boss'), 'boss'],
  ];
  for (const [label, who, staffId] of valid) {
    test(`${label}: どのコレクションの下の階層も読めない・書けない（担当者の記録があっても）`, async () => {
      const db = who();
      for (const c of BUSINESS) {
        const base = `facilities/${FAC}/${c}/d1/sub`;
        await assertFails(getDoc(doc(db, `${base}/s1`)));
        await assertFails(getDocs(collection(db, base)));
        await assertFails(setDoc(doc(db, `${base}/new`), by(staffId, { v: 1 })));
        await assertFails(updateDoc(doc(db, `${base}/s1`), by(staffId, { v: 2 })));
        await assertFails(deleteDoc(doc(db, `${base}/s1`)));
        await assertFails(getDoc(doc(db, `${base}/s1/deeper/z1`)));
        await assertFails(setDoc(doc(db, `${base}/s1/deeper/new`), by(staffId, { v: 1 })));
      }
    });
  }

  test('その 1 つ上（事業所の下のコレクション）は、これまでどおり所属アカウントが読める', async () => {
    await assertSucceeds(getDoc(doc(memberA(), `facilities/${FAC}/customers/d1`)));
    await assertSucceeds(getDoc(doc(personal('haru'), `facilities/${FAC}/attendance/d1`)));
  });
});

describe('業務日誌（ステップ3）', () => {
  const path = (id) => `facilities/${FAC}/dailyJournals/${id}`;
  const create = (id, staffId = 's-1', extra = {}) => ({
    ...journalDoc(id, extra),
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
    updatedByStaffId: staffId,
    updatedByStaffName: staffId,
  });

  test('所属アカウントは、担当者の記録を付けて今日の日誌を作り、読み、直せる', async () => {
    const db = memberA();
    const today = jstDay(0);
    await assertSucceeds(setDoc(doc(db, path(today)), create(today)));
    await assertSucceeds(getDoc(doc(db, path(today))));
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/dailyJournals`)));
    await assertSucceeds(updateDoc(doc(db, path(today)), audited({ note: '備考' })));
    // 過去の日も作れる・直せる
    await assertSucceeds(setDoc(doc(db, path('2026-11-01')), create('2026-11-01')));
    await assertSucceeds(updateDoc(doc(db, path(JOURNAL_PAST)), audited({ activities: [] })));
    // 個人アカウントは本人の名前で
    const p = personal('haru');
    await assertSucceeds(updateDoc(doc(p, path(today)), by('haru', { note: '春子' })));
    await assertFails(updateDoc(doc(p, path(today)), by('boss', { note: '他人の名前' })));
  });

  test('未来の日（日本時間の明日以降）の日誌は作れない', async () => {
    const db = memberA();
    await assertFails(setDoc(doc(db, path(jstDay(1))), create(jstDay(1))));
    await assertFails(setDoc(doc(db, path(jstDay(40))), create(jstDay(40))));
  });

  test('文書 ID は日付の形だけ。項目の日付と同じでなければならない', async () => {
    const db = memberA();
    for (const id of ['2026-1-01', '2026-02-31', 'today', '2026-11-20x']) {
      await assertFails(setDoc(doc(db, path(id)), create(id)));
    }
    await assertFails(setDoc(doc(db, path('2026-11-02')), create('2026-11-02', 's-1', { date: '2026-11-03' })));
  });

  test('担当者の記録が無い・作成日時が無い・余計な項目・形の違う値は拒否', async () => {
    const db = memberA();
    const id = '2026-11-03';
    await assertFails(setDoc(doc(db, path(id)), journalDoc(id)));
    const { createdAt, ...noCreated } = create(id);
    await assertFails(setDoc(doc(db, path(id)), noCreated));
    await assertFails(setDoc(doc(db, path(id)), { ...create(id), extra: 1 }));
    await assertFails(setDoc(doc(db, path(id)), create(id, 's-1', { staff: 'a' })));
    await assertFails(setDoc(doc(db, path(id)), create(id, 's-1', { activities: 'a' })));
    await assertFails(setDoc(doc(db, path(id)), create(id, 's-1', { note: 'x'.repeat(4001) })));
  });

  test('作成日時と日付は後から変えられない。削除は誰もできない（管理者も）', async () => {
    const db = memberA();
    await assertFails(updateDoc(doc(db, path(JOURNAL_PAST)), audited({ createdAt: serverTimestamp() })));
    await assertFails(updateDoc(doc(db, path(JOURNAL_PAST)), audited({ date: '2026-11-21' })));
    await assertFails(deleteDoc(doc(db, path(JOURNAL_PAST))));
    await assertFails(deleteDoc(doc(personal('boss'), path(JOURNAL_PAST))));
  });

  test('所属の無い・無効・他事業所のアカウントは読めない・書けない', async () => {
    const today = jstDay(0);
    for (const db of [unauth(), noMembership(), memberB(), unregisteredGoogle(), selfMadePassword(), personal('natsu'), personal('aki')]) {
      await assertFails(getDoc(doc(db, path(JOURNAL_PAST))));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/dailyJournals`)));
      await assertFails(setDoc(doc(db, path(today)), create(today)));
      await assertFails(updateDoc(doc(db, path(JOURNAL_PAST)), audited({ note: 'x' })));
    }
  });
});

describe('個別支援計画（ステップ3）', () => {
  const path = (id) => `facilities/${FAC}/supportPlans/${id}`;
  const withAudit = (data, staffId = 's-1', name = '職員 冬子') => ({
    ...data,
    updatedAt: serverTimestamp(),
    updatedByStaffId: staffId,
    updatedByStaffName: name,
  });
  const create = (extra = {}, staffId, name) => ({ ...withAudit(planDoc(extra), staffId, name), createdAt: serverTimestamp() });

  test('所属する全員が読める（共用端末・管理者でない個人アカウント・管理者）', async () => {
    for (const db of [memberA(), personal('haru'), personal('boss')]) {
      await assertSucceeds(getDoc(doc(db, path('agreed1'))));
      await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/supportPlans`)));
    }
  });

  test('担当者の記録を付けて作れる・作成中の計画は直せる。同意を得た日を入れると同意済みにできる', async () => {
    const db = memberA();
    await assertSucceeds(setDoc(doc(db, path('new1')), create()));
    await assertSucceeds(updateDoc(doc(db, path('draft1')), withAudit({ texts: { intention: '直した' } })));
    await assertSucceeds(
      updateDoc(doc(db, path('draft1')), withAudit({ status: 'agreed', explainedOn: '2026-05-02', agreedOn: '2026-05-03' })),
    );
    // 個人アカウントは本人の名前で
    await assertSucceeds(setDoc(doc(personal('haru'), path('new2')), create({}, 'haru', '職員 春子')));
    await assertFails(setDoc(doc(personal('haru'), path('new3')), create({}, 'boss', '管理 一郎')));
  });

  test('担当者の記録が無い・作成日時が無い・余計な項目・形の違う値は拒否', async () => {
    const db = memberA();
    await assertFails(setDoc(doc(db, path('x')), planDoc()));
    await assertFails(setDoc(doc(db, path('x')), withAudit(planDoc())));
    await assertFails(setDoc(doc(db, path('x')), { ...create(), extra: 1 }));
    await assertFails(setDoc(doc(db, path('x')), create({ status: 'done' })));
    await assertFails(setDoc(doc(db, path('x')), create({ customerId: '' })));
    await assertFails(setDoc(doc(db, path('x')), create({ createdOn: '2026/05/01' })));
    await assertFails(setDoc(doc(db, path('x')), create({ rows: 'a' })));
    // 状態と同意を得た日・説明した日が合わない
    await assertFails(setDoc(doc(db, path('x')), create({ status: 'agreed' })));
    await assertFails(setDoc(doc(db, path('x')), create({ status: 'agreed', agreedOn: '2026-05-03' })));
    await assertFails(setDoc(doc(db, path('x')), create({ status: 'draft', explainedOn: '2026-05-02', agreedOn: '2026-05-03' })));
    // 作成中の計画に同意後の修正の記録は付かない
    await assertFails(setDoc(doc(db, path('x')), create({ revisedAfterAgreementAt: serverTimestamp() })));
  });

  test('どの児童の計画か・作成日時は変えられない。削除は誰もできない（管理者も）', async () => {
    const db = memberA();
    await assertFails(updateDoc(doc(db, path('draft1')), withAudit({ customerId: 'c2' })));
    await assertFails(updateDoc(doc(db, path('draft1')), withAudit({ createdAt: serverTimestamp() })));
    await assertFails(deleteDoc(doc(db, path('draft1'))));
    await assertFails(deleteDoc(doc(personal('boss'), path('agreed1'))));
  });

  test('同意済みの計画: 軽い修正は、同意済みのまま「同意後に修正した日時と担当者」を残す形だけ', async () => {
    const db = memberA();
    const revised = (extra = {}) => withAudit({
      texts: { intention: '軽く直した' },
      revisedAfterAgreementAt: serverTimestamp(),
      revisedAfterAgreementByStaffId: 's-1',
      revisedAfterAgreementByStaffName: '職員 冬子',
      ...extra,
    });
    // 記録が無い・他人の名前・時刻を偽る・同意の日付を変える
    await assertFails(updateDoc(doc(db, path('agreed1')), withAudit({ texts: { intention: '記録なし' } })));
    await assertFails(updateDoc(doc(db, path('agreed1')), revised({ revisedAfterAgreementByStaffName: '佐藤' })));
    await assertFails(updateDoc(doc(db, path('agreed1')), revised({ revisedAfterAgreementAt: new Date(2026, 0, 1) })));
    await assertFails(updateDoc(doc(db, path('agreed1')), revised({ agreedOn: '2026-05-20' })));
    await assertFails(updateDoc(doc(db, path('agreed1')), revised({ explainedOn: '2026-05-11' })));
    await assertSucceeds(updateDoc(doc(db, path('agreed1')), revised()));
  });

  test('同意済みの計画: 内容を変えるときは、作成中に戻して説明した日・同意を得た日を空にする形だけ', async () => {
    const db = memberA();
    await assertFails(updateDoc(doc(db, path('agreed1')), withAudit({ status: 'draft', agreedOn: null })));
    await assertSucceeds(
      updateDoc(doc(db, path('agreed1')), withAudit({ status: 'draft', agreedOn: null, explainedOn: null, texts: { intention: '変えた' } })),
    );
  });

  test('同意済みの計画: アセスメントを実施した日だけは、修正の記録なしで入れられる', async () => {
    const db = memberA();
    await assertFails(updateDoc(doc(db, path('agreed1')), withAudit({ assessmentDoneOn: '2026-09-21', managerName: '別の人' })));
    await assertSucceeds(updateDoc(doc(db, path('agreed1')), withAudit({ assessmentDoneOn: '2026-09-20' })));
  });

  test('所属の無い・無効・他事業所のアカウントは読めない・書けない', async () => {
    for (const db of [unauth(), noMembership(), memberB(), unregisteredGoogle(), selfMadePassword(), personal('natsu'), personal('aki')]) {
      await assertFails(getDoc(doc(db, path('agreed1'))));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/supportPlans`)));
      await assertFails(setDoc(doc(db, path('new9')), create()));
      await assertFails(updateDoc(doc(db, path('draft1')), withAudit({ texts: {} })));
    }
  });
});

describe('翌日予約選択の確認の記録（ステップ4）', () => {
  const path = (id) => `facilities/${FAC}/dayConfirmations/${id}`;
  const conf = (date, staffId = 's-1', name = '職員 冬子', extra = {}) => ({
    date,
    confirmedAt: serverTimestamp(),
    confirmedByStaffId: staffId,
    confirmedByStaffName: name,
    usingCount: 12,
    absentCount: 1,
    updatedAt: serverTimestamp(),
    updatedByStaffId: staffId,
    updatedByStaffName: name,
    ...extra,
  });
  const create = (date, staffId, name, extra) => ({ ...conf(date, staffId, name, extra), createdAt: serverTimestamp() });

  test('所属アカウントは明日の分を確認でき、もう一度確認（上書き）もできる。読める', async () => {
    const db = memberA();
    const d = jstDay(1);
    await assertSucceeds(setDoc(doc(db, path(d)), create(d)));
    await assertSucceeds(getDoc(doc(db, path(d))));
    await assertSucceeds(updateDoc(doc(db, path(d)), conf(d, 's-1', '職員 冬子', { usingCount: 11, absentCount: 2 })));
    // 個人アカウントは本人の名前で
    await assertSucceeds(updateDoc(doc(personal('haru'), path(d)), conf(d, 'haru', 'haru')));
    await assertFails(updateDoc(doc(personal('haru'), path(d)), conf(d, 'boss', '管理 一郎')));
    await assertSucceeds(setDoc(doc(db, path(jstDay(5))), create(jstDay(5))));
  });

  test('今日・過去の日は確認できない', async () => {
    const db = memberA();
    await assertFails(setDoc(doc(db, path(jstDay(0))), create(jstDay(0))));
    await assertFails(setDoc(doc(db, path(jstDay(-1))), create(jstDay(-1))));
  });

  test('担当者の記録が無い・確認した人や時刻が記録と違う・形の違う値・余計な項目は拒否', async () => {
    const db = memberA();
    const d = jstDay(1);
    const { updatedAt, ...noAudit } = create(d);
    await assertFails(setDoc(doc(db, path(d)), noAudit));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { confirmedByStaffName: '別の人' })));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { confirmedAt: new Date(2026, 0, 1) })));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { usingCount: -1 })));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { usingCount: '12' })));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { extra: 1 })));
    await assertFails(setDoc(doc(db, path(d)), create(d, 's-1', '職員 冬子', { date: jstDay(2) })));
    for (const id of ['2026-1-01', 'tomorrow']) {
      await assertFails(setDoc(doc(db, path(id)), create(id)));
    }
  });

  test('作成日時・日付は変えられない。削除は誰もできない（管理者も）', async () => {
    const db = memberA();
    const d = jstDay(1);
    await assertSucceeds(setDoc(doc(db, path(d)), create(d)));
    await assertFails(updateDoc(doc(db, path(d)), conf(d, 's-1', '職員 冬子', { createdAt: serverTimestamp() })));
    await assertFails(deleteDoc(doc(db, path(d))));
    await assertFails(deleteDoc(doc(personal('boss'), path(d))));
  });

  test('所属の無い・無効・他事業所のアカウントは読めない・書けない', async () => {
    const d = jstDay(1);
    await env.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), path(d)), { date: d, usingCount: 1, absentCount: 0 });
    });
    for (const db of [unauth(), noMembership(), memberB(), unregisteredGoogle(), selfMadePassword(), personal('natsu'), personal('aki')]) {
      await assertFails(getDoc(doc(db, path(d))));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/dayConfirmations`)));
      await assertFails(setDoc(doc(db, path(jstDay(2))), create(jstDay(2))));
      await assertFails(updateDoc(doc(db, path(d)), conf(d)));
    }
  });
});

// ════════════════════════════════════════════════════════════════
// LINE の空き枠の応募で予定に入れる（ルールは変えていない。Functions の Admin SDK が書く）
// ════════════════════════════════════════════════════════════════

describe('LINE の空き枠の応募で予定に入れる', () => {
  const DAY = '2026-12-01';
  const lineEntry = {
    date: DAY,
    weekKey: '2026-W49',
    customerId: 'a1',
    customerName: '架空 a1',
    status: 'additional',
    plannedStartTime: '14:00',
    plannedEndTime: '17:00',
    transportLocationIndex: null,
    note: null,
    lineClaim: { slotId: `${DAY}_c1`, customerId: 'a1', via: 'line', prev: null },
    updatedByStaffId: null,
    updatedByStaffName: 'LINEの応募',
  };
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_a1`), lineEntry);
      await setDoc(doc(db, `slots/${DAY}_c1`), {
        status: 'filled', facilityId: FAC, dateKey: DAY, claimedBy: { customerId: 'a1' },
      });
    });
  });

  test('空き枠の事業所の項目（facilityId）も、アプリからは書けない・作れない（読みは可）', async () => {
    const db = memberA();
    await assertSucceeds(getDoc(doc(db, `slots/${DAY}_c1`)));
    await assertFails(updateDoc(doc(db, `slots/${DAY}_c1`), { facilityId: OTHER }));
    await assertFails(setDoc(doc(db, `slots/${DAY}_c2`), { status: 'open', facilityId: FAC }));
    await assertFails(
      setDoc(doc(db, `notification_logs/${DAY}_a1`), { status: 'sent', facilityId: FAC }),
    );
  });

  test('応募で入った予定は、職員が担当者の記録を付けて時間・お休みを直せる（印は残る）', async () => {
    const db = memberA();
    const ref = doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_a1`);
    await assertSucceeds(updateDoc(ref, audited({ plannedStartTime: '15:00' })));
    await assertSucceeds(updateDoc(ref, audited({ status: 'cancelled' })));
    const snap = await getDoc(ref);
    if (snap.data().lineClaim?.slotId !== `${DAY}_c1`) throw new Error('印が消えた');
    // 担当者の記録が無い書き込みは今までどおり拒否
    await assertFails(updateDoc(ref, { plannedStartTime: '16:00' }));
  });

  test('ほかの事業所のアカウントは、応募で入った予定を読めない・書けない', async () => {
    const db = memberB();
    const ref = doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_a1`);
    await assertFails(getDoc(ref));
    await assertFails(updateDoc(ref, audited({ status: 'cancelled' })));
  });
});

describe('お迎え先の項目（2026-12-01。ルールは変えていない）', () => {
  const DAY = '2026-12-02';
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `facilities/${FAC}/customers/p1`), {
        name: '架空 p1', nameKana: 'カクウ', isActive: true,
        transportLocations: [{ address: '架空の家', status: 'unresolved', types: [] }],
        updatedByStaffId: 's1', updatedByStaffName: '職員',
      });
      await setDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_p1`), {
        date: DAY, weekKey: '2026-W49', customerId: 'p1', customerName: '架空 p1',
        status: 'planned', transportLocationIndex: null, note: null,
        updatedByStaffId: null, updatedByStaffName: '自動',
      });
    });
  });

  test('職員は担当者の記録を付けて、呼び名・ふだんのお迎え先・その日のお迎え先・帰りのお送りの設定を書ける', async () => {
    const db = memberA();
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/customers/p1`), audited({
      transportLocations: [{ address: '架空の家', status: 'unresolved', types: [], label: '自宅' }],
      usualPickupIndex: 0, usualNoPickup: false,
    })));
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_p1`),
      audited({ transportLocationIndex: null, noPickup: true })));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/transportRoutes/${DAY}_pickup_0`), audited({
      date: DAY, transportType: 'pickup', vehicleIndex: 0,
      stops: [{ customerId: 'p1', address: '架空の家', locationIndex: 0, locationLabel: '自宅' }],
    })));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/settings/app`),
      audited({ dropoffEnabled: false }), { merge: true }));
    // 担当者の記録が無い書き込みは今までどおり拒否
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_p1`),
      { noPickup: false }));
  });

  test('ほかの事業所のアカウントは、お迎え先の項目を読めない・書けない', async () => {
    const db = memberB();
    await assertFails(getDoc(doc(db, `facilities/${FAC}/customers/p1`)));
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_p1`),
      audited({ noPickup: true })));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/settings/app`),
      audited({ dropoffEnabled: true }), { merge: true }));
  });
});

describe('お迎えの時刻と便（2026-12-02。ルールは変えていない）', () => {
  const DAY = '2026-12-02';
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `facilities/${FAC}/customers/t1`), {
        name: '架空 t1', nameKana: 'カクウ', isActive: true, transportLocations: [],
        updatedByStaffId: 's1', updatedByStaffName: '職員',
      });
      await setDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`), {
        date: DAY, weekKey: '2026-W49', customerId: 't1', customerName: '架空 t1',
        status: 'planned', note: null, updatedByStaffId: null, updatedByStaffName: '自動',
      });
    });
  });

  test('職員は担当者の記録を付けて、学校・学年・お迎えの時刻・2 便のルート・便の設定を書ける', async () => {
    const db = memberA();
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/customers/t1`),
      audited({ school: '架空の学校', grade: '中2' })));
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`),
      audited({ pickupTime: '14:40', pickupTimeSource: 'manual' })));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/transportRoutes/${DAY}_pickup_0_t2`), audited({
      date: DAY, transportType: 'pickup', vehicleIndex: 0, trip: 2,
      stops: [{ customerId: 't1', address: '架空の家', pickupTime: '14:40' }],
    })));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/settings/app`), audited({
      tripWindowMinutes: 20, maxWaitMinutes: 15, vehicleTurnaroundMinutes: 40, maxTripsPerVehicle: 2,
    }), { merge: true }));
    // 担当者の記録が無い書き込みは今までどおり拒否
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`),
      { pickupTime: '15:00' }));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/transportRoutes/${DAY}_pickup_1_t2`),
      { date: DAY, transportType: 'pickup', vehicleIndex: 1, trip: 2, stops: [] }));
  });

  test('ほかの事業所のアカウントは、時刻・便を読めない・書けない', async () => {
    const db = memberB();
    await assertFails(getDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`)));
    await assertFails(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`),
      audited({ pickupTime: '14:40' })));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/transportRoutes/${DAY}_pickup_0_t2`),
      audited({ date: DAY, transportType: 'pickup', vehicleIndex: 0, trip: 2, stops: [] })));
  });
});

describe('学校の下校時刻・時間割の入力・4 月の進級（2026-12-05。ルールは変えていない）', () => {
  const DAY = '2026-12-07';
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, `facilities/${FAC}/customers/t1`), {
        name: '架空 t1', nameKana: 'カクウ', isActive: true, transportLocations: [],
        school: '架空の学校', grade: '小6', updatedByStaffId: 's1', updatedByStaffName: '職員',
      });
      await setDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`), {
        date: DAY, weekKey: '2026-W50', customerId: 't1', customerName: '架空 t1',
        status: 'planned', note: null, updatedByStaffId: null, updatedByStaffName: '自動',
      });
    });
  });

  const school = {
    name: '架空の学校', offsetMinutes: null,
    types: [{ id: 't5', name: '5時間' }],
    bands: [{ id: 'all', name: '全学年', grades: [], times: { t5: '14:30' } }],
  };
  const choice = {
    date: DAY, school: '架空の学校', grade: '小6', kind: 'type', typeId: 't5', typeName: '5時間', time: null,
  };

  test('職員は担当者の記録を付けて、学校の表・時間割の入力・時刻の入れ方・学年の年度・迎えに行くまでの分を書ける', async () => {
    const db = memberA();
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/schools/s1`), audited(school), { merge: true }));
    await assertSucceeds(getDoc(doc(db, `facilities/${FAC}/schools/s1`)));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/schoolDayChoices/${DAY}_0a1b2c3d`), audited(choice)));
    await assertSucceeds(getDoc(doc(db, `facilities/${FAC}/schoolDayChoices/${DAY}_0a1b2c3d`)));
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`),
      audited({ pickupTime: '14:40', pickupTimeSource: 'school' })));
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/scheduleEntries/${DAY}_t1`),
      audited({ pickupTime: null, pickupTimeSource: 'schoolNone', noPickup: true })));
    await assertSucceeds(updateDoc(doc(db, `facilities/${FAC}/customers/t1`),
      audited({ gradeYear: 2026, noAutoAdvanceGrade: false, keepSchoolOnAdvance: true })));
    await assertSucceeds(setDoc(doc(db, `facilities/${FAC}/settings/app`),
      audited({ pickupAfterDismissalMinutes: 10 }), { merge: true }));
    // 担当者の記録が無い書き込みは今までどおり拒否
    await assertFails(setDoc(doc(db, `facilities/${FAC}/schools/s2`), school));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/schoolDayChoices/${DAY}_ffffffff`), choice));
  });

  test('ほかの事業所のアカウントは、学校の表・時間割の入力を読めない・書けない', async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `facilities/${FAC}/schools/s1`), school);
      await setDoc(doc(ctx.firestore(), `facilities/${FAC}/schoolDayChoices/${DAY}_0a1b2c3d`), choice);
    });
    const db = memberB();
    await assertFails(getDoc(doc(db, `facilities/${FAC}/schools/s1`)));
    await assertFails(getDoc(doc(db, `facilities/${FAC}/schoolDayChoices/${DAY}_0a1b2c3d`)));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/schools/s3`), audited(school)));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/schoolDayChoices/${DAY}_11111111`), audited(choice)));
  });
});

describe('保護者向け LINE の土台（段3-0。2026-12-09）', () => {
  const C = 'f'.repeat(32); // 連絡先の伏せた印（形式だけ）
  const MONTH = '2026-12';
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      // 生の LINE の ID は形式だけの架空の値
      await setDoc(doc(db, `facilities/${FAC}/lineContacts/${C}`), {
        contactId: C, lineUserId: 'U' + '1'.repeat(32), childIds: ['d1'], blocked: false,
      });
      await setDoc(doc(db, `facilities/${FAC}/lineLinkStatus/d1`), {
        customerId: 'd1', linked: true, contactCount: 1, contacts: [{ contactId: C, blocked: false }],
      });
      await setDoc(doc(db, `facilities/${FAC}/lineMessageLog/l1`), {
        direction: 'out', kind: 'vacancy', customerIds: ['d1'], contactId: C, status: 'sent',
      });
      await setDoc(doc(db, `facilities/${FAC}/lineSendMarks/2026-W50_x`), { status: 'done' });
      await setDoc(doc(db, `facilities/${FAC}/lineUsage/${MONTH}`), { count: 3, limit: 4500 });
      await setDoc(doc(db, 'linking_codes/AAA111'), {
        code: 'AAA111', customerId: 'd1', expiresAt: new Date(2030, 0, 1), facilityId: FAC,
      });
      await setDoc(doc(db, 'linking_codes/BBB222'), {
        code: 'BBB222', customerId: 'd1', expiresAt: new Date(2030, 0, 1),
      });
    });
  });

  const READABLE = ['lineLinkStatus/d1', 'lineMessageLog/l1', 'lineSendMarks/2026-W50_x', `lineUsage/${MONTH}`];

  test('保護者ごとのつながり（生の LINE の ID）は、職員も読めない・書けない', async () => {
    for (const db of [memberA(), personal('haru')]) {
      await assertFails(getDoc(doc(db, `facilities/${FAC}/lineContacts/${C}`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/lineContacts`)));
      await assertFails(setDoc(doc(db, `facilities/${FAC}/lineContacts/${C}`), audited({ childIds: ['d2'] })));
      await assertFails(deleteDoc(doc(db, `facilities/${FAC}/lineContacts/${C}`)));
    }
  });

  test('連携状況・記録・送る回の印・月の通数は、所属する職員が読める。書けない（担当者の記録があっても）', async () => {
    const db = memberA();
    for (const p of READABLE) {
      await assertSucceeds(getDoc(doc(db, `facilities/${FAC}/${p}`)));
      await assertFails(setDoc(doc(db, `facilities/${FAC}/${p}`), audited({ v: 1 })));
      await assertFails(deleteDoc(doc(db, `facilities/${FAC}/${p}`)));
    }
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/lineLinkStatus`)));
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/lineMessageLog`)));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/lineUsage/2027-01`), audited({ count: 0 })));
    await assertFails(setDoc(doc(db, `facilities/${FAC}/lineSendMarks/new`), audited({ status: 'reserved' })));
  });

  test('ほかの事業所のアカウント・所属の無いアカウントは読めない', async () => {
    for (const db of [memberB(), noMembership()]) {
      for (const p of READABLE) await assertFails(getDoc(doc(db, `facilities/${FAC}/${p}`)));
      await assertFails(getDoc(doc(db, `facilities/${FAC}/lineContacts/${C}`)));
    }
  });

  test('連携コードは自分の事業所を書いて発行できる。ほかの事業所を書いたコードは発行できない', async () => {
    const code = (c, extra) => ({ code: c, customerId: 'd1', expiresAt: new Date(2030, 0, 1), ...extra });
    await assertSucceeds(setDoc(doc(memberA(), 'linking_codes/CCC333'), code('CCC333', { facilityId: FAC })));
    await assertFails(setDoc(doc(memberA(), 'linking_codes/DDD444'), code('DDD444', { facilityId: OTHER })));
    // 事業所の無いコード（再読み込みしていない古いアプリ）は今までどおり発行できる
    await assertSucceeds(setDoc(doc(memberA(), 'linking_codes/EEE555'), code('EEE555', {})));
  });

  test('事業所の書かれたコードは、その事業所の所属だけが読める・消せる（古いコードは今までどおり）', async () => {
    await assertSucceeds(getDoc(doc(memberA(), 'linking_codes/AAA111')));
    await assertFails(getDoc(doc(memberB(), 'linking_codes/AAA111')));
    await assertFails(deleteDoc(doc(memberB(), 'linking_codes/AAA111')));
    await assertSucceeds(getDoc(doc(memberB(), 'linking_codes/BBB222')));
    await assertSucceeds(deleteDoc(doc(memberA(), 'linking_codes/AAA111')));
    await assertFails(getDoc(doc(noMembership(), 'linking_codes/BBB222')));
  });

  test('事業所の設定に自動送信の設定（lineAutomation）を担当者の記録付きで書ける（汎用のルールのまま）', async () => {
    await assertSucceeds(setDoc(doc(memberA(), `facilities/${FAC}/settings/app`),
      audited({ lineAutomation: { enabled: false, monthlyLimit: 4500 } }), { merge: true }));
    await assertFails(setDoc(doc(memberB(), `facilities/${FAC}/settings/app`),
      audited({ lineAutomation: { enabled: true } }), { merge: true }));
  });
});

describe('利用当日の確認（段3-C。2026-12-10）', () => {
  const C = 'e'.repeat(32); // 連絡先の伏せた印（形式だけ）
  const D = '2026-12-10';
  const P = (id) => `facilities/${FAC}/pickupConfirmations/${id}`;
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      // Functions が作った記録（送った・LINE で中止）
      await setDoc(doc(db, P(`${D}_d1`)), {
        date: D, customerId: 'd1', customerName: '架空 一', status: 'sent', contactId: C, sendCount: 1,
      });
      await setDoc(doc(db, P(`${D}_d2`)), {
        date: D, customerId: 'd2', customerName: '架空 二', status: 'cancelled', cancelSource: 'line',
      });
    });
  });
  const action = (kind, extra = {}) => ({
    staffAction: { kind, at: serverTimestamp(), staffId: 's-1', staffName: '職員 冬子', ...extra },
  });

  test('所属する職員は読める。ほかの事業所・所属の無いアカウントは読めない', async () => {
    await assertSucceeds(getDoc(doc(memberA(), P(`${D}_d1`))));
    await assertSucceeds(getDocs(collection(memberA(), `facilities/${FAC}/pickupConfirmations`)));
    for (const db of [memberB(), noMembership()]) await assertFails(getDoc(doc(db, P(`${D}_d1`))));
  });

  test('職員は担当者の記録付きで「電話で確認した」「電話で中止」を付けられる', async () => {
    await assertSucceeds(updateDoc(doc(memberA(), P(`${D}_d1`)), audited({ status: 'phone_ok', ...action('phone_ok') })));
    await assertSucceeds(updateDoc(doc(memberA(), P(`${D}_d1`)), audited({ status: 'cancelled', ...action('phone_cancel') })));
  });

  test('まだ記録の無い児童にも電話の結果を付けられる（文書の名前は日付_児童）', async () => {
    const data = { date: D, customerId: 'd3', customerName: '架空 三', status: 'phone_ok', ...action('phone_ok'), createdAt: serverTimestamp() };
    await assertFails(setDoc(doc(memberA(), P(`${D}_d4`)), audited(data)));
    await assertSucceeds(setDoc(doc(memberA(), P(`${D}_d3`)), audited(data)));
  });

  test('電話の欄以外・ほかの状態・担当者の記録と違う印・記録なしは拒否。LINE で中止の記録は変えられない。消せない', async () => {
    const ref = doc(memberA(), P(`${D}_d1`));
    await assertFails(updateDoc(ref, audited({ status: 'yes', ...action('phone_ok') })));
    await assertFails(updateDoc(ref, audited({ status: 'phone_ok', ...action('phone_cancel') })));
    await assertFails(updateDoc(ref, audited({ status: 'phone_ok', ...action('phone_ok', { staffName: '別の人' }) })));
    await assertFails(updateDoc(ref, audited({ status: 'phone_ok', contactId: 'f'.repeat(32), ...action('phone_ok') })));
    await assertFails(updateDoc(ref, { status: 'phone_ok', ...action('phone_ok') }));
    await assertFails(updateDoc(doc(memberA(), P(`${D}_d2`)), audited({ status: 'phone_ok', ...action('phone_ok') })));
    await assertFails(deleteDoc(ref));
    await assertFails(updateDoc(doc(memberB(), P(`${D}_d1`)), audited({ status: 'phone_ok', ...action('phone_ok') })));
  });

  test('当日の確認を送る保護者は、職員が連絡先の印で選べる（ほかの項目・形の違う値は拒否）', async () => {
    const T = `facilities/${FAC}/lineConfirmTargets/d1`;
    await assertSucceeds(setDoc(doc(memberA(), T), audited({ customerId: 'd1', contactId: C })));
    await assertSucceeds(getDoc(doc(memberA(), T)));
    await assertSucceeds(setDoc(doc(memberA(), T), audited({ customerId: 'd1', contactId: null })));
    await assertFails(setDoc(doc(memberA(), T), audited({ customerId: 'd1', contactId: 'U' + '1'.repeat(32) })));
    await assertFails(setDoc(doc(memberA(), T), audited({ customerId: 'd2', contactId: C })));
    await assertFails(setDoc(doc(memberA(), T), audited({ customerId: 'd1', contactId: C, lineUserId: 'x' })));
    await assertFails(setDoc(doc(memberA(), T), { customerId: 'd1', contactId: C }));
    await assertFails(deleteDoc(doc(memberA(), T)));
    await assertFails(getDoc(doc(memberB(), T)));
  });

  test('当日の中止で予定・出席を書く項目（lineDayCancel）は Functions が書く。職員の予定の直しは今までどおり', async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), `facilities/${FAC}/scheduleEntries/${D}_d2`), {
        date: D, customerId: 'd2', status: 'cancelled', lineDayCancel: { source: 'line', prev: { status: 'planned' } },
      });
    });
    await assertSucceeds(updateDoc(doc(memberA(), `facilities/${FAC}/scheduleEntries/${D}_d2`), audited({ status: 'planned' })));
  });
});

describe('週の依頼・週の提出（段3-A。2026-12-10）', () => {
  const W = '2026-W51';
  const S = (id) => `facilities/${FAC}/weeklySubmissions/${id}`;
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, S(`${W}_d1`)), {
        weekKey: W, customerId: 'd1', customerName: '架空 一', status: 'submitted', late: false,
        days: [{ date: '2026-12-14', use: true, typeId: null, typeName: null, time: null }],
        submittedBy: 'e'.repeat(32), revision: 1, noticeCount: 1,
      });
      await setDoc(doc(db, `facilities/${FAC}/weeklyRequests/${W}`), { weekKey: W, requestSent: 3 });
      await setDoc(doc(db, `facilities/${FAC}/weeklyResendMarks/2026-12-13_${'e'.repeat(32)}`), { customerId: 'd1' });
    });
  });

  test('所属する職員は提出と依頼を読める。ほかの事業所・所属の無いアカウントは読めない', async () => {
    await assertSucceeds(getDoc(doc(memberA(), S(`${W}_d1`))));
    await assertSucceeds(getDocs(query(collection(memberA(), `facilities/${FAC}/weeklySubmissions`), where('weekKey', '==', W))));
    await assertSucceeds(getDoc(doc(memberA(), `facilities/${FAC}/weeklyRequests/${W}`)));
    for (const db of [memberB(), noMembership()]) {
      await assertFails(getDoc(doc(db, S(`${W}_d1`))));
      await assertFails(getDoc(doc(db, `facilities/${FAC}/weeklyRequests/${W}`)));
    }
  });

  test('保護者の申請・依頼は職員から書けない・消せない（担当者の記録を付けても）', async () => {
    const ref = doc(memberA(), S(`${W}_d1`));
    await assertFails(updateDoc(ref, audited({ status: 'not_submitted' })));
    await assertFails(setDoc(doc(memberA(), S(`${W}_d2`)), audited({ weekKey: W, customerId: 'd2', status: 'submitted' })));
    await assertFails(deleteDoc(ref));
    await assertFails(setDoc(doc(memberA(), `facilities/${FAC}/weeklyRequests/${W}`), audited({ weekKey: W })));
  });

  test('手での送り直しの印は職員も読めない・書けない', async () => {
    const M = `facilities/${FAC}/weeklyResendMarks/2026-12-13_${'e'.repeat(32)}`;
    await assertFails(getDoc(doc(memberA(), M)));
    await assertFails(deleteDoc(doc(memberA(), M)));
    await assertFails(setDoc(doc(memberA(), `facilities/${FAC}/weeklyResendMarks/x`), audited({ customerId: 'd1' })));
  });
});

describe('週の申請の承認（段3-B。2026-12-10）', () => {
  const W = '2026-W51';
  const S = (id) => `facilities/${FAC}/weeklySubmissions/${id}`;
  beforeEach(async () => {
    await env.withSecurityRulesDisabled(async (ctx) => {
      const db = ctx.firestore();
      await setDoc(doc(db, S(`${W}_d1`)), {
        weekKey: W, customerId: 'd1', customerName: '架空 一', status: 'submitted', late: false,
        days: [{ date: '2026-12-14', use: true, typeId: null, typeName: null, time: null }],
        revision: 2, noticeCount: 0, approval: null, resultNotice: null,
      });
      await setDoc(doc(db, S(`${W}_d2`)), {
        weekKey: W, customerId: 'd2', customerName: '架空 二', status: 'not_submitted', revision: 0,
      });
    });
  });
  const approval = (extra = {}) => ({
    revision: 2,
    days: { '2026-12-14': { decision: 'approved', use: true, typeId: null, typeName: null, time: null, pickupTime: null } },
    previous: null,
    previousRevision: null,
    state: 'pending',
    complete: false,
    notify: false,
    decidedAt: serverTimestamp(),
    staffId: 's-1',
    staffName: '職員 冬子',
    ...extra,
  });

  test('職員は承認の欄を担当者の記録付きで書ける', async () => {
    await assertSucceeds(updateDoc(doc(memberA(), S(`${W}_d1`)), audited({ approval: approval() })));
    await assertSucceeds(updateDoc(doc(memberA(), S(`${W}_d1`)),
      audited({ approval: approval({ state: 'partial', complete: true, notify: true }) })));
  });

  test('申請の欄・知らせの記録は書けない。担当者の記録なし・違う担当者・古い申請への承認・未提出への承認は拒否', async () => {
    const ref = doc(memberA(), S(`${W}_d1`));
    await assertFails(updateDoc(ref, audited({ approval: approval(), days: [] })));
    await assertFails(updateDoc(ref, audited({ approval: approval(), revision: 3 })));
    await assertFails(updateDoc(ref, audited({ approval: approval(), late: true })));
    await assertFails(updateDoc(ref, audited({ resultNotice: { key: 'x', sent: 1 } })));
    await assertFails(updateDoc(ref, { approval: approval() }));
    await assertFails(updateDoc(ref, audited({ approval: approval({ staffName: '別の人' }) })));
    await assertFails(updateDoc(ref, audited({ approval: approval({ staffId: 's-2' }) })));
    await assertFails(updateDoc(ref, audited({ approval: approval({ revision: 1 }) })));
    await assertFails(updateDoc(ref, audited({ approval: approval({ state: 'done' }) })));
    await assertFails(updateDoc(ref, audited({ approval: approval({ extra: 1 }) })));
    await assertFails(updateDoc(ref, audited({ approval: approval({ decidedAt: new Date('2026-01-01') }) })));
    await assertFails(updateDoc(doc(memberA(), S(`${W}_d2`)), audited({ approval: approval({ revision: 0 }) })));
  });

  test('作る・消すことはできない。ほかの事業所は書けない', async () => {
    await assertFails(setDoc(doc(memberA(), S(`${W}_d9`)), audited({ weekKey: W, customerId: 'd9', status: 'submitted', approval: approval() })));
    await assertFails(deleteDoc(doc(memberA(), S(`${W}_d1`))));
    await assertFails(updateDoc(doc(memberB(), S(`${W}_d1`)), audited({ approval: approval() })));
    await assertFails(updateDoc(doc(noMembership(), S(`${W}_d1`)), audited({ approval: approval() })));
  });
});

// ════════════════════════════════════════════════════════════════
// 運転日誌（2026-12-13 段1）
// ════════════════════════════════════════════════════════════════
describe('運転日誌（2026-12-13）', () => {
  const D = '2026-12-14';
  const PLAN = `${D}_pickup_0`;
  const MANUAL = `${D}_manual_abc123def456`;
  const L = (id) => `facilities/${FAC}/drivingLogs/${id}`;
  const E = (id, e) => `facilities/${FAC}/drivingLogs/${id}/edits/${e}`;
  const O = (v) => `facilities/${FAC}/vehicleOdometers/${v}`;
  const t = (h, m) => Timestamp.fromDate(new Date(2026, 11, 14, h, m));
  const log = (extra = {}) => ({
    date: D, kind: 'pickup', vehicleIndex: 0, vehicleName: '車両A', trip: 1, source: 'plan',
    routeId: 'r-1', driverStaffId: 's-1', driverName: '職員 冬子', departedAt: t(16, 5),
    returnedAt: null, odometer: null, prevOdometer: null,
    riders: [], planned: [{ customerId: 'c1', name: '架空 一郎' }], note: '', voided: false,
    editCount: 0, lastEditId: null, ...extra,
  });
  const created = (extra = {}, staff = audited) => ({ ...staff(log(extra)), createdAt: serverTimestamp() });
  const returned = { returnedAt: t(17, 10), odometer: 12354, prevOdometer: 12345,
    riders: [{ customerId: 'c1', name: '架空 一郎' }] };
  const odo = (extra = {}) => audited({ vehicleIndex: 0, vehicleName: '車両A', odometer: 12354,
    at: t(17, 10), logId: PLAN, ...extra });
  const editDoc = (extra = {}) => ({ ...audited({ logId: PLAN, changes: [{ field: 'odometer', before: '12,354', after: '12,355' }],
    reason: '', ...extra }), createdAt: serverTimestamp() });
  /** 帰社したあとの運行を置く（ルール無視） */
  const seedReturned = async (id = PLAN, extra = {}) => env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), L(id)), { ...log({ ...returned, ...extra }), createdAt: t(16, 5) });
  });

  test('出発（作る）・帰社（前回の数字と一緒に）・読むことができる。手で始めた運行も', async () => {
    const db = memberA();
    await assertSucceeds(setDoc(doc(db, L(PLAN)), created()));
    const b = writeBatch(db);
    b.set(doc(db, L(PLAN)), audited(log(returned)), { merge: true });
    b.set(doc(db, O(0)), odo(), { merge: true });
    await assertSucceeds(b.commit());
    await assertSucceeds(getDoc(doc(db, L(PLAN))));
    await assertSucceeds(getDocs(query(collection(db, `facilities/${FAC}/drivingLogs`),
      where('date', '>=', '2026-12-01'), where('date', '<=', '2026-12-31'))));
    await assertSucceeds(getDoc(doc(db, O(0))));
    await assertSucceeds(setDoc(doc(db, L(MANUAL)), created({ source: 'manual', kind: 'dropoff', routeId: null })));
    await assertSucceeds(setDoc(doc(db, L(`${D}_dropoff_1_t2`)), created({ kind: 'dropoff', vehicleIndex: 1, trip: 2 })));
  });

  test('運転した人は押した担当者と別の人でもよい（個人アカウントの記録は本人のまま）', async () => {
    const p = personal('haru');
    await assertSucceeds(setDoc(doc(p, L(PLAN)), { ...by('haru', log({ driverStaffId: 'boss', driverName: '管理 一郎' })), createdAt: serverTimestamp() }));
    await assertFails(setDoc(doc(p, L(MANUAL)), { ...by('boss', log({ source: 'manual' })), createdAt: serverTimestamp() }));
  });

  test('文書 ID・項目の形が違うものは拒否', async () => {
    const db = memberA();
    for (const id of ['2026-12-14', `${D}_pickup_x`, `${D}_walk_0`, `2026-12-15_pickup_0`, `${D}_manual_ab`, `${D}_manual_a/b`.replace('/', '-')]) {
      await assertFails(setDoc(doc(db, L(id)), created()));
    }
    await assertFails(setDoc(doc(db, L(MANUAL)), created()));            // 手で始めた ID に計画の印
    await assertFails(setDoc(doc(db, L(PLAN)), created({ source: 'manual' })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ extra: 1 })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ kind: 'other' })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ odometer: -1 })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ odometer: 1.5 })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ prevOdometer: 10000000 })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ riders: Array.from({ length: 31 }, (_, i) => ({ customerId: `c${i}`, name: 'x' })) })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ note: 'x'.repeat(501) })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ departedAt: '16:05' })));
    // 帰社にはメーターの数字と出発が要る
    await assertFails(setDoc(doc(db, L(PLAN)), created({ returnedAt: t(17, 0) })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ returnedAt: t(17, 0), odometer: 1, departedAt: null })));
    // 作るときは直しの記録なし・取り消しなし・作成日時と担当者の記録が要る
    await assertFails(setDoc(doc(db, L(PLAN)), created({ editCount: 1 })));
    await assertFails(setDoc(doc(db, L(PLAN)), created({ voided: true })));
    await assertFails(setDoc(doc(db, L(PLAN)), audited(log())));
    await assertFails(setDoc(doc(db, L(PLAN)), { ...log(), createdAt: serverTimestamp() }));
  });

  test('帰社したあとの行は、同じ書き込みで直しの記録を作らないと直せない', async () => {
    await seedReturned();
    const db = memberA();
    // 直しの記録なし
    await assertFails(updateDoc(doc(db, L(PLAN)), audited({ odometer: 12355 })));
    // 数だけ増やして記録を作らない
    await assertFails(updateDoc(doc(db, L(PLAN)), audited({ odometer: 12355, editCount: 1, lastEditId: 'e1' })));
    // 記録だけ作る（運転日誌の最後の直しの記録になっていない）
    await assertFails(setDoc(doc(db, E(PLAN, 'e1')), editDoc()));
    // 一緒に書けば通る
    const b = writeBatch(db);
    b.set(doc(db, L(PLAN)), audited(log({ ...returned, odometer: 12355, editCount: 1, lastEditId: 'e1' })), { merge: true });
    b.set(doc(db, E(PLAN, 'e1')), editDoc());
    await assertSucceeds(b.commit());
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/drivingLogs/${PLAN}/edits`)));
    // 2 つ飛ばしは不可
    const b2 = writeBatch(db);
    b2.set(doc(db, L(PLAN)), audited(log({ ...returned, editCount: 3, lastEditId: 'e3' })), { merge: true });
    b2.set(doc(db, E(PLAN, 'e3')), editDoc());
    await assertFails(b2.commit());
    // 直しの記録は書き換え・削除できない
    await assertFails(updateDoc(doc(db, E(PLAN, 'e1')), audited({ reason: '書き換え' })));
    await assertFails(deleteDoc(doc(db, E(PLAN, 'e1'))));
    await assertFails(deleteDoc(doc(personal('boss'), E(PLAN, 'e1'))));
  });

  test('取り消しの印も直しの記録と一緒。取り消した行も記録なしでは戻せない', async () => {
    await seedReturned();
    const db = memberA();
    await assertFails(updateDoc(doc(db, L(PLAN)), audited({ voided: true })));
    const b = writeBatch(db);
    b.set(doc(db, L(PLAN)), audited(log({ ...returned, voided: true, editCount: 1, lastEditId: 'v1' })), { merge: true });
    b.set(doc(db, E(PLAN, 'v1')), editDoc({ changes: [{ field: 'voided', before: '取り消しなし', after: '取り消し' }] }));
    await assertSucceeds(b.commit());
    await assertFails(updateDoc(doc(db, L(PLAN)), audited({ voided: false })));
  });

  test('どの運行か・作成日時は変えられない。削除は誰もできない', async () => {
    await seedReturned();
    const db = memberA();
    for (const [k, v] of [['date', '2026-12-15'], ['kind', 'dropoff'], ['vehicleIndex', 1], ['trip', 2], ['routeId', 'r-2'], ['source', 'manual']]) {
      const b = writeBatch(db);
      b.set(doc(db, L(PLAN)), audited(log({ ...returned, [k]: v, editCount: 1, lastEditId: `k-${k}` })), { merge: true });
      b.set(doc(db, E(PLAN, `k-${k}`)), editDoc());
      await assertFails(b.commit());
    }
    await assertFails(deleteDoc(doc(db, L(PLAN))));
    await assertFails(deleteDoc(doc(personal('boss'), L(PLAN))));
  });

  test('車ごとの前回の数字: 形の違うもの・番号の違うものは拒否。削除はできない', async () => {
    const db = memberA();
    await assertSucceeds(setDoc(doc(db, O(0)), odo()));
    await assertFails(setDoc(doc(db, O(1)), odo()));
    await assertFails(setDoc(doc(db, O('car-a')), odo()));
    await assertFails(setDoc(doc(db, O(0)), odo({ odometer: -5 })));
    await assertFails(setDoc(doc(db, O(0)), odo({ odometer: '12354' })));
    await assertFails(setDoc(doc(db, O(0)), odo({ extra: 1 })));
    await assertFails(setDoc(doc(db, O(0)), { vehicleIndex: 0, vehicleName: '車両A', odometer: 1, at: null, logId: null }));
    await assertFails(deleteDoc(doc(db, O(0))));
  });

  test('所属の無い・無効・他事業所のアカウントは読めない・書けない', async () => {
    await seedReturned();
    for (const db of [unauth(), noMembership(), memberB(), unregisteredGoogle(), selfMadePassword(), personal('natsu'), personal('aki')]) {
      await assertFails(getDoc(doc(db, L(PLAN))));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/drivingLogs`)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/drivingLogs/${PLAN}/edits`)));
      await assertFails(setDoc(doc(db, L(MANUAL)), created({ source: 'manual' })));
      await assertFails(setDoc(doc(db, O(0)), odo()));
      await assertFails(getDoc(doc(db, O(0))));
    }
  });
});

describe('出勤簿（2026-12-14）', () => {
  const P = (id) => `facilities/${FAC}/timePunches/${id}`;
  const PE = (id) => `facilities/${FAC}/timePunchEdits/${id}`;
  const PR = (id) => `facilities/${FAC}/staffPresence/${id}`;
  const PUNCHES = `facilities/${FAC}/timePunches`;
  const EDITS = `facilities/${FAC}/timePunchEdits`;
  const today = jstDay(0);
  const monthFrom = today.slice(0, 8) + '01';
  const monthTo = today.slice(0, 8) + '31';
  // 保存先の時刻のふりをする値は 1 分前にする（今の時刻だと、エミュレータでは同じミリ秒になることがある）
  /** 押した記録（[who] は記録した人。共用の端末は押した職員） */
  const punch = (staffId, extra = {}, who = staffId) => ({
    staffId, staffName: staffId, workDate: today, kind: 'in', deviceAt: Timestamp.now(),
    serverAt: serverTimestamp(), source: 'shared', breakMinutes: null, voidsPunchId: null,
    createdAt: serverTimestamp(), updatedAt: serverTimestamp(), updatedByStaffId: who, updatedByStaffName: who,
    ...extra,
  });
  const mine = (staffId, extra = {}) => punch(staffId, { source: 'personal', ...extra });
  const presence = (staffId, refId, extra = {}, who = staffId) => ({
    staffId, staffName: staffId, state: 'working', workDate: today, inAt: Timestamp.now(),
    breakStartAt: null, outAt: null, sessionKey: refId, lastRefKind: 'punch', lastRefId: refId,
    updatedAt: serverTimestamp(), updatedByStaffId: who, updatedByStaffName: who, ...extra,
  });
  const edit = (staffId, extra = {}, who = staffId, byRole = 'self') => ({
    staffId, staffName: staffId, workDate: today, action: 'setLeave', punchKind: null, at: null,
    targetId: null, targetKind: null, breakMinutes: null, leaveKind: 'off', before: '', after: '休み',
    reason: '架空の理由', byRole, createdAt: serverTimestamp(), updatedAt: serverTimestamp(),
    updatedByStaffId: who, updatedByStaffName: who, ...extra,
  });
  /** 前からある押した記録（ルール無視）。[ago] 分前に受け取った */
  const seedPunch = (id, staffId, extra = {}, ago = 0) => env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), P(id)), {
      staffId, staffName: staffId, workDate: today, kind: 'in',
      deviceAt: Timestamp.fromMillis(Date.now() - ago * 60000),
      serverAt: Timestamp.fromMillis(Date.now() - ago * 60000), source: 'shared',
      breakMinutes: null, voidsPunchId: null, ...extra,
    });
  });
  const seedEdit = (id, staffId) => env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), PE(id)), { staffId, workDate: today, action: 'addPunch' });
  });
  /** 押した記録と今日の状態を一緒に書く */
  const punchWithPresence = (db, id, data, pres) => {
    const b = writeBatch(db);
    b.set(doc(db, P(id)), data);
    b.set(doc(db, PR(data.staffId)), pres);
    return b.commit();
  };

  test('共用の端末: 誰の分でも押せる（今日の状態も一緒に）。今日の状態は読めるが、押した記録・直しの記録は読めない', async () => {
    await seedPunch('old-haru', 'haru');
    await seedEdit('e-haru', 'haru');
    const db = memberA();
    await assertSucceeds(punchWithPresence(db, 'p1', punch('haru'), presence('haru', 'p1')));
    await assertSucceeds(punchWithPresence(db, 'p2', punch('boss'), presence('boss', 'p2')));
    await assertSucceeds(getDoc(doc(db, PR('haru'))));
    await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/staffPresence`)));
    // ほかの職員（押した本人を含む）の押した記録・直しの記録は読めない
    await assertFails(getDoc(doc(db, P('old-haru'))));
    await assertFails(getDocs(collection(db, PUNCHES)));
    await assertFails(getDocs(query(collection(db, PUNCHES), where('staffId', '==', 'haru'))));
    await assertFails(getDocs(query(collection(db, PUNCHES),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertFails(getDoc(doc(db, PE('e-haru'))));
    await assertFails(getDocs(collection(db, EDITS)));
    // 直しは個人アカウントだけ
    await assertFails(setDoc(doc(db, PE('e1')), edit('haru', {}, 'haru')));
    // 押した端末の種類はごまかせない
    await assertFails(setDoc(doc(db, P('p3')), punch('haru', { source: 'personal' })));
  });

  test('個人アカウント: 自分の分だけ押せる。他人の分は押せない', async () => {
    const db = personal('haru');
    await assertSucceeds(punchWithPresence(db, 'p1', mine('haru'), presence('haru', 'p1')));
    // 他人の分（記録した人を本人にしても、他人の名前にしても）
    await assertFails(setDoc(doc(db, P('p2')), mine('boss', {}, 'haru')));
    await assertFails(setDoc(doc(db, P('p2')), mine('boss', { updatedByStaffId: 'boss' })));
    await assertFails(setDoc(doc(db, P('p2')), punch('haru', { source: 'shared' })));
    // 管理者でも、押せるのは自分の分だけ
    await assertFails(setDoc(doc(personal('boss'), P('p3')), mine('haru', { updatedByStaffId: 'boss' })));
    await assertSucceeds(setDoc(doc(personal('boss'), P('p3')), mine('boss')));
  });

  test('個人アカウント: 自分の押した記録・直しの記録だけ読める。他人の分は読めない', async () => {
    await seedPunch('h1', 'haru');
    await seedPunch('b1', 'boss');
    await seedEdit('eh', 'haru');
    await seedEdit('eb', 'boss');
    const db = personal('haru');
    await assertSucceeds(getDoc(doc(db, P('h1'))));
    await assertSucceeds(getDocs(query(collection(db, PUNCHES), where('staffId', '==', 'haru'),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertSucceeds(getDocs(query(collection(db, EDITS), where('staffId', '==', 'haru'),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertSucceeds(getDoc(doc(db, PE('eh'))));
    await assertFails(getDoc(doc(db, P('b1'))));
    await assertFails(getDoc(doc(db, PE('eb'))));
    await assertFails(getDocs(collection(db, PUNCHES)));
    await assertFails(getDocs(query(collection(db, PUNCHES), where('staffId', '==', 'boss'))));
    await assertFails(getDocs(query(collection(db, PUNCHES),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertFails(getDocs(collection(db, EDITS)));
  });

  test('管理者: 全員分を読める', async () => {
    await seedPunch('h1', 'haru');
    await seedEdit('eh', 'haru');
    const db = personal('boss');
    await assertSucceeds(getDoc(doc(db, P('h1'))));
    await assertSucceeds(getDocs(query(collection(db, PUNCHES),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertSucceeds(getDocs(query(collection(db, PUNCHES), where('staffId', '==', 'haru'),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertSucceeds(getDocs(query(collection(db, EDITS),
      where('workDate', '>=', monthFrom), where('workDate', '<=', monthTo))));
    await assertSucceeds(getDoc(doc(db, PE('eh'))));
  });

  test('直し: 本人は自分の分だけ、管理者は全員分。他人の分は直せない', async () => {
    await seedPunch('h1', 'haru');
    await seedPunch('b1', 'boss');
    const haru = personal('haru');
    const boss = personal('boss');
    await assertSucceeds(setDoc(doc(haru, PE('e1')), edit('haru')));
    await assertSucceeds(setDoc(doc(haru, PE('e2')), edit('haru', {
      action: 'voidPunch', leaveKind: null, targetId: 'h1', targetKind: 'punch' })));
    // 本人が他人の分・管理者のふり
    await assertFails(setDoc(doc(haru, PE('e3')), edit('boss', {}, 'haru')));
    await assertFails(setDoc(doc(haru, PE('e3')), edit('boss', {}, 'haru', 'admin')));
    await assertFails(setDoc(doc(haru, PE('e3')), edit('haru', {}, 'haru', 'admin')));
    // 本人が自分の直しで他人の記録を無効にする
    await assertFails(setDoc(doc(haru, PE('e3')), edit('haru', {
      action: 'voidPunch', leaveKind: null, targetId: 'b1', targetKind: 'punch' })));
    // 管理者は他人の分を直せる（印は admin）。本人の印は付けられない
    await assertSucceeds(setDoc(doc(boss, PE('e4')), edit('haru', {
      action: 'addPunch', leaveKind: null, punchKind: 'out', at: Timestamp.now() }, 'boss', 'admin')));
    await assertFails(setDoc(doc(boss, PE('e5')), edit('haru', {}, 'boss', 'self')));
  });

  test('押した記録・直しの記録は、誰も書き換え・削除できない', async () => {
    await seedPunch('h1', 'haru');
    await env.withSecurityRulesDisabled(async (ctx) => {
      await setDoc(doc(ctx.firestore(), PE('e1')), edit('haru', { createdAt: Timestamp.now(), updatedAt: Timestamp.now() }));
    });
    for (const db of [memberA(), personal('haru'), personal('boss')]) {
      await assertFails(updateDoc(doc(db, P('h1')), { kind: 'out' }));
      await assertFails(setDoc(doc(db, P('h1')), punch('haru')));
      await assertFails(deleteDoc(doc(db, P('h1'))));
      await assertFails(updateDoc(doc(db, PE('e1')), { reason: '書き換え' }));
      await assertFails(deleteDoc(doc(db, PE('e1'))));
    }
  });

  test('押した記録の形: 受け取った時刻・勤務の日・種類・休憩の分・在籍中の職員', async () => {
    const db = memberA();
    await assertSucceeds(setDoc(doc(db, P('ok')), punch('haru', { kind: 'out', breakMinutes: 60 })));
    await assertFails(setDoc(doc(db, P('x1')), punch('haru', { serverAt: Timestamp.fromMillis(Date.now() - 60000) })));
    await assertFails(setDoc(doc(db, P('x2')), punch('haru', { createdAt: Timestamp.fromMillis(Date.now() - 60000) })));
    await assertFails(setDoc(doc(db, P('x3')), punch('haru', { kind: 'lunch' })));
    await assertFails(setDoc(doc(db, P('x4')), punch('haru', { breakMinutes: 30 })));          // 出勤に休憩
    await assertFails(setDoc(doc(db, P('x5')), punch('haru', { kind: 'out', breakMinutes: 601 })));
    await assertFails(setDoc(doc(db, P('x6')), punch('haru', { workDate: jstDay(2) })));        // 未来の日
    await assertFails(setDoc(doc(db, P('x7')), punch('haru', { workDate: jstDay(-10) })));      // 古すぎる日
    await assertSucceeds(setDoc(doc(db, P('x8')), punch('haru', { workDate: jstDay(-7) })));    // 電波が無くて遅れて届いた
    await assertFails(setDoc(doc(db, P('x9')), punch('haru', { workDate: '2026/12/14' })));
    await assertFails(setDoc(doc(db, P('xa')), punch('aki')));                                   // 在籍終了の職員
    await assertFails(setDoc(doc(db, P('xb')), punch('nobody')));                                // いない職員
    await assertFails(setDoc(doc(db, P('xc')), punch('haru', { extra: 1 })));
    await assertFails(setDoc(doc(db, P('xd')), punch('haru', { deviceAt: '9:00' })));
    await assertFails(setDoc(doc(db, P('xe')), punch('haru', { voidsPunchId: 'ok' })));          // 取り消しでないのに
    const { updatedAt, ...noAudit } = punch('haru');
    await assertFails(setDoc(doc(db, P('xf')), noAudit));
  });

  test('取り消し: 同じ職員の、受け取ってから 10 分の間の記録だけ', async () => {
    await seedPunch('fresh', 'haru');
    await seedPunch('old', 'haru', {}, 30);
    await seedPunch('boss1', 'boss');
    await seedPunch('void1', 'haru', { kind: 'void', voidsPunchId: 'fresh' });
    const db = memberA();
    const v = (target, staffId = 'haru') => punch(staffId, { kind: 'void', voidsPunchId: target });
    await assertSucceeds(setDoc(doc(db, P('c1')), v('fresh')));
    await assertFails(setDoc(doc(db, P('c2')), v('old')));
    await assertFails(setDoc(doc(db, P('c3')), v('boss1')));
    await assertFails(setDoc(doc(db, P('c4')), v('void1')));
    await assertFails(setDoc(doc(db, P('c5')), v('missing')));
    await assertFails(setDoc(doc(db, P('c6')), punch('haru', { kind: 'void', voidsPunchId: null })));
  });

  test('直しの形: 理由が要る・種類ごとの項目・未来の日は不可', async () => {
    await seedPunch('h1', 'haru');
    const db = personal('haru');
    await assertFails(setDoc(doc(db, PE('x1')), edit('haru', { reason: '' })));
    await assertFails(setDoc(doc(db, PE('x2')), edit('haru', { reason: 'x'.repeat(201) })));
    await assertFails(setDoc(doc(db, PE('x3')), edit('haru', { leaveKind: 'sick' })));
    await assertFails(setDoc(doc(db, PE('x4')), edit('haru', { action: 'addPunch', leaveKind: null, punchKind: 'in' })));
    await assertFails(setDoc(doc(db, PE('x5')), edit('haru', { action: 'addPunch', leaveKind: null, punchKind: 'void', at: Timestamp.now() })));
    await assertFails(setDoc(doc(db, PE('x6')), edit('haru', { action: 'setBreak', leaveKind: null, targetId: 'h1', targetKind: 'punch', breakMinutes: 601 })));
    await assertSucceeds(setDoc(doc(db, PE('x7')), edit('haru', { action: 'setBreak', leaveKind: null, targetId: 'h1', targetKind: 'punch', breakMinutes: 45 })));
    await assertFails(setDoc(doc(db, PE('x8')), edit('haru', { workDate: jstDay(3) })));
    await assertSucceeds(setDoc(doc(db, PE('x9')), edit('haru', { workDate: '2026-10-01' })));   // 過去の月は直せる
    await assertFails(setDoc(doc(db, PE('xa')), edit('haru', { createdAt: Timestamp.fromMillis(Date.now() - 60000) })));
    await assertFails(setDoc(doc(db, PE('xb')), edit('haru', { extra: 1 })));
  });

  test('今日の状態: 同じ書き込みで作った、その職員の記録が要る。削除はできない', async () => {
    await seedPunch('old', 'haru', {}, 1);
    const db = memberA();
    // 記録なし・前からある記録・ほかの職員の記録
    await assertFails(setDoc(doc(db, PR('haru')), presence('haru', 'none')));
    await assertFails(setDoc(doc(db, PR('haru')), presence('haru', 'old')));
    await assertFails(punchWithPresence(db, 'p1', punch('boss'), { ...presence('haru', 'p1') }));
    // 形の違うもの
    const b = writeBatch(db);
    b.set(doc(db, P('p2')), punch('haru'));
    b.set(doc(db, PR('haru')), presence('haru', 'p2', { state: 'sleeping' }));
    await assertFails(b.commit());
    // 管理者の直しと一緒なら、管理者がほかの職員の状態を直せる。本人でない職員は不可
    const boss = personal('boss');
    const b2 = writeBatch(boss);
    b2.set(doc(boss, PE('e1')), edit('haru', { action: 'addPunch', leaveKind: null, punchKind: 'out', at: Timestamp.now() }, 'boss', 'admin'));
    b2.set(doc(boss, PR('haru')), presence('haru', 'e1', { state: 'done', lastRefKind: 'edit' }, 'boss'));
    await assertSucceeds(b2.commit());
    await assertSucceeds(punchWithPresence(db, 'p3', punch('haru'), presence('haru', 'p3')));
    await assertFails(deleteDoc(doc(db, PR('haru'))));
    await assertFails(deleteDoc(doc(boss, PR('haru'))));
  });

  test('所属の無い・無効・他事業所のアカウントは読めない・書けない', async () => {
    await seedPunch('h1', 'haru');
    for (const db of [unauth(), noMembership(), memberB(), unregisteredGoogle(), selfMadePassword(), personal('natsu'), personal('aki')]) {
      await assertFails(getDoc(doc(db, P('h1'))));
      await assertFails(getDocs(collection(db, PUNCHES)));
      await assertFails(getDocs(collection(db, `facilities/${FAC}/staffPresence`)));
      await assertFails(setDoc(doc(db, P('n1')), punch('haru')));
      await assertFails(setDoc(doc(db, P('n2')), mine('natsu')));
      await assertFails(setDoc(doc(db, PE('n3')), edit('natsu')));
    }
  });
});

describe('事業所の暦とシフト（2026-12-14 段B0・B1）', () => {
  const CAL = (id) => `facilities/${FAC}/calendarMonths/${id}`;
  const SH = (id) => `facilities/${FAC}/shiftMonths/${id}`;
  const M = '2027-01';
  const by = (who, extra = {}) => ({
    updatedAt: serverTimestamp(), updatedByStaffId: who, updatedByStaffName: who, ...extra,
  });
  const seed = () => env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), CAL(M)), { days: { '02': { open: false, event: '架空の行事' } } });
    await setDoc(doc(ctx.firestore(), SH(M)), { cells: { haru: { '05': { k: 'off' } } } });
  });

  test('共用の端末・管理者でない個人アカウント: 暦とシフトを読めるが、書けない', async () => {
    await seed();
    for (const [db, who] of [[memberA(), 'haru'], [personal('haru'), 'haru']]) {
      await assertSucceeds(getDoc(doc(db, CAL(M))));
      await assertSucceeds(getDoc(doc(db, SH(M))));
      await assertSucceeds(getDocs(collection(db, `facilities/${FAC}/shiftMonths`)));
      await assertFails(setDoc(doc(db, CAL(M)), { days: { '03': { open: true } }, ...by(who) }, { merge: true }));
      await assertFails(setDoc(doc(db, SH(M)), { cells: { haru: { '06': { k: 'paid' } } }, ...by(who) }, { merge: true }));
      await assertFails(setDoc(doc(db, SH('2027-02')), { cells: {}, ...by(who) }));
    }
  });

  test('ほかの事業所・ログインしていない人は読めない', async () => {
    await seed();
    for (const db of [memberB(), unauth(), noMembership()]) {
      await assertFails(getDoc(doc(db, CAL(M))));
      await assertFails(getDoc(doc(db, SH(M))));
    }
  });

  test('管理者: 1 日・1 マスずつ書ける。ほかの日・マスは残る。消せない', async () => {
    await seed();
    const db = personal('boss');
    await assertSucceeds(setDoc(doc(db, CAL(M)), { days: { '03': { open: true, event: '架空の会' } }, ...by('boss') }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, SH(M)), { cells: { haru: { '06': { k: 'paid', from: '9:00' } } }, ...by('boss') }, { merge: true }));
    await assertSucceeds(setDoc(doc(db, SH(M)), { cells: { boss: { '06': { k: 'wish' } } }, ...by('boss') }, { merge: true }));
    const cal = (await getDoc(doc(db, CAL(M)))).data();
    assert.deepEqual(cal.days['02'], { open: false, event: '架空の行事' });
    assert.deepEqual(cal.days['03'], { open: true, event: '架空の会' });
    const sh = (await getDoc(doc(db, SH(M)))).data();
    assert.deepEqual(sh.cells.haru, { '05': { k: 'off' }, '06': { k: 'paid', from: '9:00' } });
    assert.deepEqual(sh.cells.boss, { '06': { k: 'wish' } });
    // 新しい月を作れる
    await assertSucceeds(setDoc(doc(db, SH('2027-02')), { cells: { haru: { '01': { k: 'off' } } }, ...by('boss') }, { merge: true }));
    // 消せない
    await assertFails(deleteDoc(doc(db, SH(M))));
    await assertFails(deleteDoc(doc(db, CAL(M))));
  });

  test('管理者でも: 記録した人の欄が無い・他人の名前・月の形でない ID・決まっていない項目は断る', async () => {
    const db = personal('boss');
    await assertFails(setDoc(doc(db, SH(M)), { cells: {} }));
    await assertFails(setDoc(doc(db, SH(M)), { cells: {}, ...by('haru') }));
    await assertFails(setDoc(doc(db, SH('2027-13')), { cells: {}, ...by('boss') }));
    await assertFails(setDoc(doc(db, SH('x')), { cells: {}, ...by('boss') }));
    await assertFails(setDoc(doc(db, SH(M)), { cells: {}, note: 'x', ...by('boss') }));
    await assertFails(setDoc(doc(db, CAL(M)), { days: 'x', ...by('boss') }));
    await assertFails(setDoc(doc(db, CAL(M)), { cells: {}, ...by('boss') }));
    await assertSucceeds(setDoc(doc(db, CAL(M)), { days: {}, ...by('boss') }));
  });
});
