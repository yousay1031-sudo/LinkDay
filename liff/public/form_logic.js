/*
 * 週の入力ページの中身の決まり（段3-A。2026-12-10）。画面（app.js）と分けて、node のテストで確かめる。
 *  - 日ごとの状態: use（true 使う / false 使わない / null まだ選んでいない）と、時間割の入れ方
 *    mode（'type' 下校の型 / 'time' 時刻 / 'none' わからない）
 *  - 「先週と同じ」: 先週の内容を一度に入れる
 *  - 送る前の確かめと、送る形（Function の parseDays と同じ決まり）
 *  - お迎えの時刻は「時」と「分」を一覧から選ぶ（時は 11〜18 時、分は 5 分きざみ。2026-12-11）。
 *    選んでいる途中（時だけ・分だけ）は "15:" / ":30" の形で持ち、送る前の確かめで止める。
 *    すでに保存されている 5 分きざみでない時刻・範囲の外の時刻は、一覧に足して、そのまま残す
 *  - お迎え場所（2026-12-13）: 使う日ごとに、登録してある場所（番号と呼び名だけ。住所は持たない）か
 *    「お迎えなし」を選ぶ。最初は、その児童の「ふだんのお迎え先」。選ぶ欄を出すのは、場所が 2 つ以上か、
 *    ふだんがお迎えなしの児童だけ（それ以外は呼び名だけを見せ、送らない＝施設の予定のまま）。
 *    読み込んだ内容に場所が無い（古い Function）ときは、今までどおり場所を持たず、送らない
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

  // ── お迎え場所 ──

  const NONE = 'none';
  const NONE_LABEL = 'お迎えなし（自分で来ます）';

  /** 児童の場所（[{index, label}]）。読み込んだ内容に無ければ空 */
  function placesOf(c) {
    if (!c || !Array.isArray(c.places)) return [];
    return c.places.filter(
      (p) => p && Number.isInteger(p.index) && p.index >= 0 && typeof p.label === 'string'
    );
  }

  /** 選べる値か（登録のある場所の番号か、お迎えなし） */
  function validPlace(c, v) {
    return v === NONE || (Number.isInteger(v) && placesOf(c).some((p) => p.index === v));
  }

  /** ふだんのお迎え先（お迎えなし・場所の番号。決まっていなければ最初の場所。場所も無ければ null） */
  function usualPlace(c) {
    if (!c) return null;
    if (c.usual === NONE) return NONE;
    const ps = placesOf(c);
    if (Number.isInteger(c.usual) && ps.some((p) => p.index === c.usual)) return c.usual;
    return ps.length > 0 ? ps[0].index : null;
  }

  /** 選ぶ欄を出すか（場所が 2 つ以上か、ふだんがお迎えなしで場所が 1 つ以上） */
  function choosable(c) {
    const n = placesOf(c).length;
    return n >= 2 || (n >= 1 && usualPlace(c) === NONE);
  }

  /** 選べる値の一覧（[{value, label, usual}]。場所の順、最後にお迎えなし） */
  function placeOptions(c) {
    const u = usualPlace(c);
    return placesOf(c)
      .map((p) => ({value: p.index, label: p.label, usual: p.index === u}))
      .concat([{value: NONE, label: NONE_LABEL, usual: u === NONE}]);
  }

  /** 値の呼び名 */
  function placeLabel(c, v) {
    if (v === NONE) return NONE_LABEL;
    const p = placesOf(c).find((x) => x.index === v);
    return p ? p.label : '';
  }

  /** 選ぶ欄を出さない児童に見せる呼び名（場所が 1 つ → その呼び名。場所が無くお迎えなし → お迎えなし） */
  function fixedPlaceLabel(c) {
    if (choosable(c)) return null;
    const u = usualPlace(c);
    return u === null ? null : placeLabel(c, u);
  }

  function dayFrom(src, date, types, c) {
    const d = dayBase(src, date, types);
    // 場所は選ぶ欄を出す児童だけが持つ（出したもの・先週の申請の場所。無ければふだん）
    if (choosable(c)) d.pickup = src && validPlace(c, src.pickup) ? src.pickup : usualPlace(c);
    return d;
  }

  function dayBase(src, date, types) {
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
          return dayFrom(src, d.date, c.types || [], c);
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
          days: s.days.map((d) =>
            dayFrom(c.lastWeek.find((x) => x && x.date === d.date), d.date, c.types || [], c)
          ),
        };
      }),
    };
  }

  /** 1 日を変える（patch: use / mode / typeId / time / pickup）。場所は使わない日にしても覚えておく */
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
                if (n.use !== true) {
                  const off = {date, use: n.use, mode: 'none', typeId: null, time: null};
                  if ('pickup' in n) off.pickup = n.pickup;
                  return off;
                }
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
        else if (d.use && choosable(c) && !validPlace(c, d.pickup))
          errors.push(`${name}さん ${label(d.date)}: お迎え場所を選んでください`);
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
      children: state.children.map((s) => {
        const c = load.children.find((x) => x.customerId === s.customerId);
        // お迎え場所は、選ぶ欄を出した児童だけ送る（ほかは送らない＝施設の予定のまま）
        const pick = choosable(c);
        return {
          customerId: s.customerId,
          days: s.days.map((d) => {
            if (!d.use) return {date: d.date, use: false};
            const o = {
              date: d.date,
              use: true,
              typeId: d.mode === 'type' ? d.typeId : null,
              time: d.mode === 'time' ? normTime(d.time || '') : null,
            };
            if (pick && validPlace(c, d.pickup)) o.pickup = d.pickup;
            return o;
          }),
        };
      }),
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

  /** 見直しの表（児童ごとに、日の文。使う日はお迎え場所 place と、ふだんと違うか differs も） */
  function summary(state, load) {
    return state.children.map((s) => {
      const c = load.children.find((x) => x.customerId === s.customerId) || {name: '', types: []};
      const fixed = fixedPlaceLabel(c);
      const usual = usualPlace(c);
      return {
        name: c.name,
        rows: s.days.map((d) => {
          const day = load.week.days.find((x) => x.date === d.date);
          const row = {label: day ? day.label : d.date, text: describeDay(d, c.types)};
          if (d.use === true) {
            if (choosable(c) && validPlace(c, d.pickup)) {
              row.place = placeLabel(c, d.pickup);
              row.differs = d.pickup !== usual;
            } else if (fixed) {
              row.place = fixed;
              row.differs = false;
            }
          }
          return row;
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
    placesOf,
    usualPlace,
    choosable,
    placeOptions,
    placeLabel,
    fixedPlaceLabel,
    validPlace,
    NONE,
    NONE_LABEL,
    normTime,
    splitTime,
    joinTime,
    hourOptions,
    minuteOptions,
    HOURS,
    MINUTES,
  };
});
