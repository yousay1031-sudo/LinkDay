/**
 * 空き枠通知の Flex Message 組み立て（Day 13）
 *
 * 【postback data の設計方針】
 * LINE の postback action の `data` は **最大 300 文字**（API 仕様）。
 * 余裕を持たせるため、キー名を 1〜2 文字に切り詰めた JSON を使う。
 *   { v:1, a:'claim'|'release', s:slotId, c:linkCode }
 *
 * data はユーザー端末を経由して戻ってくる＝**改ざんされうる**前提で扱う。
 * そのため、
 *   - 応募者の身元は data ではなく **webhook の source.userId**（LINE 署名で保護）で判定する
 *   - data 内の customerId は信用しない（slotId と linkCode のみ）
 *   - linkCode は「その通知を受け取った本人か」の簡易確認にのみ使う
 * という方針にしている。data を書き換えても他人の枠は取れない。
 *
 * 仕様参照:
 *  - アクション: https://developers.line.biz/en/docs/messaging-api/actions/
 *  - Flex Message: https://developers.line.biz/en/reference/messaging-api/#flex-message
 */

/** postback data のバージョン（将来の形式変更に備える） */
export const POSTBACK_VERSION = 1;

/** LINE postback data の最大長（API 仕様） */
export const POSTBACK_DATA_MAX_LENGTH = 300;

/** 応募／キャンセルのアクション種別 */
export type SlotAction = 'claim' | 'release';

/** パース済み postback data */
export interface SlotPostbackData {
  version: number;
  action: SlotAction;
  slotId: string;
  /** 通知に同梱した短い確認コード（本人性の簡易裏付け） */
  linkCode: string;
  /**
   * 段3-0: どの児童で応募するか（きょうだいを 1 通にまとめたときのボタンだけに付く）。
   * 改ざんできる値なので、通知を受け取った保護者の児童か（notifiedList の印）を必ず確かめる。
   */
  childId?: string;
}

/**
 * postback data を組み立てる（短縮キーの JSON）
 *
 * @throws 300 文字を超える場合（slotId が異常に長いなど）
 */
export function buildPostbackData(
  action: SlotAction,
  slotId: string,
  linkCode: string,
  childId?: string
): string {
  const json = JSON.stringify({
    v: POSTBACK_VERSION,
    a: action,
    s: slotId,
    c: linkCode,
    ...(childId ? {k: childId} : {}),
  });
  if (json.length > POSTBACK_DATA_MAX_LENGTH) {
    throw new Error(
      `postback data が長すぎます（${json.length} > ${POSTBACK_DATA_MAX_LENGTH}）`
    );
  }
  return json;
}

/**
 * postback data をパースする。
 *
 * 不正・未知バージョンは null を返す（例外を投げない）。
 * webhook は常に 200 を返す必要があるため、呼び出し側で握り潰しやすくする。
 */
export function parsePostbackData(raw: unknown): SlotPostbackData | null {
  if (typeof raw !== 'string' || raw.length === 0) return null;
  if (raw.length > POSTBACK_DATA_MAX_LENGTH) return null;

  let obj: unknown;
  try {
    obj = JSON.parse(raw);
  } catch {
    return null;
  }
  if (obj === null || typeof obj !== 'object') return null;
  const o = obj as Record<string, unknown>;

  const version = typeof o.v === 'number' ? o.v : 0;
  if (version !== POSTBACK_VERSION) return null;

  const action = o.a === 'claim' || o.a === 'release' ? o.a : null;
  if (action === null) return null;

  const slotId = typeof o.s === 'string' ? o.s.trim() : '';
  if (slotId.length === 0 || slotId.length > 128) return null;
  // slotId は {YYYY-MM-DD}_{customerId} 形式。パス区切りの混入を拒否する。
  if (slotId.includes('/') || slotId.includes('..')) return null;

  const linkCode = typeof o.c === 'string' ? o.c.trim() : '';
  if (linkCode.length === 0 || linkCode.length > 32) return null;

  // 段3-0: 児童（あれば）。おかしい値は付いていないものとして扱う
  const k = typeof o.k === 'string' ? o.k.trim() : '';
  const childId =
    k.length > 0 && k.length <= 128 && !k.includes('/') && !k.includes('..')
      ? k
      : undefined;

  return childId === undefined
    ? {version, action, slotId, linkCode}
    : {version, action, slotId, linkCode, childId};
}

/**
 * 表示用に時刻を JST の「HH時MM分」へ。
 *
 * Cloud Functions のタイムゾーンは UTC のため、+9 時間して日本時間にする。
 * 日付をまたぐ場合（例: UTC 17:00 → JST 翌 2:00）も 24 で丸めて表示する。
 */
export function formatTimeJst(d: Date): string {
  const jst = new Date(d.getTime() + 9 * 60 * 60 * 1000);
  const hh = jst.getUTCHours();
  const mm = String(jst.getUTCMinutes()).padStart(2, '0');
  return `${hh}時${mm}分`;
}

/** 表示用に日付を「10月3日(金)」形式へ */
export function formatDateJa(dateKey: string): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(dateKey);
  if (!m) return dateKey;
  const y = parseInt(m[1], 10);
  const mo = parseInt(m[2], 10);
  const d = parseInt(m[3], 10);
  const probe = new Date(Date.UTC(y, mo - 1, d));
  const wd = ['日', '月', '火', '水', '木', '金', '土'][probe.getUTCDay()];
  return `${mo}月${d}日(${wd})`;
}

/** 管理者通知用の日付「10/6（火）」（全角括弧） */
export function formatDateShortJa(dateKey: string): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(dateKey);
  if (!m) return dateKey;
  const y = parseInt(m[1], 10);
  const mo = parseInt(m[2], 10);
  const d = parseInt(m[3], 10);
  const probe = new Date(Date.UTC(y, mo - 1, d));
  const wd = ['日', '月', '火', '水', '木', '金', '土'][probe.getUTCDay()];
  return `${mo}/${d}（${wd}）`;
}

/** 管理者通知用の時刻「10:23」（JST・ゼロ埋め2桁分） */
export function formatClockJst(d: Date): string {
  const jst = new Date(d.getTime() + 9 * 60 * 60 * 1000);
  const hh = jst.getUTCHours();
  const mm = String(jst.getUTCMinutes()).padStart(2, '0');
  return `${hh}:${mm}`;
}

/** 管理者へ送る「確定」通知文 */
export function buildAdminClaimedText(
  dateKey: string,
  childName: string,
  at: Date
): string {
  return (
    `【確定】${formatDateShortJa(dateKey)}${childName}さんが` +
    `空き枠に応募しました（${formatClockJst(at)}）`
  );
}

/**
 * 管理者通知に足す、予定への反映の一文（確定・取り消しのとき）。
 * 反映しなかった・できなかったときに職員が手で直せるように書く。
 */
export function scheduleNoteFor(
  kind: 'claimed' | 'released',
  schedule: string | undefined
): string | null {
  if (kind === 'claimed') {
    switch (schedule) {
      case 'added':
      case 'restored_from_cancelled':
        return '週間利用計画に「追加」として入れました。';
      case 'already_in_plan':
        return 'すでにその日の予定に入っていたため、予定は変えていません。';
      case 'no_facility':
        return '予定には自動で入っていません。週間利用計画に追加してください。';
      default:
        return null;
    }
  }
  switch (schedule) {
    case 'removed':
      return '予定から外しました。';
    case 'kept_checked_in':
      return '入室の記録があるため、予定からは外していません。出席管理で確かめてください。';
    case 'no_facility':
      return '予定は自動では変わりません。週間利用計画を確かめてください。';
    default:
      return null;
  }
}

/** 管理者へ送る「キャンセル」通知文 */
export function buildAdminReleasedText(
  dateKey: string,
  childName: string,
  at: Date
): string {
  return (
    `【キャンセル】${formatDateShortJa(dateKey)}${childName}さんが` +
    `空き枠への応募を取り消しました（${formatClockJst(at)}）`
  );
}

/**
 * 応募ボタン付き Flex Message を組み立てる。
 *
 * body は既存の通知文面をそのまま載せ、footer にボタンを 1 つだけ足す。
 * （既存の文面生成ロジックには手を入れない方針）
 */
export function buildVacancyFlexMessage(params: {
  dateKey: string;
  message: string;
  slotId: string;
  linkCode: string;
  /** 受付期限（表示用） */
  expiresAt: Date;
  /**
   * 段3-0: 同じ保護者のきょうだいをまとめて送るときの児童（2 人以上のときだけ、児童ごとのボタンにする）。
   * 1 人・未指定なら今までどおりボタンは 1 つ（児童を付けない）。
   */
  children?: Array<{customerId: string; name: string}>;
}): unknown {
  const {dateKey, message, slotId, linkCode, expiresAt} = params;
  const kids = params.children ?? [];
  const buttons =
    kids.length >= 2
      ? kids.map((k) => ({
          type: 'button',
          action: {
            type: 'postback',
            label: childButtonLabel(k.name),
            data: buildPostbackData('claim', slotId, linkCode, k.customerId),
            displayText: `${k.name}さんで応募します`,
          },
          style: 'primary',
          color: '#FF6B35',
        }))
      : [
          {
            type: 'button',
            action: {
              type: 'postback',
              label: '【応募する】先着1名',
              data: buildPostbackData('claim', slotId, linkCode),
              displayText: '応募します',
            },
            style: 'primary',
            color: '#FF6B35',
          },
        ];

  const deadline = formatTimeJst(expiresAt);

  return {
    type: 'flex',
    altText: `【空き枠のお知らせ】${formatDateJa(dateKey)}`,
    contents: {
      type: 'bubble',
      body: {
        type: 'box',
        layout: 'vertical',
        spacing: 'md',
        contents: [
          {
            type: 'text',
            text: '空き枠のお知らせ',
            weight: 'bold',
            size: 'lg',
            color: '#FF6B35',
          },
          {
            type: 'text',
            text: formatDateJa(dateKey),
            size: 'sm',
            color: '#666666',
          },
          {
            type: 'separator',
            margin: 'md',
          },
          {
            type: 'text',
            text: message,
            wrap: true,
            size: 'sm',
            margin: 'md',
          },
          {
            type: 'text',
            text: `先着1名です。${deadline}までにお申し込みください。`,
            wrap: true,
            size: 'xs',
            color: '#999999',
            margin: 'md',
          },
        ],
      },
      footer: {
        type: 'box',
        layout: 'vertical',
        spacing: 'sm',
        contents: buttons,
      },
    },
  };
}

/** LINE のボタンの文字は 20 文字まで */
export const BUTTON_LABEL_MAX = 20;

/** 児童ごとの応募ボタンの文字（20 文字に収める） */
export function childButtonLabel(name: string): string {
  const tail = 'さんで応募';
  const room = BUTTON_LABEL_MAX - tail.length;
  const n = name.trim().length > 0 ? name.trim() : 'お子さま';
  return `${n.length > room ? n.slice(0, room - 1) + '…' : n}${tail}`;
}

/**
 * 応募確定後に送る「キャンセルできます」案内（Flex）
 *
 * 確定した保護者にだけ送る。キャンセルボタンを 1 つ持つ。
 */
export function buildClaimedFlexMessage(params: {
  dateKey: string;
  slotId: string;
  linkCode: string;
}): unknown {
  const {dateKey, slotId, linkCode} = params;
  return {
    type: 'flex',
    altText: `【確定】${formatDateJa(dateKey)}のご利用が確定しました`,
    contents: {
      type: 'bubble',
      body: {
        type: 'box',
        layout: 'vertical',
        spacing: 'md',
        contents: [
          {
            type: 'text',
            text: 'ご利用が確定しました',
            weight: 'bold',
            size: 'lg',
            color: '#2E7D32',
          },
          {
            type: 'text',
            text: formatDateJa(dateKey),
            size: 'sm',
            color: '#666666',
          },
          {
            type: 'separator',
            margin: 'md',
          },
          {
            type: 'text',
            text:
              'この日のご利用が確定しました。\n' +
              '送迎の時間などは施設からご連絡します。\n\n' +
              'ご都合が変わった場合は、下のボタンから取り消してください。',
            wrap: true,
            size: 'sm',
            margin: 'md',
          },
        ],
      },
      footer: {
        type: 'box',
        layout: 'vertical',
        contents: [
          {
            type: 'button',
            action: {
              type: 'postback',
              label: 'キャンセルする',
              data: buildPostbackData('release', slotId, linkCode),
              displayText: 'キャンセルします',
            },
            style: 'secondary',
          },
        ],
      },
    },
  };
}
