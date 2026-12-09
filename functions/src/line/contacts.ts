/**
 * 保護者ごとの LINE のつながり（段3-0。2026-12-09）
 *
 *  - facilities/{f}/lineContacts/{連絡先}: 保護者 1 人に 1 文書。文書の名前は LINE の ID の伏せた印
 *    （hashLineUserId。チャネルシークレットを鍵にした HMAC で、元の ID には戻せない）。
 *    生の LINE の ID はこの文書にだけ置く（アプリからは読めない。firestore.rules）。
 *    childIds にその保護者がつながっている児童を持つ（きょうだいは 1 文書に並ぶ）。
 *  - facilities/{f}/lineLinkStatus/{児童}: アプリが読む「連携しているか」。保護者が 2 人なら contacts が 2 件。
 *
 * 今の最上位の line_linkage（児童 1 人に LINE 1 つ）は、古い形の連携として読むだけにする
 * （送り先の予備。[resolveRecipients]）。新しい連携では書かない。
 */
import type {Firestore, Transaction} from 'firebase-admin/firestore';

import {COLLECTIONS, FACILITY_LINE_COLLECTIONS, facilityCol} from '../config';

const LINE_USER_ID_RE = /^U[0-9a-f]{32}$/i;
export const isLineUserId = (v: unknown): v is string =>
  typeof v === 'string' && LINE_USER_ID_RE.test(v.trim());

/** 連絡先の印（hashLineUserId と同じ形: 16 進 32 文字） */
const CONTACT_ID_RE = /^[0-9a-f]{32}$/;
export const isContactId = (v: unknown): v is string =>
  typeof v === 'string' && CONTACT_ID_RE.test(v);

const contactsCol = (f: string) =>
  facilityCol(f, FACILITY_LINE_COLLECTIONS.lineContacts);
const statusCol = (f: string) =>
  facilityCol(f, FACILITY_LINE_COLLECTIONS.lineLinkStatus);

/** lineLinkStatus の contacts の 1 件 */
export interface LinkStatusContact {
  contactId: string;
  linkedAt: Date;
  blocked: boolean;
}

function strList(v: unknown): string[] {
  return Array.isArray(v)
    ? v.filter((x): x is string => typeof x === 'string' && x.length > 0)
    : [];
}

function toDate(v: unknown): Date | null {
  if (v instanceof Date) return v;
  if (v !== null && typeof v === 'object' && 'toDate' in v) {
    const f = (v as {toDate: () => Date}).toDate;
    if (typeof f === 'function') return f.call(v);
  }
  return null;
}

export function readStatusContacts(v: unknown): LinkStatusContact[] {
  if (!Array.isArray(v)) return [];
  const out: LinkStatusContact[] = [];
  for (const x of v) {
    if (x === null || typeof x !== 'object') continue;
    const o = x as Record<string, unknown>;
    if (!isContactId(o.contactId)) continue;
    out.push({
      contactId: o.contactId,
      linkedAt: toDate(o.linkedAt) ?? new Date(0),
      blocked: o.blocked === true,
    });
  }
  return out;
}

function statusDoc(customerId: string, contacts: LinkStatusContact[], now: Date) {
  return {
    customerId,
    linked: contacts.some((c) => !c.blocked),
    contactCount: contacts.length,
    contacts: contacts.map((c) => ({
      contactId: c.contactId,
      linkedAt: c.linkedAt,
      blocked: c.blocked,
    })),
    updatedAt: now,
  };
}

/** 連携の結果 */
export interface LinkResult {
  /** この連絡先に児童を新しく足した（既に足してあれば false） */
  added: boolean;
  /** この連絡先がつながっている児童の数 */
  childCount: number;
  /** この児童につながっている保護者の数 */
  contactCount: number;
}

/**
 * 児童と保護者をつなぐ（同じ保護者の 2 人目の児童は一覧に足す。2 人目の保護者は別の文書）。
 * 1 つの transaction で、連絡先と児童の連携状況を一緒に書く。
 */
export async function linkChild(
  db: Firestore,
  p: {
    facilityId: string;
    customerId: string;
    lineUserId: string;
    contactId: string;
    now: Date;
  }
): Promise<LinkResult> {
  const cRef = db.collection(contactsCol(p.facilityId)).doc(p.contactId);
  const sRef = db.collection(statusCol(p.facilityId)).doc(p.customerId);
  return db.runTransaction(async (tx: Transaction) => {
    const c = await tx.get(cRef);
    const s = await tx.get(sRef);
    const cd = (c.exists ? c.data() : {}) as Record<string, unknown>;
    const children = strList(cd.childIds);
    const added = !children.includes(p.customerId);
    if (added) children.push(p.customerId);
    tx.set(cRef, {
      contactId: p.contactId,
      lineUserId: p.lineUserId,
      childIds: children,
      linkedAt: toDate(cd.linkedAt) ?? p.now,
      updatedAt: p.now,
      blocked: false,
    });
    const contacts = readStatusContacts(
      (s.exists ? (s.data() as Record<string, unknown>) : {}).contacts
    );
    const i = contacts.findIndex((x) => x.contactId === p.contactId);
    if (i < 0) {
      contacts.push({contactId: p.contactId, linkedAt: p.now, blocked: false});
    } else {
      contacts[i] = {...contacts[i], blocked: false};
    }
    tx.set(sRef, statusDoc(p.customerId, contacts, p.now));
    return {added, childCount: children.length, contactCount: contacts.length};
  });
}

/**
 * 児童と保護者のつながりを外す。contactId が無ければ、その児童の保護者を全員外す。
 * 児童が 1 人も残らない連絡先は消す（生の LINE の ID を残さない）。
 *
 * @returns 外した保護者の数と、残った保護者の数
 */
export async function unlinkChild(
  db: Firestore,
  p: {facilityId: string; customerId: string; contactId?: string; now: Date}
): Promise<{removed: number; remaining: number}> {
  const sRef = db.collection(statusCol(p.facilityId)).doc(p.customerId);
  return db.runTransaction(async (tx: Transaction) => {
    const s = await tx.get(sRef);
    const contacts = readStatusContacts(
      (s.exists ? (s.data() as Record<string, unknown>) : {}).contacts
    );
    const targets = contacts.filter(
      (c) => p.contactId === undefined || c.contactId === p.contactId
    );
    // 読み取りを先に済ませる
    const reads = [];
    for (const t of targets) {
      const ref = db.collection(contactsCol(p.facilityId)).doc(t.contactId);
      reads.push({ref, snap: await tx.get(ref)});
    }
    for (const {ref, snap} of reads) {
      if (!snap.exists) continue;
      const d = snap.data() as Record<string, unknown>;
      const children = strList(d.childIds).filter((x) => x !== p.customerId);
      if (children.length === 0) tx.delete(ref);
      else tx.set(ref, {...d, childIds: children, updatedAt: p.now});
    }
    const left = contacts.filter((c) => !targets.includes(c));
    if (s.exists || left.length > 0) {
      tx.set(sRef, statusDoc(p.customerId, left, p.now));
    }
    return {removed: targets.length, remaining: left.length};
  });
}

/**
 * 保護者がブロックした（unfollow）・ブロックを解いた（follow）ことを書く。
 * 連絡先が無い事業所では何もしない。
 *
 * @returns 連絡先があったか
 */
export async function setContactBlocked(
  db: Firestore,
  p: {facilityId: string; contactId: string; blocked: boolean; now: Date}
): Promise<boolean> {
  const cRef = db.collection(contactsCol(p.facilityId)).doc(p.contactId);
  return db.runTransaction(async (tx: Transaction) => {
    const c = await tx.get(cRef);
    if (!c.exists) return false;
    const d = c.data() as Record<string, unknown>;
    const children = strList(d.childIds);
    const statuses = [];
    for (const id of children) {
      const ref = db.collection(statusCol(p.facilityId)).doc(id);
      statuses.push({id, ref, snap: await tx.get(ref)});
    }
    tx.set(cRef, {
      ...d,
      blocked: p.blocked,
      updatedAt: p.now,
      ...(p.blocked ? {blockedAt: p.now} : {}),
    });
    for (const {id, ref, snap} of statuses) {
      const contacts = readStatusContacts(
        (snap.exists ? (snap.data() as Record<string, unknown>) : {}).contacts
      ).map((x) =>
        x.contactId === p.contactId ? {...x, blocked: p.blocked} : x
      );
      tx.set(ref, statusDoc(id, contacts, p.now));
    }
    return true;
  });
}

/**
 * 事業所の一覧（文書の名前）。事業所の文書そのものが無く、下の保存先だけがある事業所も含める
 * （listDocuments は中身の無い文書も返す）。
 */
export async function listFacilityIds(db: Firestore): Promise<string[]> {
  const refs = await db.collection('facilities').listDocuments();
  return refs.map((r) => r.id);
}

/**
 * 事業所の書かれていない古い連携コード（再読み込みしていないアプリが発行したもの）のために、
 * 児童がどの事業所にいるかを探す。1 つの事業所にだけいるときだけ、その事業所を返す。
 */
export async function findFacilityOfCustomer(
  db: Firestore,
  customerId: string
): Promise<string | null> {
  const hits: string[] = [];
  for (const f of await listFacilityIds(db)) {
    const s = await db.collection(facilityCol(f, 'customers')).doc(customerId).get();
    if (s.exists) hits.push(f);
  }
  return hits.length === 1 ? hits[0] : null;
}

/** 送り先 1 件（保護者 1 人。きょうだいは customerIds に並ぶ） */
export interface RecipientGroup {
  /** 連絡先の印（古い形の連携で、印を作れなかったときは null） */
  contactId: string | null;
  lineUserId: string;
  customerIds: string[];
  /** 古い形の連携（最上位の line_linkage か、顧客の文書の lineUserId）から引いた */
  legacy: boolean;
}

export interface ResolveResult {
  groups: RecipientGroup[];
  /** 連携していない児童（ブロックだけの児童も含む） */
  notLinked: string[];
  /** この事業所の在籍中の児童ではない */
  notEnrolled: string[];
  /** 児童の名前（顧客の文書から。送る文面・記録に使う） */
  names: Record<string, string>;
}

/**
 * 児童の一覧から送り先を引く（アプリから渡された LINE の ID は使わない）。
 *  1. その事業所の在籍中の児童か（顧客の文書）
 *  2. 新しいつながり（lineLinkStatus → lineContacts。ブロック中の保護者は除く）
 *  3. 無ければ古い形の連携（line_linkage/{児童} → 顧客の文書の lineUserId）
 * 同じ LINE の保護者はまとめて 1 件にする。
 *
 * @param hash 古い形の連携に印を付けるための関数（無ければ印は null）
 */
export async function resolveRecipients(
  db: Firestore,
  facilityId: string,
  customerIds: string[],
  hash?: (lineUserId: string) => string
): Promise<ResolveResult> {
  const groups = new Map<string, RecipientGroup>();
  const notLinked: string[] = [];
  const notEnrolled: string[] = [];
  const names: Record<string, string> = {};
  const add = (
    lineUserId: string,
    contactId: string | null,
    customerId: string,
    legacy: boolean
  ) => {
    const key = lineUserId.trim();
    const g = groups.get(key) ?? {contactId, lineUserId: key, customerIds: [], legacy};
    if (!g.customerIds.includes(customerId)) g.customerIds.push(customerId);
    if (g.contactId === null) g.contactId = contactId;
    g.legacy = g.legacy && legacy;
    groups.set(key, g);
  };

  for (const customerId of customerIds) {
    const cs = await db
      .collection(facilityCol(facilityId, 'customers'))
      .doc(customerId)
      .get();
    const cd = (cs.exists ? cs.data() : null) as Record<string, unknown> | null;
    if (cd === null || cd.isActive === false) {
      notEnrolled.push(customerId);
      continue;
    }
    if (typeof cd.name === 'string') names[customerId] = cd.name;

    let found = false;
    const st = await db.collection(statusCol(facilityId)).doc(customerId).get();
    const contacts = readStatusContacts(
      (st.exists ? (st.data() as Record<string, unknown>) : {}).contacts
    );
    for (const c of contacts) {
      if (c.blocked) continue;
      const snap = await db.collection(contactsCol(facilityId)).doc(c.contactId).get();
      if (!snap.exists) continue;
      const d = snap.data() as Record<string, unknown>;
      if (d.blocked === true || !isLineUserId(d.lineUserId)) continue;
      if (!strList(d.childIds).includes(customerId)) continue;
      add(d.lineUserId, c.contactId, customerId, false);
      found = true;
    }
    if (!found && contacts.length === 0) {
      // 古い形の連携（新しいつながりが 1 件も無い児童だけ）
      const legacy = await db.collection(COLLECTIONS.lineLinkage).doc(customerId).get();
      const ld = (legacy.exists ? legacy.data() : {}) as Record<string, unknown>;
      const id = isLineUserId(ld.lineUserId)
        ? ld.lineUserId
        : isLineUserId(cd.lineUserId)
          ? cd.lineUserId
          : null;
      if (id !== null) {
        add(id, hash ? hash(id.trim()) : null, customerId, true);
        found = true;
      }
    }
    if (!found) notLinked.push(customerId);
  }
  return {groups: [...groups.values()], notLinked, notEnrolled, names};
}

/**
 * 連絡先の印から、生の LINE の ID を引く（事業所の連絡先 → 無ければ古い形の連携を、印が合うときだけ）。
 * 空き枠の「埋まりました」の知らせなど、Functions の中で送り先を引き直すときに使う。
 */
export async function lineUserIdForContact(
  db: Firestore,
  p: {
    facilityId: string | null;
    contactId: string;
    customerId: string;
    hash: (lineUserId: string) => string;
  }
): Promise<string | null> {
  if (p.facilityId !== null && isContactId(p.contactId)) {
    const s = await db.collection(contactsCol(p.facilityId)).doc(p.contactId).get();
    if (s.exists) {
      const d = s.data() as Record<string, unknown>;
      if (d.blocked !== true && isLineUserId(d.lineUserId)) return d.lineUserId;
    }
  }
  const legacy = await db.collection(COLLECTIONS.lineLinkage).doc(p.customerId).get();
  const ld = (legacy.exists ? legacy.data() : {}) as Record<string, unknown>;
  if (isLineUserId(ld.lineUserId) && p.hash(ld.lineUserId) === p.contactId) {
    return ld.lineUserId;
  }
  if (p.facilityId !== null) {
    const c = await db
      .collection(facilityCol(p.facilityId, 'customers'))
      .doc(p.customerId)
      .get();
    const cd = (c.exists ? c.data() : {}) as Record<string, unknown>;
    if (isLineUserId(cd.lineUserId) && p.hash(cd.lineUserId) === p.contactId) {
      return cd.lineUserId;
    }
  }
  return null;
}

/** 事業所の連絡先がある（その保護者がこの事業所につながっている）か。あれば児童の一覧 */
export async function contactChildren(
  db: Firestore,
  facilityId: string,
  contactId: string
): Promise<string[] | null> {
  const s = await db.collection(contactsCol(facilityId)).doc(contactId).get();
  if (!s.exists) return null;
  return strList((s.data() as Record<string, unknown>).childIds);
}
