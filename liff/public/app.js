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

  function dayRow(child, d) {
    const label = load.week.days.find((x) => x.date === d.date).label;
    const set = (patch) => {
      state = F.setDay(state, child.customerId, d.date, patch);
      renderForm();
    };
    const seg = el('div', {class: 'seg', role: 'group', 'aria-label': `${label} の利用`}, [
      el('button', {
        type: 'button',
        class: d.use === true ? 'on' : '',
        'aria-pressed': String(d.use === true),
        text: '使う',
        onclick: () => set({use: true, mode: d.mode === 'none' && child.types.length > 0 ? 'type' : d.mode}),
      }),
      el('button', {
        type: 'button',
        class: d.use === false ? 'on off' : '',
        'aria-pressed': String(d.use === false),
        text: '使わない',
        onclick: () => set({use: false}),
      }),
    ]);
    const detail = el('div', {class: 'detail'});
    if (d.use === true) {
      const sel = el('select', {'aria-label': `${label} の時間割`});
      const opt = (value, text) => {
        const o = el('option', {value, text});
        return o;
      };
      if (child.types.length > 0) sel.appendChild(opt('', '時間割を選ぶ'));
      for (const t of child.types) sel.appendChild(opt(`type:${t.id}`, F.typeLabel(t)));
      sel.appendChild(opt('time', 'お迎えの時刻を入れる'));
      sel.appendChild(opt('none', 'わからない（施設にお任せ）'));
      sel.value = d.mode === 'type' ? (d.typeId ? `type:${d.typeId}` : '') : d.mode;
      sel.addEventListener('change', () => {
        const v = sel.value;
        if (v.startsWith('type:')) set({mode: 'type', typeId: v.slice(5)});
        else if (v === '') set({mode: 'type', typeId: null});
        else set({mode: v});
      });
      detail.appendChild(sel);
      if (d.mode === 'time') {
        const t = el('input', {type: 'time', value: d.time || '', 'aria-label': `${label} のお迎えの時刻`});
        t.addEventListener('change', () => set({time: t.value}));
        detail.appendChild(t);
      }
    }
    return el('div', {class: 'day'}, [el('div', {class: 'dlabel', text: label}), seg, detail]);
  }

  function renderForm() {
    const list = $('children');
    list.textContent = '';
    for (const s of state.children) {
      const c = load.children.find((x) => x.customerId === s.customerId);
      const head = el('div', {class: 'chead'}, [
        el('h2', {text: `${c.name}さん`}),
        c.submitted
          ? el('span', {class: 'badge', text: c.late ? '提出済み（遅れ）' : '提出済み'})
          : null,
        el('button', {
          type: 'button',
          class: 'link',
          text: '先週と同じにする',
          onclick: () => {
            state = F.applyLastWeek(state, load, c.customerId);
            renderForm();
          },
        }),
      ]);
      list.appendChild(el('section', {class: 'child'}, [head, ...s.days.map((d) => dayRow(c, d))]));
    }
    $('formErrors').textContent = '';
  }

  // ── 見直しと送る ──

  function renderReview() {
    const box = $('reviewList');
    box.textContent = '';
    for (const c of F.summary(state, load)) {
      const rows = c.rows.map((r) =>
        el('tr', {}, [el('th', {text: r.label}), el('td', {text: r.text, class: r.text === '使わない' ? 'muted' : ''})])
      );
      box.appendChild(el('section', {class: 'child'}, [el('h2', {text: `${c.name}さん`}), el('table', {}, rows)]));
    }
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
