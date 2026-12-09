/**
 * lineUnlink — 職員が児童と保護者の LINE のつながりを外す（Callable。段3-0。2026-12-09）
 *
 * つながり（facilities/{f}/lineContacts）はアプリから書けないため、Functions で外す。
 *  - ログインと、有効な事業所の所属が必要（sendVacancyNotice と同じ）
 *  - 事業所は所属から決める（入力の値は使わない）
 *  - contactId を指定すればその保護者だけ、無ければその児童の保護者を全員外す
 * 古い形の連携（最上位の line_linkage・顧客の文書の lineUserId）は、今までどおりアプリが消す。
 */
import {HttpsError, type CallableRequest} from 'firebase-functions/v2/https';
import * as logger from 'firebase-functions/logger';
import type {Firestore} from 'firebase-admin/firestore';

import {getValidMembership} from './account/membership';
import {isContactId, unlinkChild} from './line/contacts';
import {writeLineLog} from './line/usage';

export interface LineUnlinkOutput {
  removed: number;
  remaining: number;
}

export async function handleLineUnlink(
  req: CallableRequest<unknown>,
  db: Firestore,
  now: Date = new Date()
): Promise<LineUnlinkOutput> {
  if (!req.auth || !req.auth.uid) {
    throw new HttpsError('unauthenticated', 'ログインが必要です。再度サインインしてください。');
  }
  const d = (req.data ?? {}) as Record<string, unknown>;
  const customerId = typeof d.customerId === 'string' ? d.customerId.trim() : '';
  if (customerId.length === 0 || customerId.length > 128 || customerId.includes('/')) {
    throw new HttpsError('invalid-argument', 'customerId が不正です。');
  }
  const contactId = d.contactId === undefined || d.contactId === null ? undefined : d.contactId;
  if (contactId !== undefined && !isContactId(contactId)) {
    throw new HttpsError('invalid-argument', 'contactId が不正です。');
  }
  const membership = await getValidMembership(db, req.auth.uid);
  if (!membership) {
    throw new HttpsError('permission-denied', 'このアカウントは事業所に登録されていません。');
  }
  const facilityId = membership.facilityId;
  const r = await unlinkChild(db, {facilityId, customerId, contactId, now});
  await writeLineLog(db, facilityId, {
    direction: 'system',
    kind: 'unlink',
    customerIds: [customerId],
    contactId: contactId ?? null,
    status: `removed:${r.removed}`,
    at: now,
  });
  logger.info('[lineUnlink] done', {customerId, removed: r.removed, remaining: r.remaining});
  return r;
}
