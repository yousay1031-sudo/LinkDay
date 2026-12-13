/*
 * 週の入力ページ（段3-A。2026-12-10）。LINE の中で開く（LIFF）。
 *  1. /api/weeklyForm に設定を聞く（LIFF の ID が無ければ「準備中」で止まる）
 *  2. LIFF を始めて ID トークンを取り、Function に送る（本人の確かめは Function が LINE の側で行う）
 *  3. 自分の児童だけが返ってくるので、日ごとに入れて、見直して、送る
 * 名前などはすべて textContent で出す。
 */
(function () {
  'use strict';
  const F = window.WeeklyForm;
  const $ = (id) => document.getElementById(id);
  const API = '/api/weeklyForm';

  let load = null;
  let state = null;
  let idToken = null;
  let facilityId = null;

  function el(tag, attrs, children) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (k === 'class') e.className = v;
      else if (k === 'text') e.textContent = v;
      else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
      else e.setAttribute(k, v);
    }
    for (const c of children || []) if (c) e.appendChild(c);
    return e;
  }

  function show(view) {
    for (const v of ['loading', 'fatal', 'form', 'review', 'done']) $(v).hidden = v !== view;
    window.scrollTo(0, 0);
  }

  function fatal(message) {
    $('fatalText').textContent = message;
    show('fatal');
  }

  async function api(body) {
    let res;
    try {
      res = await fetch(API, {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify(body),
      });
    } catch (e) {
      return {ok: false, message: '通信できませんでした。電波の良いところで、もう一度お試しください。'};
    }
    try {
      return await res.json();
    } catch (e) {
      return {ok: false, message: 'うまく受け取れませんでした。しばらくしてから開き直してください。'};
    }
  }

  // ── 入力の画面 ──
  //
  // 値が変わっても画面全体は作り直さない（2026-12-11）。前は変わるたびに全体を作り直していて、
  // スマホで時刻を選ぶ画面が選んでいる途中で閉じていた。
  //  - 時と分の一覧: 中身を覚えるだけ（何も作り直さない）
  //  - 使う／使わない・時間割の一覧: 出す欄が変わるときだけ、その日の行だけを作り直し、
  //    押した（選んだ）ところに選択を戻す
  //  - 「先週と同じにする」: その児童の分だけ作り直す
  //  - お迎え場所（2026-12-13）: 押したボタンの印だけを付け替える（何も作り直さない）

  const dayOf = (customerId, date) =>
    state.children.find((s) => s.customerId === customerId).days.find((d) => d.date === date);

  /** その日の行だけを作り直す（focusKey の欄に選択を戻す） */
  function refreshDay(child, date, focusKey) {
    const old = document.querySelector(
      `.day[data-c="${CSS.escape(child.customerId)}"][data-d="${CSS.escape(date)}"]`
    );
    if (!old) return;
    const row = dayRow(child, dayOf(child.customerId, date));
    old.replaceWith(row);
    if (focusKey) {
      const f = row.querySelector(`[data-k="${focusKey}"]`);
      if (f) f.focus({preventScroll: true});
    }
  }

  function dayRow(child, d) {
    const label = load.week.days.find((x) => x.date === d.date).label;
    const update = (patch) => {
      state = F.setDay(state, child.customerId, d.date, patch);
    };
    const seg = el('div', {class: 'seg', role: 'group', 'aria-label': `${label} の利用`}, [
      el('button', {
        type: 'button',
        class: d.use === true ? 'on' : '',
        'aria-pressed': String(d.use === true),
        'data-k': 'use',
        text: '使う',
        onclick: () => {
          const cur = dayOf(child.customerId, d.date);
          if (cur.use === true) return;
          update({use: true, mode: cur.mode === 'none' && child.types.length > 0 ? 'type' : cur.mode});
          refreshDay(child, d.date, 'use');
        },
      }),
      el('button', {
        type: 'button',
        class: d.use === false ? 'on off' : '',
        'aria-pressed': String(d.use === false),
        'data-k': 'rest',
        text: '使わない',
        onclick: () => {
          if (dayOf(child.customerId, d.date).use === false) return;
          update({use: false});
          refreshDay(child, d.date, 'rest');
        },
      }),
    ]);
    const detail = el('div', {class: 'detail'});
    if (d.use === true) {
      const sel = el('select', {'aria-label': `${label} の時間割`, 'data-k': 'mode'});
      const opt = (value, text) => el('option', {value, text});
      if (child.types.length > 0) sel.appendChild(opt('', '時間割を選ぶ'));
      for (const t of child.types) sel.appendChild(opt(`type:${t.id}`, F.typeLabel(t)));
      sel.appendChild(opt('time', 'お迎えの時刻を選ぶ'));
      sel.appendChild(opt('none', 'わからない（施設にお任せ）'));
      sel.value = d.mode === 'type' ? (d.typeId ? `type:${d.typeId}` : '') : d.mode;
      sel.addEventListener('change', () => {
        const before = dayOf(child.customerId, d.date).mode;
        const v = sel.value;
        if (v.startsWith('type:')) update({mode: 'type', typeId: v.slice(5)});
        else if (v === '') update({mode: 'type', typeId: null});
        else update({mode: v});
        // 時刻の欄を出す・消すときだけ、その日の行を作り直す
        if ((before === 'time') !== (v === 'time')) refreshDay(child, d.date, 'mode');
      });
      detail.appendChild(sel);
      if (d.mode === 'time') detail.appendChild(timePicker(label, d, update));
      const place = placePicker(child, label, d, update);
      if (place) detail.appendChild(place);
    }
    return el('div', {class: 'day', 'data-c': child.customerId, 'data-d': d.date}, [
      el('div', {class: 'dlabel', text: label}),
      seg,
      detail,
    ]);
  }

  /**
   * お迎え場所: 押して切り替えるボタン（横に並べ、幅が足りなければ折り返す）。ふだんの場所に「いつも」。
   * 選ぶ欄を出さない児童は、呼び名だけ（場所が無ければ何も出さない）。住所は持たない・出さない
   */
  function placePicker(child, label, d, update) {
    if (!F.choosable(child)) {
      const fixed = F.fixedPlaceLabel(child);
      if (!fixed) return null;
      return el('div', {class: 'placefix'}, [
        el('span', {class: 'hmlabel', text: 'お迎え場所'}),
        el('span', {class: 'placename', text: fixed}),
      ]);
    }
    const buttons = [];
    const group = el('div', {class: 'places', role: 'group', 'aria-label': `${label} のお迎え場所`});
    for (const o of F.placeOptions(child)) {
      const on = d.pickup === o.value;
      const b = el(
        'button',
        {
          type: 'button',
          class: on ? 'on' : '',
          'aria-pressed': String(on),
          'data-k': `place:${o.value}`,
          onclick: () => {
            update({pickup: o.value});
            for (const x of buttons) {
              const sel = x.b === b;
              x.b.className = sel ? 'on' : '';
              x.b.setAttribute('aria-pressed', String(sel));
            }
          },
        },
        [el('span', {text: o.label}), o.usual ? el('small', {class: 'usual', text: 'いつも'}) : null]
      );
      buttons.push({b});
      group.appendChild(b);
    }
    return el('div', {class: 'placebox'}, [el('div', {class: 'hmlabel', text: 'お迎え場所'}), group]);
  }

  /** お迎えの時刻: 「時」と「分」の一覧（選んでも何も作り直さない） */
  function timePicker(label, d, update) {
    const cur = F.splitTime(d.time);
    const mk = (key, aria, first, values, value) => {
      const s = el('select', {class: 'hm', 'aria-label': aria, 'data-k': key});
      s.appendChild(el('option', {value: '', text: first}));
      for (const v of values) s.appendChild(el('option', {value: v, text: String(Number(v))}));
      s.value = value;
      return s;
    };
    const h = mk('hour', `${label} のお迎えの時`, '--', F.hourOptions(d.time), cur.h);
    const m = mk('minute', `${label} のお迎えの分`, '--', F.minuteOptions(d.time), cur.m);
    // 分の一覧は「0」「5」ではなく「00」「05」と出す
    for (const o of m.options) if (o.value) o.textContent = o.value;
    const onChange = () => update({time: F.joinTime(h.value, m.value)});
    h.addEventListener('change', onChange);
    m.addEventListener('change', onChange);
    return el('div', {class: 'hmbox', role: 'group', 'aria-label': `${label} のお迎えの時刻`}, [
      el('span', {class: 'hmlabel', text: 'お迎え'}),
      h,
      el('span', {text: '時'}),
      m,
      el('span', {text: '分'}),
    ]);
  }

  function childSection(c, s) {
    const head = el('div', {class: 'chead'}, [
      el('h2', {text: `${c.name}さん`}),
      c.submitted
        ? el('span', {class: 'badge', text: c.late ? '提出済み（遅れ）' : '提出済み'})
        : null,
      el('button', {
        type: 'button',
        class: 'link',
        text: '先週と同じにする',
        onclick: (ev) => {
          state = F.applyLastWeek(state, load, c.customerId);
          const sec = ev.currentTarget.closest('section.child');
          const next = childSection(c, state.children.find((x) => x.customerId === c.customerId));
          sec.replaceWith(next);
        },
      }),
    ]);
    return el('section', {class: 'child', 'data-c': c.customerId}, [head, ...s.days.map((d) => dayRow(c, d))]);
  }

  function renderForm() {
    const list = $('children');
    list.textContent = '';
    for (const s of state.children) {
      const c = load.children.find((x) => x.customerId === s.customerId);
      list.appendChild(childSection(c, s));
    }
    $('formErrors').textContent = '';
  }

  // ── 見直しと送る ──

  /** 見直しの表（見直しの画面と、送ったあとの画面）。使う日はお迎え場所も。ふだんと違う日は印 */
  function fillSummary(box) {
    box.textContent = '';
    for (const c of F.summary(state, load)) {
      const rows = c.rows.map((r) => {
        const td = el('td', {class: r.text === '使わない' ? 'muted' : ''}, [el('div', {text: r.text})]);
        if (r.place) {
          td.appendChild(
            el('div', {class: r.differs ? 'place diff' : 'place'}, [
              el('span', {text: `お迎え場所: ${r.place}`}),
              r.differs ? el('strong', {class: 'difftag', text: 'いつもと違う'}) : null,
            ])
          );
        }
        return el('tr', {}, [el('th', {text: r.label}), td]);
      });
      box.appendChild(el('section', {class: 'child'}, [el('h2', {text: `${c.name}さん`}), el('table', {}, rows)]));
    }
  }

  function renderReview() {
    fillSummary($('reviewList'));
    $('reviewErrors').textContent = '';
  }

  async function submit() {
    $('send').disabled = true;
    $('reviewErrors').textContent = '';
    const r = await api(F.toPayload(state, load, facilityId, idToken));
    $('send').disabled = false;
    if (!r.ok) {
      $('reviewErrors').textContent = r.message || '送れませんでした。もう一度お試しください。';
      return;
    }
    $('doneText').textContent = r.late
      ? '受け付けました。期日のあとに届いたものとして施設に伝わります。施設で確かめてから予定に入ります。'
      : '受け付けました。施設で確かめてから予定に入ります。';
    fillSummary($('doneList'));
    // 出し直したあとの表示のため、提出済みにしておく
    for (const c of load.children) {
      c.submitted = true;
      c.late = !!r.late;
    }
    show('done');
  }

  async function boot() {
    show('loading');
    const cfg = await api({action: 'config'});
    if (!cfg.ok || !cfg.configured) return fatal(cfg.message || '入力ページは準備中です。');
    if (!window.liff) return fatal('LINE のトークの画面から開いてください。');
    try {
      await window.liff.init({liffId: cfg.liffId});
    } catch (e) {
      return fatal('LINE とのつながりを始められませんでした。LINE のトークの画面から開き直してください。');
    }
    if (!window.liff.isLoggedIn()) {
      window.liff.login({redirectUri: location.href});
      return;
    }
    idToken = window.liff.getIDToken();
    if (!idToken) return fatal('LINE で本人を確かめられませんでした。LINE のトークの画面から開き直してください。');
    facilityId = new URLSearchParams(location.search).get('f') || '';
    const r = await api({action: 'load', idToken, f: facilityId});
    if (!r.ok) return fatal(r.message || '読み込めませんでした。');
    load = r;
    state = F.initialState(load);
    const first = load.week.days[0].label;
    const last = load.week.days[load.week.days.length - 1].label;
    $('weekRange').textContent = `${first}〜${last}`;
    $('deadline').textContent = `期日: ${load.deadlineLabel}`;
    $('late').hidden = !load.late;
    // 「全員」が施設の全員と読まれないように、きょうだいがいるときだけ・「きょうだい全員」と書く
    $('allLastWeek').hidden = load.children.length < 2;
    renderForm();
    show('form');
  }

  document.addEventListener('DOMContentLoaded', () => {
    $('allLastWeek').addEventListener('click', () => {
      state = F.applyLastWeek(state, load);
      renderForm();
    });
    $('toReview').addEventListener('click', () => {
      const errors = F.validate(state, load);
      if (errors.length > 0) {
        $('formErrors').textContent = errors.slice(0, 5).join('\n') + (errors.length > 5 ? `\nほか ${errors.length - 5} 件` : '');
        return;
      }
      $('formErrors').textContent = '';
      renderReview();
      show('review');
    });
    $('back').addEventListener('click', () => show('form'));
    $('send').addEventListener('click', submit);
    $('again').addEventListener('click', () => {
      renderForm();
      show('form');
    });
    $('close').addEventListener('click', () => {
      if (window.liff && window.liff.isInClient && window.liff.isInClient()) window.liff.closeWindow();
    });
    boot();
  });
})();
