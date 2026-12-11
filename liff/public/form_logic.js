/*
 * 週の入力ページの中身の決まり（段3-A。2026-12-10）。画面（app.js）と分けて、node のテストで確かめる。
 *  - 日ごとの状態: use（true 使う / false 使わない / null まだ選んでいない）と、時間割の入れ方
 *    mode（'type' 下校の型 / 'time' 時刻 / 'none' わからない）
 *  - 「先週と同じ」: 先週の内容を一度に入れる
 *  - 送る前の確かめと、送る形（Function の parseDays と同じ決まり）
 *  - お迎えの時刻は「時」と「分」を一覧から選ぶ（時は 11〜18 時、分は 5 分きざみ。2026-12-11）。
 *    選んでいる途中（時だけ・分だけ）は "15:" / ":30" の形で持ち、送る前の確かめで止める。
 *    すでに保存されている 5 分きざみでない時刻・範囲の外の時刻は、一覧に足して、そのまま残す
 * 名前などは画面で textContent として出す（HTML として読まない）。
 */
(function (root, factory) {
  const m = factory();
  if (typeof module === 'object' && module.exports) module.exports = m;
  else root.WeeklyForm = m;
})(typeof self !== 'undefined' ? self : this, function () {
  'use strict';

  const TIME_RE = /^([01]?\d|2[0-3]):([0-5]\d)$/;
  const normTime = (v) => {
    if (typeof v !== 'string') return null;
    const m = TIME_RE.exec(v.trim());
    return m ? `${m[1].padStart(2, '0')}:${m[2]}` : null;
  };

  /** 時の一覧（お迎えのありうる範囲）と、分の一覧（5 分きざみ） */
  const HOURS = [11, 12, 13, 14, 15, 16, 17, 18].map((h) => String(h).padStart(2, '0'));
  const MINUTES = Array.from({length: 12}, (_, i) => String(i * 5).padStart(2, '0'));
  const PART_RE = /^(\d{1,2})?:(\d{2})?$/;

  /** 時刻（途中のものを含む）を時と分に分ける。分からなければ空 */
  function splitTime(v) {
    const full = normTime(v);
    if (full) return {h: full.slice(0, 2), m: full.slice(3)};
    const m = typeof v === 'string' ? PART_RE.exec(v.trim()) : null;
    if (!m) return {h: '', m: ''};
    const h = m[1] !== undefined && Number(m[1]) <= 23 ? m[1].padStart(2, '0') : '';
    const mm = m[2] !== undefined && Number(m[2]) <= 59 ? m[2] : '';
    return {h, m: mm};
  }

  /** 時と分から時刻を作る（どちらかが空なら途中の形） */
  function joinTime(h, m) {
    if (!h && !m) return null;
    return `${h || ''}:${m || ''}`;
  }

  /** 一覧に今の値が無ければ足す（5 分きざみでない・範囲の外の、保存されている時刻を壊さない） */
  function withCurrent(list, cur) {
    if (!cur || list.includes(cur)) return list.slice();
    return list.concat([cur]).sort();
  }
  const hourOptions = (time) => withCurrent(HOURS, splitTime(time).h);
  const minuteOptions = (time) => withCurrent(MINUTES, splitTime(time).m);

  function dayFrom(src, date, types) {
    if (!src || typeof src.use !== 'boolean') {
      return {date, use: null, mode: 'none', typeId: null, time: null};
    }
    if (!src.use) return {date, use: false, mode: 'none', typeId: null, time: null};
    if (src.typeId && types.some((t) => t.id === src.typeId)) {
      return {date, use: true, mode: 'type', typeId: src.typeId, time: null};
    }
    const t = normTime(src.time);
    if (t) return {date, use: true, mode: 'time', typeId: null, time: t};
    return {date, use: true, mode: 'none', typeId: null, time: null};
  }

  /** 読み込んだ内容から最初の状態（出したものがあればそれ。無ければ未選択） */
  function initialState(load) {
    return {
      children: load.children.map((c) => ({
        customerId: c.customerId,
        days: load.week.days.map((d) => {
          const src = Array.isArray(c.days) ? c.days.find((x) => x && x.date === d.date) : null;
          return dayFrom(src, d.date, c.types || []);
        }),
      })),
    };
  }

  /** 「先週と同じ」（customerId を渡せばその児童だけ） */
  function applyLastWeek(state, load, customerId) {
    return {
      children: state.children.map((s) => {
        if (customerId && s.customerId !== customerId) return s;
        const c = load.children.find((x) => x.customerId === s.customerId);
        if (!c || !Array.isArray(c.lastWeek)) return s;
        return {
          customerId: s.customerId,
          days: s.days.map((d) => dayFrom(c.lastWeek.find((x) => x && x.date === d.date), d.date, c.types || [])),
        };
      }),
    };
  }

  /** 1 日を変える（patch: use / mode / typeId / time） */
  function setDay(state, customerId, date, patch) {
    return {
      children: state.children.map((s) =>
        s.customerId !== customerId
          ? s
          : {
              customerId: s.customerId,
              days: s.days.map((d) => {
                if (d.date !== date) return d;
                const n = Object.assign({}, d, patch);
                if (n.use !== true) return {date, use: n.use, mode: 'none', typeId: null, time: null};
                if (n.mode !== 'type') n.typeId = null;
                if (n.mode !== 'time') n.time = null;
                return n;
              }),
            }
      ),
    };
  }

  /** 送る前の確かめ（直すところの一覧。空なら送れる） */
  function validate(state, load) {
    const errors = [];
    for (const s of state.children) {
      const c = load.children.find((x) => x.customerId === s.customerId);
      const name = c ? c.name : '';
      const label = (date) => {
        const d = load.week.days.find((x) => x.date === date);
        return d ? d.label : date;
      };
      for (const d of s.days) {
        if (d.use === null) errors.push(`${name}さん ${label(d.date)}: 使う・使わないを選んでください`);
        else if (d.use && d.mode === 'type' && !d.typeId)
          errors.push(`${name}さん ${label(d.date)}: 時間割を選んでください`);
        else if (d.use && d.mode === 'time' && !normTime(d.time || ''))
          errors.push(`${name}さん ${label(d.date)}: お迎えの時刻（時と分）を選んでください`);
      }
    }
    return errors;
  }

  /** Function に送る形 */
  function toPayload(state, load, facilityId, idToken) {
    return {
      action: 'submit',
      idToken,
      f: facilityId,
      w: load.week.weekKey,
      children: state.children.map((s) => ({
        customerId: s.customerId,
        days: s.days.map((d) =>
          d.use
            ? {
                date: d.date,
                use: true,
                typeId: d.mode === 'type' ? d.typeId : null,
                time: d.mode === 'time' ? normTime(d.time || '') : null,
              }
            : {date: d.date, use: false}
        ),
      })),
    };
  }

  /** 見直しの表の 1 日の文 */
  function describeDay(d, types) {
    if (d.use === null) return '未選択';
    if (!d.use) return '使わない';
    if (d.mode === 'type') {
      const t = (types || []).find((x) => x.id === d.typeId);
      return t ? `使う・${t.name}${t.dismissal ? `（下校 ${t.dismissal}）` : ''}` : '使う';
    }
    if (d.mode === 'time') return `使う・お迎え ${normTime(d.time || '') || ''}`;
    return '使う（時間割は施設にお任せ）';
  }

  /** 見直しの表（児童ごとに、日の文） */
  function summary(state, load) {
    return state.children.map((s) => {
      const c = load.children.find((x) => x.customerId === s.customerId) || {name: '', types: []};
      return {
        name: c.name,
        rows: s.days.map((d) => {
          const day = load.week.days.find((x) => x.date === d.date);
          return {label: day ? day.label : d.date, text: describeDay(d, c.types)};
        }),
      };
    });
  }

  /** 下校の型の選択肢の文 */
  const typeLabel = (t) => (t.dismissal ? `${t.name}（下校 ${t.dismissal}）` : t.name);

  return {
    initialState,
    applyLastWeek,
    setDay,
    validate,
    toPayload,
    summary,
    describeDay,
    typeLabel,
    normTime,
    splitTime,
    joinTime,
    hourOptions,
    minuteOptions,
    HOURS,
    MINUTES,
  };
});
