/* 余音标注台（0.10）。原生 JS，不用构建。转出来的文字一律用 textContent 放进页面，不拼 HTML。
   三栏：标注（一天 24 小时，拖一下就标一段）· 分析（按场景看准不准、为什么）· 总览。 */
(() => {
  'use strict';

  // ---------- 小工具 ----------
  const root = document.getElementById('app');
  function h(tag, attrs, ...kids) {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (v == null || v === false) continue;
      if (k === 'class') el.className = v;
      else if (k === 'style') el.style.cssText = v;
      else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
      else if (k in el && k !== 'list' && k !== 'type') el[k] = v;
      else el.setAttribute(k, v === true ? '' : v);
    }
    for (const kid of kids.flat(Infinity)) if (kid != null && kid !== false) el.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
    return el;
  }
  const pad = n => String(n).padStart(2, '0');
  const dur = ms => { const m = Math.round(ms / 60000); return ms < 60000 ? `${Math.round(ms / 1000)} 秒` : m < 60 ? `${m} 分钟` : `${Math.floor(m / 60)} 小时${m % 60 ? ` ${m % 60} 分` : ''}`; };
  const hours = ms => ms >= 3600000 ? `${(ms / 3600000).toFixed(1)} 小时` : `${Math.round(ms / 60000)} 分钟`;
  const clock = (ms, sec) => { const d = new Date(ms); return `${pad(d.getHours())}:${pad(d.getMinutes())}${sec ? ':' + pad(d.getSeconds()) : ''}`; };
  const size = b => b < 1048576 ? `${Math.round(b / 1024)} KB` : b < 1073741824 ? `${(b / 1048576).toFixed(b < 104857600 ? 1 : 0)} MB` : `${(b / 1073741824).toFixed(2)} GB`;
  const dkey = d => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  const dparse = s => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); };
  const dname = s => { const d = dparse(s); return `${d.getMonth() + 1} 月 ${d.getDate()} 日 · 周${'日一二三四五六'[d.getDay()]}`; };
  const shift = (s, n) => { const d = dparse(s); d.setDate(d.getDate() + n); return dkey(d); };
  const today = () => dkey(new Date());
  const pct = (a, b) => b ? Math.round(a / b * 100) : 0;
  const isTyping = () => /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName || '') || document.activeElement?.isContentEditable;

  // ---------- 词表 ----------
  const PRESETS = [['在家', '#2f9e6b'], ['办公室', '#3b74d6'], ['开会', '#6a55d4'], ['路上', '#e07b22'], ['吃饭', '#cf9a12'],
                   ['外出', '#d24f7d'], ['运动', '#139a96'], ['睡觉', '#58657a'], ['没戴', '#98a1ad']];
  const PEOPLE = ['自己', '对象', '同事', '朋友', '家人', '陌生人'];
  const ACTIVITY = ['聊天', '工作', '开会', '打电话', '看视频', '听音乐', '吃饭', '走路', '休息'];
  const ENV = ['安静', '有人说话', '人多嘈杂', '音乐', '视频或电视', '马路或车里', '风大'];
  const WEAR = [['outside', '衣服外'], ['inside', '衣服里'], ['pocket', '口袋或包里'], ['table', '放桌上'], ['off', '没戴']];
  const SOURCES = [['real', '真人'], ['media', '视频或外放'], ['both', '都有']];
  const KINDS = [['speech', '说话'], ['mixed', '人声 + 音乐'], ['music', '音乐'], ['other', '其他声音'], ['quiet', '安静']];
  const hue = s => { let x = 11; for (const c of s || '') x = (x * 31 + c.codePointAt(0)) % 360; return `hsl(${x} 52% 46%)`; };
  const sceneColor = s => (PRESETS.find(p => p[0] === s) || [])[1] || (s ? hue(s) : '#98a1ad');
  const wearName = k => (WEAR.find(w => w[0] === k) || [])[1] || '';

  // ---------- 状态 ----------
  const state = {
    authed: null, date: today(), day: null, labels: [], vocab: {}, sug: [], yday: [], sel: null, block: null, blockKey: '',
    hourPx: matchMedia('(max-width: 900px)').matches ? 46 : 54, scenes: null, overview: null, err: '', saving: 0, panelOpen: false,
  };

  async function api(path, opt = {}) {
    const init = { method: opt.method || 'GET', credentials: 'same-origin', headers: {} };
    if (init.method !== 'GET') init.headers['X-Yuyin'] = '1';
    if (opt.body !== undefined) { init.headers['Content-Type'] = 'application/json'; init.body = JSON.stringify(opt.body); }
    const r = await fetch(path, init);
    if (r.status === 401 && !opt.login) {
      if (opt.deferAuth) { const err = new Error('要重新登录'); err.status = 401; throw err; }
      state.authed = false; render(); throw new Error('要重新登录');
    }
    let o = {};
    try { o = await r.json(); } catch (_) { /* 不是 JSON */ }
    if (!r.ok) {
      const err = new Error(r.status === 429 ? '试错太多次，10 分钟后再试' : o.error || `出错了（${r.status}）`);
      err.status = r.status;
      throw err;
    }
    return o;
  }

  let toastTimer = null;
  function toast(text, action) {
    document.querySelector('.toast')?.remove();
    const t = h('div', { class: 'toast' }, h('span', {}, text), action ? h('button', { onclick: () => { t.remove(); action.run(); } }, action.label) : null);
    document.body.append(t);
    clearTimeout(toastTimer); toastTimer = setTimeout(() => t.remove(), 6000);
  }

  // ---------- 路由 ----------
  function route() {
    const m = location.hash.match(/^#\/day\/(\d{4}-\d{2}-\d{2})$/);
    if (m) return { view: 'day', date: m[1] };
    if (location.hash === '#/scenes') return { view: 'scenes' };
    if (location.hash === '#/overview') return { view: 'overview' };
    if (location.hash === '#/reviews' || location.hash.startsWith('#/reviews/')) {
      const rm = location.hash.match(/^#\/reviews\/(\d{4}-\d{2}-\d{2})$/);
      return { view: 'reviews', date: rm ? rm[1] : null };
    }
    return { view: 'day', date: today() };
  }
  const go = hash => { if (location.hash === hash) render(); else location.hash = hash; };
  window.addEventListener('hashchange', () => { state.sel = null; state.block = null; render(); });

  function shell(view, tools, ...body) {
    const tab = (name, hash, label) => h('a', { href: hash, class: view === name ? 'on' : '' }, label);
    return [
      h('header', { class: 'top' }, h('div', { class: 'in' },
        h('b', { class: 'brand' }, 'Molo', h('span', {}, '控制台')),
        h('nav', {}, tab('day', `#/day/${state.date}`, '标注'), tab('scenes', '#/scenes', '分析'), tab('overview', '#/overview', '总览'), tab('reviews', '#/reviews', '复盘')),
        h('span', { class: 'sp' }), tools, h('button', { class: 'link', onclick: logout }, '退出'))),
      ...body,
    ];
  }
  const show = (...nodes) => root.replaceChildren(...nodes.flat());

  let refreshTimer = null, overviewGen = 0, overviewActiveGen = 0;
  async function render() {
    overviewGen += 1;
    overviewActiveGen = 0;
    clearInterval(refreshTimer); refreshTimer = null;
    document.body.classList.remove('sheet-open');
    if (route().view !== 'day') dropCalendar();
    if (state.authed === null) {
      try { state.authed = (await api('/admin/me', { login: true })).authed; } catch (e) { return show(h('p', { class: 'boot' }, '现在连不上家里的电脑。' + e.message)); }
    }
    if (!state.authed) return login();
    const r = route();
    if (r.view === 'scenes') return scenesView();
    if (r.view === 'overview') return overviewView();
    if (r.view === 'reviews') return reviewsView(r.date);
    state.date = r.date;
    return dayView();
  }

  // ---------- 登录 ----------
  function login() {
    const input = h('input', { type: 'password', placeholder: '密码 / password', autocomplete: 'current-password' });
    const err = h('p', { class: 'err' }), btn = h('button', { class: 'btn', type: 'submit' }, '登录');
    show(h('form', { class: 'login', onsubmit: async e => {
      e.preventDefault(); btn.disabled = true; err.textContent = '';
      try { await api('/admin/login', { method: 'POST', body: { password: input.value }, login: true }); state.authed = true; render(); }
      catch (x) { err.textContent = x.message; btn.disabled = false; input.select(); }
    } }, h('h1', {}, 'Molo'), h('p', { class: 'sub' }, '控制台'), input, btn, err));
    input.focus();
  }
  async function logout() { overviewGen += 1; overviewActiveGen = 0; clearInterval(refreshTimer); refreshTimer = null; state.authed = false; try { await api('/admin/logout', { method: 'POST' }); } catch (_) { /* 反正要回登录页 */ } render(); }

  // =====================================================================
  // 标注：一天 24 小时。日历网格、拖选、拖动、改时长、手机长按都交给 FullCalendar（timeGridDay）；
  // 声音类型、每句可信度、机器猜的这三样画在同一列里（叠在日历上面，按百分比定位，缩放时不用重算）。
  // =====================================================================
  const D0 = () => dparse(state.date).getTime();
  const DAY = 86400000;
  const snap = t => Math.round(t / 300000) * 300000;
  const selLabel = () => state.sel?.type === 'label' ? state.labels.find(l => l.id === state.sel.id) : null;
  const pTop = t => `${((Math.max(t, D0()) - D0()) / DAY * 100).toFixed(4)}%`;
  const pH = (a, b, min = 0) => `max(${min}px, ${((Math.min(b, D0() + DAY) - Math.max(a, D0())) / DAY * 100).toFixed(4)}%)`;
  const isPhone = () => matchMedia('(max-width: 900px)').matches;

  let el = {}, cal = null;                           // el：会被局部重画的几块；cal：FullCalendar 实例
  state.slot = isPhone() ? 12 : 14;                  // 每 15 分钟一格的高度（px）

  async function loadDay() {
    const date = state.date;
    const [d, l, s, y] = await Promise.all([
      api(`/v1/day?date=${date}`), api(`/v1/labels?date=${date}`), api(`/v1/suggest?date=${date}`).catch(() => ({ suggestions: [] })),
      api(`/v1/labels?date=${shift(date, -1)}`).catch(() => ({ labels: [] })),
    ]);
    if (date !== state.date) return false;
    state.day = d; state.labels = l.labels; state.vocab = l.vocab || {}; state.sug = s.suggestions || []; state.yday = y.labels || [];
    return true;
  }

  function dropCalendar() { if (cal) { cal.destroy(); cal = null; } destroyWaves(); }

  async function dayView() {
    dropCalendar();
    state.day = null; showYesterday = false;
    show(shell('day', dateTools(), h('p', { class: 'boot' }, '正在读这一天…')));
    try { if (!(await loadDay())) return; } catch (e) { return state.authed && show(shell('day', dateTools(), h('p', { class: 'boot' }, e.message))); }
    buildDay();
    if (state.date === today()) refreshTimer = setInterval(refreshToday, 60000);
  }

  async function refreshToday() {
    if (document.hidden || state.saving) return;
    try {
      const d = await api(`/v1/day?date=${state.date}&rev=${encodeURIComponent(state.day?.rev || '')}`);
      if (d.same || route().view !== 'day') return;
      state.day = d; paintOverlay(); paintMeta();
    } catch (_) { /* 下次再说 */ }
  }

  function dateTools() {
    const d = state.date, isToday = d === today();
    return h('div', { class: 'datebar' },
      h('button', { class: 'icon', title: '前一天（←）', onclick: () => go(`#/day/${shift(d, -1)}`) }, '‹'),
      h('label', { class: 'datepick' }, h('span', {}, dname(d)), h('input', { type: 'date', value: d, max: today(), onchange: e => e.target.value && go(`#/day/${e.target.value}`) })),
      h('button', { class: 'icon', title: '后一天（→）', disabled: isToday, onclick: () => go(`#/day/${shift(d, 1)}`) }, '›'),
      isToday ? null : h('button', { class: 'chipbtn', onclick: () => go(`#/day/${today()}`) }, '今天'));
  }

  function paintMeta() {
    if (!el.meta) return;
    const day = state.day;
    const labeled = state.labels.reduce((s, l) => s + Math.max(0, Math.min(l.b, D0() + DAY) - Math.max(l.a, D0())), 0);
    const judged = day.segments.reduce((s, g) => s + g.lines.filter(x => x.conf != null).length, 0);
    el.meta.textContent = day.recorded_ms
      ? `录了 ${hours(day.recorded_ms)} · 标了 ${hours(labeled)}（${pct(labeled, Math.max(day.recorded_ms, 1))}%）· ${day.sentences} 句，听不清 ${pct(day.unclear || 0, Math.max(judged, 1))}%`
      : '这一天没有录音';
  }

  function buildDay() {
    const day = state.day;
    el = { meta: h('span', { class: 'meta' }) };
    el.cal = h('div', { class: 'cal', style: `--slot:${state.slot}px` });
    el.panel = h('aside', { class: 'panel', onclick: e => { if (!e.target.closest('.grab')) document.body.classList.add('sheet-open'); } });
    el.yBtn = h('button', { class: 'chipbtn', title: '把前一天的标注照搬成「机器猜的」，点一下就能采用', disabled: !state.yday.length, onclick: copyYesterday }, '照前一天');
    const tools = h('div', { class: 'daytools' }, el.meta, h('span', { class: 'sp' }), el.yBtn,
      h('button', { class: 'chipbtn', title: '把有场景的建议全部变成标注（和已有标注重叠的跳过）', onclick: acceptAll }, '采用全部建议'),
      h('span', { class: 'zoom' }, h('button', { class: 'icon sm', title: '缩小', onclick: () => zoom(-1) }, '−'), h('button', { class: 'icon sm', title: '放大', onclick: () => zoom(1) }, '+')));
    const heads = h('div', { class: 'colheads' }, h('span', { class: 'h-s', title: '声音类型' }, '声音'), h('span', { class: 'h-c', title: '每句话的可信度' }, '可信'),
      h('span', { class: 'h-l' }, '我的标注'), h('span', { class: 'h-g' }, '机器猜的'));
    show(shell('day', dateTools(), h('main', { class: 'desk' }, h('div', { class: 'left' }, tools, heads, el.cal), el.panel)));
    paintMeta();
    if (typeof FullCalendar === 'undefined') { el.cal.replaceChildren(h('p', { class: 'boot' }, '日历组件没加载上，刷新一下。')); return; }
    cal = new FullCalendar.Calendar(el.cal, {
      initialView: 'timeGridDay', initialDate: state.date, headerToolbar: false, dayHeaders: false, allDaySlot: false,
      height: '100%', expandRows: false, slotDuration: '00:15:00', slotLabelInterval: '01:00', snapDuration: '00:05:00',
      slotLabelFormat: { hour: '2-digit', minute: '2-digit', hour12: false }, nowIndicator: true, scrollTimeReset: false,
      selectable: true, selectMirror: true, unselectAuto: false, selectMinDistance: 6,
      editable: true, eventResizableFromStart: true, eventOverlap: true, slotEventOverlap: false,
      longPressDelay: 350, eventLongPressDelay: 300, selectLongPressDelay: 350, dragScroll: true,
      events: eventList(),
      eventContent: renderEvent,
      eventDidMount: arg => { arg.el.style.setProperty('--c', arg.event.extendedProps.color || '#4f5bd5'); arg.el.title = arg.event.extendedProps.tip || ''; },
      select: info => { cal.unselect(); setDraft(snap(+info.start), snap(+info.end)); },
      dateClick: info => draftAt(+info.date),
      eventClick: info => { info.jsEvent.preventDefault(); if (info.event.id !== 'draft') select({ type: 'label', id: Number(info.event.id) }); },
      eventDrop: info => moved(info.event), eventResize: info => moved(info.event),
      eventDragStart: () => document.body.classList.add('dragging'), eventDragStop: () => document.body.classList.remove('dragging'),
    });
    cal.render();
    attachOverlay();
    const axis = el.cal.querySelector('.fc-timegrid-axis, .fc-timegrid-slot-label');      // 让列标题和日历里的列对齐
    if (axis) el.cal.parentNode.style.setProperty('--axis', `${axis.offsetWidth}px`);
    paintPanel();
    const acts = day.acts || [], firstData = day.segments[0]?.start_ms ?? acts[0]?.a, lastData = acts.length ? acts[acts.length - 1].b : day.segments.at(-1)?.end_ms;
    const first = state.sel ? (selLabel()?.a ?? state.sel.a)
      : state.date === today() ? (lastData ? Math.max(firstData, Math.min(Date.now(), lastData) - 2 * 3600000) : Date.now() - 2 * 3600000)
      : (firstData ?? D0() + 8 * 3600000);
    scrollToTime(first);
  }

  function scrollToTime(t) { cal?.scrollToTime({ milliseconds: Math.max(0, t - D0() - 30 * 60000) }); }

  function zoom(dir) {
    const old = state.slot;
    state.slot = Math.max(7, Math.min(36, Math.round(old * (dir > 0 ? 1.3 : 1 / 1.3))));
    const sc = el.cal.querySelector('.fc-scroller-liquid-absolute, .fc-scroller.fc-scroller-liquid-absolute') || el.cal.querySelector('.fc-timegrid-body')?.closest('.fc-scroller');
    const ratio = sc ? (sc.scrollTop + sc.clientHeight / 2) / sc.scrollHeight : 0;
    el.cal.style.setProperty('--slot', `${state.slot}px`);
    cal.updateSize();
    if (sc) sc.scrollTop = ratio * sc.scrollHeight - sc.clientHeight / 2;
  }

  // ---- 日历里的块：你的标注 + 正在选的那一段 ----
  function eventList() {
    const list = state.labels.map(l => ({
      id: String(l.id), start: l.a, end: l.b, classNames: ['lab', state.sel?.type === 'label' && state.sel.id === l.id && 'on', l.private && 'private'].filter(Boolean),
      extendedProps: { l, color: sceneColor(l.scene), tip: `${l.scene || '（没写场景）'} ${clock(l.a)}–${clock(l.b)}` },
    }));
    if (state.sel?.type === 'draft') list.push({ id: 'draft', start: state.sel.a, end: state.sel.b, classNames: ['draft'], extendedProps: { draft: true, color: '#4f5bd5' } });
    return list;
  }
  function syncEvents() { if (!cal) return; cal.batchRendering(() => { cal.removeAllEvents(); cal.addEventSource(eventList()); }); attachOverlay(); }

  function renderEvent(arg) {
    const p = arg.event.extendedProps, a = +arg.event.start, b = +arg.event.end;
    if (!p.l) return { domNodes: [h('div', { class: 'ev' }, h('b', {}, `${clock(a)}–${clock(b)}`), p.draft ? h('span', {}, '选一个场景') : null)] };   // 正在选的一段、拖动时的影子
    const l = p.l, tall = (b - a) >= 40 * 60000;
    return { domNodes: [h('div', { class: 'ev' },
      h('b', {}, l.scene || l.activity || '（没写场景）', l.private ? h('i', { class: 'lock' }, '私') : null),
      h('span', {}, [`${clock(a)}–${clock(b)}`, tall ? l.people.join('、') : '', tall && l.scene ? l.activity : '', tall ? wearName(l.wear) : ''].filter(Boolean).join(' · ')))] };
  }

  function moved(ev) {
    const a = +ev.start, b = +ev.end;
    if (ev.id === 'draft') { state.sel.a = a; state.sel.b = b; paintPanel(); return; }
    const l = state.labels.find(x => x.id === Number(ev.id));
    if (!l) return;
    l.a = a; l.b = b; saveLabel(l, true);
    setTimeout(syncEvents, 0);
    if (state.sel?.type === 'label' && state.sel.id === l.id) { paintPanel(); loadBlock(true); }
  }

  /** 点一下空白处：从那里起选 30 分钟（碰到下一条标注就停）。手机上不用长按。 */
  function draftAt(t) {
    t = snap(t);
    const hit = state.labels.find(l => t >= l.a && t < l.b);
    if (hit) return select({ type: 'label', id: hit.id });
    const next = state.labels.filter(l => l.a > t).sort((x, y) => x.a - y.a)[0];
    setDraft(t, Math.min(t + 1800000, next ? next.a : t + 1800000, D0() + DAY));
  }
  function setDraft(a, b, sug) { if (b - a < 300000) b = a + 300000; select({ type: 'draft', a, b, sug }); }

  // ---- 叠在日历列里的三样：声音类型、可信度、机器猜的 ----
  function attachOverlay() {
    const frame = el.cal.querySelector('.fc-timegrid-col.fc-day .fc-timegrid-col-frame');
    if (!frame) return;
    if (!el.ov || !el.ov.isConnected || el.ov.parentNode !== frame) {
      el.ov = h('div', { class: 'ov' }, el.ovS = h('div', { class: 'ov-s' }), el.ovC = h('div', { class: 'ov-c' }), el.ovG = h('div', { class: 'ov-g' }));
      frame.append(el.ov);
      paintOverlay();
    }
  }

  function paintOverlay() {
    if (!el.ov) return attachOverlay();
    const day = state.day;
    el.ovS.replaceChildren(...(day.acts || []).filter(a => a.kind).map(a => h('i', { class: 'k-' + a.kind, style: `top:${pTop(a.a)};height:${pH(a.a, a.b, 1.5)}`,
      title: `${clock(a.a)}–${clock(a.b)} ${(KINDS.find(k => k[0] === a.kind) || [])[1]}${a.label ? '（' + a.label + '）' : ''}` })));
    const ticks = [];
    for (const g of day.segments) for (const l of g.lines) {
      const c = l.conf == null ? 'pending' : l.conf >= 0.7 ? 'clear' : l.conf >= 0.5 ? 'low' : 'unclear';
      ticks.push(h('i', { class: c, style: `top:${pTop(l.t)};height:${pH(l.t, l.t + (l.dur || 1000), 2)}` }));
    }
    el.ovC.replaceChildren(...ticks);
    paintSug();
  }

  const yShift = l => ({ a: l.a + DAY, b: l.b + DAY, scene: l.scene, activity: l.activity, people: l.people, wear: l.wear, why: '前一天这个时候', fromY: true });
  const allSug = () => [...state.sug, ...(showYesterday ? state.yday.map(yShift) : [])];
  let showYesterday = false;
  function copyYesterday() {
    showYesterday = !showYesterday; paintSug();
    el.yBtn?.classList.toggle('on', showYesterday);
    toast(showYesterday ? '前一天的标注已经铺进「机器猜的」那一列，点一下就能采用' : '收起了前一天的标注');
  }

  function paintSug() {
    if (!el.ovG) return;
    const stop = e => e.stopPropagation();          // 别让日历把按在这里当成开始拖选
    el.ovG.replaceChildren(...allSug().map(s => {
      const covered = state.labels.some(l => Math.min(l.b, s.b) - Math.max(l.a, s.a) > (s.b - s.a) * 0.6);
      const name = s.scene || s.activity || s.place || '停留', tall = s.b - s.a >= 45 * 60000;
      return h('button', { class: 'sug' + (covered ? ' done' : '') + (s.scene ? '' : s.activity ? ' act' : ' weak') + (s.fromY ? ' yday' : ''),
        title: `${clock(s.a)}–${clock(s.b)}  ${s.why || ''}`, style: `top:${pTop(s.a)};height:${pH(s.a, s.b, 14)};--c:${sceneColor(s.scene)}`,
        onmousedown: stop, ontouchstart: stop, onpointerdown: stop,
        onclick: e => { e.stopPropagation(); setDraft(snap(s.a), snap(s.b), s); } },
        h('b', {}, name), tall && s.place && s.scene ? h('span', {}, s.place) : null);
    }));
  }

  function select(sel) {
    state.sel = sel;
    if (!sel || sel.type !== 'label') { state.block = null; state.blockKey = ''; }
    syncEvents(); paintPanel();
    if (sel?.type === 'label') loadBlock();
    document.body.classList.toggle('sheet-open', Boolean(sel));
  }

  // ---- 存 ----
  const saveTimers = {};
  function saveLabel(l, now) {
    clearTimeout(saveTimers[l.id]);
    const run = async () => {
      state.saving++; setSaved('正在存…');
      try { const r = await api('/v1/labels', { method: 'POST', body: l }); Object.assign(l, r.label); setSaved('已存'); paintMeta(); }
      catch (e) { setSaved('没存上：' + e.message, true); }
      finally { state.saving--; }
    };
    if (now) run(); else saveTimers[l.id] = setTimeout(run, 500);
  }
  function setSaved(text, bad) { const s = document.querySelector('.saved'); if (s) { s.textContent = text; s.classList.toggle('bad', Boolean(bad)); } }

  /** 新的一条标注默认带上这天前一条的「戴在哪」（这个很少变）。 */
  function lastWear(a) {
    const before = [...state.labels].filter(l => l.a <= a && l.wear).sort((x, y) => y.a - x.a)[0];
    return before?.wear || [...state.yday].reverse().find(l => l.wear)?.wear || '';
  }
  async function createLabel(fields) {
    try {
      const r = await api('/v1/labels', { method: 'POST', body: { people: [], env: [], source: '', note: '', activity: '', wear: lastWear(fields.a), ...fields } });
      state.labels.push(r.label);
      paintMeta(); paintSug();
      select({ type: 'label', id: r.label.id });
      return r.label;
    } catch (e) { toast('没存上：' + e.message); }
  }
  async function deleteLabel(l) {
    try {
      await api(`/v1/labels/${l.id}`, { method: 'DELETE' });
      state.labels = state.labels.filter(x => x.id !== l.id);
      select(null); paintMeta(); paintSug();
      toast(`删掉了「${l.scene || '标注'} ${clock(l.a)}–${clock(l.b)}」`, { label: '撤销', run: async () => { const { id, ...rest } = l; await createLabel(rest); } });
    } catch (e) { toast('没删掉：' + e.message); }
  }
  async function acceptAll() {
    const list = allSug().filter(s => s.scene);
    let n = 0;
    for (const s of list) {
      if (state.labels.some(l => Math.min(l.b, s.b) - Math.max(l.a, s.a) > 0)) continue;
      try {
        const r = await api('/v1/labels', { method: 'POST', body: { a: snap(s.a), b: snap(s.b), scene: s.scene, activity: s.activity || '', people: s.people || [], env: [], wear: s.wear || lastWear(s.a), source: '', note: '' } });
        state.labels.push(r.label); n++;
      } catch (_) { /* 跳过这条 */ }
    }
    syncEvents(); paintSug(); paintMeta(); paintPanel();
    toast(n ? `采用了 ${n} 条建议。点开每一条可以再改` : '没有能采用的（都和已有标注重叠，或者没猜出场景）');
  }

  // ---------- 右边（手机上是底下）的面板 ----------
  function paintPanel() {
    const p = el.panel;
    if (!p) return;
    const sel = state.sel, put = list => p.replaceChildren(h('div', { class: 'grab', onpointerdown: sheetDrag, onclick: e => { e.stopPropagation(); document.body.classList.toggle('sheet-open'); } }),
      ...list.flat().filter(x => x != null && x !== false));
    if (!sel) return put(daySummary());
    if (sel.type === 'draft') return put(draftPanel(sel));
    const l = selLabel();
    if (!l) { state.sel = null; return put(daySummary()); }
    put(labelPanel(l));
  }

  /** 手机上：按住面板顶上的小横条往下拖，收起面板（选中的标注还留着，点一下底下又展开）。 */
  function sheetDrag(e) {
    if (!isPhone()) return;
    const p = el.panel, y0 = e.clientY;
    let dy = 0;
    e.currentTarget.setPointerCapture(e.pointerId);
    p.style.transition = 'none';
    e.currentTarget.onpointermove = ev => { dy = Math.max(0, ev.clientY - y0); p.style.transform = `translateY(${dy}px)`; };
    e.currentTarget.onpointerup = ev => {
      ev.currentTarget.onpointermove = ev.currentTarget.onpointerup = null;
      p.style.transition = ''; p.style.transform = '';
      if (dy > 70) document.body.classList.remove('sheet-open');
    };
  }

  /** 换到上一条 / 下一条标注（[ ]，或者面板顶上的箭头）。 */
  function stepLabel(dir) {
    const list = [...state.labels].sort((x, y) => x.a - y.a);
    if (!list.length) return;
    const cur = selLabel(), i = cur ? list.indexOf(cur) : (dir > 0 ? -1 : list.length);
    const next = list[Math.max(0, Math.min(list.length - 1, i + dir))];
    if (next && next !== cur) { select({ type: 'label', id: next.id }); scrollToTime(next.a); }
  }

  const closeBtn = () => h('button', { class: 'icon close', title: '关掉（Esc）', onclick: e => { e.stopPropagation(); select(null); document.body.classList.remove('sheet-open'); } }, '×');

  function daySummary() {
    const day = state.day, labs = [...state.labels].sort((x, y) => x.a - y.a);
    const sugN = state.sug.filter(s => s.scene && !state.labels.some(l => Math.min(l.b, s.b) - Math.max(l.a, s.a) > 0)).length;
    return [
      h('div', { class: 'ph' }, h('h2', {}, '这一天'), h('span', { class: 'sub' }, dname(state.date))),
      h('ol', { class: 'how' },
        h('li', {}, h('b', {}, '标一段：'), isPhone() ? '点一下空白处（长按再拖可以选任意长度），再点场景。' : '在日历上拖一下（点一下 = 30 分钟），再点场景。'),
        h('li', {}, h('b', {}, '改时间：'), isPhone() ? '长按一条标注，再拖它或者拖上下边。' : '拖一条标注换位置，拖上下边改长短。'),
        h('li', {}, h('b', {}, '偷个懒：'), sugN ? `机器猜了 ${sugN} 段，点「机器猜的」里的块就能采用；` : '', state.yday.length ? '「照前一天」把昨天的标注搬过来。' : ''),
        h('li', {}, h('b', {}, '看准不准：'), '点开一条标注，会告诉你这段转写准不准、为什么，再抽几句让你核对。')),
      labs.length ? h('div', { class: 'list' }, labs.map(l => h('button', { class: 'row', style: `--c:${sceneColor(l.scene)}`, onclick: () => { select({ type: 'label', id: l.id }); scrollToTime(l.a); } },
        h('i', { class: 'dot' }), h('b', {}, l.scene || '（没写场景）'), h('span', {}, `${clock(l.a)}–${clock(l.b)}`), h('span', { class: 'sub' }, dur(l.b - l.a))))) : h('p', { class: 'empty' }, '这一天还没有标注。'),
      h('div', { class: 'legend' }, KINDS.map(([k, n]) => h('span', {}, h('i', { class: 'k-' + k }), n)),
        h('span', {}, h('i', { class: 'tick clear' }), '听得清'), h('span', {}, h('i', { class: 'tick low' }), '拿不准'), h('span', {}, h('i', { class: 'tick unclear' }), '听不清')),
      matchMedia('(hover: hover)').matches ? h('p', { class: 'keys' }, '快捷键：1–9 选场景 · [ ] 上一条 / 下一条 · Delete 删掉 · Esc 取消 · ← → 换一天') : null,
    ];
  }

  function timeInputs(obj, onChange) {
    const tv = ms => clock(ms);
    const parse = (s, ref) => { const [hh, mm] = s.split(':').map(Number); return D0() + (hh * 60 + mm) * 60000 + (ref >= D0() + 86400000 && hh === 0 && mm === 0 ? 86400000 : 0); };
    const a = h('input', { type: 'time', value: tv(obj.a), onchange: e => { const t = parse(e.target.value, obj.a); if (t < obj.b) { obj.a = t; onChange(); } else e.target.value = tv(obj.a); } });
    const b = h('input', { type: 'time', value: tv(obj.b), onchange: e => { let t = parse(e.target.value, obj.b); if (t <= obj.a) t += 86400000; if (t > obj.a && t <= D0() + 86400000) { obj.b = t; onChange(); } else e.target.value = tv(obj.b); } });
    return h('div', { class: 'times' }, a, h('span', {}, '到'), b, h('span', { class: 'sub' }, dur(obj.b - obj.a)));
  }

  function sceneGrid(onPick, current) {
    const learned = (state.vocab.scene || []).map(x => x[0]).filter(x => !PRESETS.some(p => p[0] === x));
    const custom = h('input', { type: 'text', placeholder: '别的场景，回车', onkeydown: e => { if (e.key === 'Enter' && e.target.value.trim()) { e.preventDefault(); onPick(e.target.value.trim()); } } });
    return h('div', {},
      h('div', { class: 'scenes' }, [...PRESETS.map(p => p[0]), ...learned].slice(0, 15).map((name, i) =>
        h('button', { class: 'scene' + (current === name ? ' on' : ''), style: `--c:${sceneColor(name)}`, onclick: () => onPick(current === name ? '' : name) },
          h('i', {}), name, i < 9 ? h('kbd', {}, i + 1) : null))),
      custom);
  }

  function draftPanel(d) {
    const s = d.sug;
    return [
      h('div', { class: 'ph' }, h('h2', {}, '标这段时间'), closeBtn()),
      timeInputs(d, () => syncEvents()),
      s ? h('div', { class: 'guess', style: `--c:${sceneColor(s.scene)}` },
        h('div', {}, h('span', { class: 'sub' }, s.fromY ? '前一天这个时候是' : '机器猜'), h('b', {}, s.scene || s.activity || s.place || '停留'), s.why ? h('p', { class: 'sub' }, s.why) : null),
        s.scene || s.activity ? h('button', { class: 'btn', onclick: () => createLabel({ a: d.a, b: d.b, scene: s.scene || '', activity: s.activity || '', people: s.people || [], wear: s.wear || lastWear(d.a) }) }, '采用') : null) : null,
      h('p', { class: 'lbl' }, s ? '或者选一个场景' : '这段时间在什么场景？'),
      sceneGrid(name => name && createLabel({ a: d.a, b: d.b, scene: name, activity: s?.activity || '' })),
      h('div', { class: 'stats-mini' }, quick(d.a, d.b)),
    ];
  }

  /** 不用问家里就能算的：这段时间有几句、声音是什么。 */
  function quick(a, b) {
    const lines = state.day.segments.flatMap(g => g.lines).filter(l => l.t >= a && l.t < b);
    const snd = {};
    for (const x of state.day.acts || []) { const o = Math.min(b, x.b) - Math.max(a, x.a); if (o > 0 && x.kind) snd[x.kind] = (snd[x.kind] || 0) + o; }
    const rec = Object.values(snd).reduce((s, v) => s + v, 0);
    return h('p', { class: 'sub' }, rec ? `这段录到 ${dur(rec)}，${lines.length} 句话；` + KINDS.filter(([k]) => snd[k] >= 60000).map(([k, n]) => `${n} ${dur(snd[k])}`).join('、') : '这段时间没有录音。');
  }

  function chips(list, isOn, toggle, extra) {
    return h('div', { class: 'chips' }, list.map(x => h('button', { class: 'chip' + (isOn(x) ? ' on' : ''), onclick: () => toggle(x) }, x)), extra);
  }
  function seg(options, value, onPick) {
    return h('div', { class: 'seg' }, options.map(([k, n]) => h('button', { class: value === k ? 'on' : '', onclick: () => onPick(value === k ? '' : k) }, n)));
  }
  const merged = (base, key) => [...new Set([...(state.vocab[key] || []).map(x => x[0]), ...base])].slice(0, 14);

  function labelPanel(l) {
    const change = (patch, repaint = true) => { Object.assign(l, patch); saveLabel(l); syncEvents(); if (repaint) paintPanel(); };
    const textIn = (key, ph) => h('input', { type: 'text', placeholder: ph, onkeydown: e => {
      if (e.key !== 'Enter' || !e.target.value.trim()) return;
      e.preventDefault(); const v = e.target.value.trim();
      if (key === 'people') change({ people: [...new Set([...l.people, v])] }); else if (key === 'env') change({ env: [...new Set([...l.env, v])] }); else change({ [key]: v });
    } });
    el.stats = h('div', { class: 'stats' }, h('p', { class: 'sub' }, '正在看这段转写准不准…'));
    if (state.block && state.blockKey === `${l.id}:${l.a}:${l.b}`) fillStats(l);
    return [
      h('div', { class: 'ph', style: `--c:${sceneColor(l.scene)}` }, h('i', { class: 'bigdot' }), h('h2', {}, l.scene || '（没写场景）'), h('span', { class: 'saved sub' }),
        h('span', { class: 'steps' }, h('button', { class: 'icon sm', title: '上一条（[）', onclick: e => { e.stopPropagation(); stepLabel(-1); } }, '‹'),
          h('button', { class: 'icon sm', title: '下一条（]）', onclick: e => { e.stopPropagation(); stepLabel(1); } }, '›')), closeBtn()),
      timeInputs(l, () => { saveLabel(l, true); syncEvents(); loadBlock(true); }),
      h('p', { class: 'lbl' }, '场景'), sceneGrid(name => change({ scene: name }), l.scene),
      h('p', { class: 'lbl' }, '和谁'), chips(merged(PEOPLE, 'people'), x => l.people.includes(x), x => change({ people: l.people.includes(x) ? l.people.filter(p => p !== x) : [...l.people, x] }), textIn('people', '加一个人')),
      h('p', { class: 'lbl' }, '在干什么'), chips(merged(ACTIVITY, 'activity'), x => l.activity === x, x => change({ activity: l.activity === x ? '' : x }), textIn('activity', '别的')),
      h('p', { class: 'lbl' }, '吊坠戴在哪', h('span', { class: 'hint' }, '影响很大：衣服里会闷掉辅音')), seg(WEAR, l.wear, v => change({ wear: v })),
      h('p', { class: 'lbl' }, '周围有什么'), chips(merged(ENV, 'env'), x => l.env.includes(x), x => change({ env: l.env.includes(x) ? l.env.filter(p => p !== x) : [...l.env, x] }), textIn('env', '别的')),
      h('p', { class: 'lbl' }, '这段的人声是'), seg(SOURCES, l.source, v => change({ source: v })),
      h('div', { class: 'row2' },
        h('label', { class: 'switch' }, h('input', { type: 'checkbox', checked: l.private, onchange: e => change({ private: e.target.checked }) }), h('span', {}), '私密'),
        h('span', { class: 'hint' }, '私密：导出时不带这段说的话，以后也不给 AI 看')),
      h('textarea', { class: 'note', placeholder: '备注：比如其实在干什么、哪里转错了', value: l.note, oninput: e => { l.note = e.target.value; saveLabel(l); } }),
      el.stats,
      h('div', { class: 'danger' }, h('button', { class: 'link bad', onclick: () => deleteLabel(l) }, '删掉这条标注')),
    ];
  }

  // ---------- 这段转写准不准 ----------
  async function loadBlock(force) {
    const l = selLabel();
    if (!l) return;
    const key = `${l.id}:${l.a}:${l.b}`;
    if (!force && state.blockKey === key && state.block) return fillStats(l);
    state.blockKey = key;
    try {
      const b = await api(`/v1/block?a=${l.a}&b=${l.b}`);
      if (state.blockKey !== key) return;
      state.block = b; destroyWaves(new Set((b.samples || []).map(x => x.id))); fillStats(l);
    } catch (e) { if (el.stats) el.stats.replaceChildren(h('p', { class: 'err' }, e.message)); }
  }

  function fillStats(l) {
    const b = state.block, box = el.stats;
    if (!b || !box) return;
    const g = b.grades, judged = g.clear + g.low + g.unclear, m = b.median_unsure?.lvl != null && (g.low + g.unclear) >= 3 ? b.median_unsure : b.median;
    const bar = judged ? h('div', { class: 'gbar' }, ['clear', 'low', 'unclear'].map(k => g[k] ? h('i', { class: k, style: `flex:${g[k]}` }) : null)) : null;
    const num = (label, v, unit, ref, worse, refName = '平时') => v == null ? null : h('div', { class: 'num' + (worse ? ' worse' : '') }, h('b', {}, `${Math.round(v)}${unit}`), h('span', {}, label), ref != null ? h('i', {}, `${refName} ${Math.round(ref)}${unit}`) : null);
    const snd = b.sound_ms || {}, sTotal = KINDS.reduce((s, [k]) => s + (snd[k] || 0), 0);
    box.replaceChildren(
      h('h3', {}, '这段转写准不准'),
      h('p', { class: 'verdict' }, b.verdict),
      judged ? h('div', {}, bar, h('p', { class: 'sub gl' }, h('span', { class: 'clear' }, `听得清 ${g.clear}`), h('span', { class: 'low' }, `拿不准 ${g.low}`), h('span', { class: 'unclear' }, `听不清 ${g.unclear}`), g.pending ? h('span', {}, `还没复核 ${g.pending}`) : null)) : null,
      m.lvl != null ? h('div', { class: 'nums' },
        num('人声多响', m.lvl, ' dB', b.ref.lvl, m.lvl <= b.ref.lvl - 12),
        num('比底噪高', m.snr, ' dB', b.ref.snr, m.snr != null && m.snr <= 12),
        num('高频（听得清的句子）', b.hf_loud, ' dB', b.ref.hf, b.hf_loud != null && b.hf_loud <= b.ref.hf - 12, '敞开时')) : null,
      sTotal ? h('div', { class: 'snd' }, h('div', { class: 'gbar thin' }, KINDS.map(([k]) => snd[k] ? h('i', { class: 'k-' + k, style: `flex:${snd[k]}` }) : null)),
        h('p', { class: 'sub' }, KINDS.filter(([k]) => snd[k] >= 30000).map(([k, n]) => `${n} ${dur(snd[k])}`).join(' · '))) : null,
      b.causes.length ? h('div', { class: 'causes' }, h('h3', {}, '可能的原因'), b.causes.map(c => h('div', { class: 'cause c-' + c.key }, h('b', {}, c.title), h('p', {}, c.detail)))) : null,
      checksBox(l, b));
  }

  // ---------- 核对几句 ----------
  // 每句一张卡片：波形（wavesurfer.js，点哪儿从哪儿听）、改字、改谁说的、看别的办法转出来的字。
  // 键盘：卡片选中时 空格 播放 · Y 对 · N 不对（光标跳到字上）· ↓ ↑ 换一句。点 ✓ 后自动跳到下一句没核对的；刚才在听的话，下一句也自动放。
  function checksBox(l, b) {
    const list = b.samples || [];
    if (!list.length) return h('p', { class: 'sub' }, '这段没有能核对的句子。');
    const done = list.filter(s => s.check && (s.check.verdict || s.check.fixed)).length;
    const tryBtn = h('button', { class: 'chipbtn', onclick: () => tryOthers(list, tryBtn) }, list.some(s => s.variants.denoise != null) ? '再试一遍别的办法' : '试试别的办法（降噪、另一个模型）');
    return h('div', { class: 'checks' },
      h('div', { class: 'ch' }, h('h3', {}, `核对几句（${done}/${list.length}）`), tryBtn),
      h('p', { class: 'sub' }, '听一下：对的点 ✓；不对就直接改成对的字。点「我 / 别人」改是谁说的。你核对过的，就是这个场景真实的准确率。'),
      matchMedia('(hover: hover)').matches ? h('p', { class: 'keys' }, '点一下卡片后：空格 播放 · Y 对 · N 不对 · ↓ ↑ 换一句') : null,
      list.map(s => buildSample(s)),
      b.checks.n ? h('p', { class: 'res' }, `你核对了 ${b.checks.n} 句：${b.checks.ok} 句全对` + (b.checks.cer != null ? `，平均错 ${b.checks.cer}% 的字` : '')) : null);
  }

  // ---- 波形：每句一个 wavesurfer，按句子编号存着，卡片重画时把同一个波形挪过去，不重新下载 ----
  const waves = new Map();                           // 句子 id → { ws, box, ready }
  let lastPlayed = null;
  const dark = () => matchMedia('(prefers-color-scheme: dark)').matches;
  const waveObserver = 'IntersectionObserver' in window ? new IntersectionObserver(es => es.forEach(e => {
    if (e.isIntersecting) { waveObserver.unobserve(e.target); makeWave(Number(e.target.dataset.wid)); }
  }), { rootMargin: '200px' }) : null;

  function destroyWaves(keep) {
    for (const [id, w] of waves) if (!keep || !keep.has(id)) { try { w.ws?.destroy(); } catch (_) { /* 已经没了 */ } waves.delete(id); }
  }
  function waveBox(s) {
    let w = waves.get(s.id);
    if (!w) {
      w = { box: h('div', { class: 'wave', 'data-wid': s.id }), ws: null, ready: false };
      waves.set(s.id, w);
      if (waveObserver) waveObserver.observe(w.box); else makeWave(s.id);
    }
    return w.box;
  }
  function makeWave(id) {
    const w = waves.get(id);
    if (!w || w.ws || typeof WaveSurfer === 'undefined') return w;
    w.ws = WaveSurfer.create({ container: w.box, url: `/v1/audio?id=${id}`, height: 30, normalize: true, dragToSeek: true,
      waveColor: dark() ? '#4a5061' : '#c5c9d3', progressColor: '#4f5bd5', cursorColor: '#4f5bd5', cursorWidth: 1, barWidth: 2, barGap: 1, barRadius: 2 });
    w.ws.on('ready', () => { w.ready = true; w.box.classList.add('ready'); });
    w.ws.on('error', () => w.box.classList.add('err'));
    w.ws.on('play', () => { for (const [k, o] of waves) if (k !== id && o.ws?.isPlaying()) o.ws.pause(); lastPlayed = id; markPlaying(id, true); });
    w.ws.on('pause', () => markPlaying(id, false));
    w.ws.on('finish', () => markPlaying(id, false));
    return w;
  }
  function markPlaying(id, on) { document.querySelector(`.sample[data-sid="${id}"] .play`)?.classList.toggle('playing', on); }
  function toggle(id) { const w = makeWave(id); if (w?.ws) w.ws.playPause(); }

  async function setCheck(s, patch) {
    try { const r = await api('/v1/checks', { method: 'POST', body: { id: s.id, ...patch } }); s.check = r.check; return true; }
    catch (e) { toast('没存上：' + e.message); return false; }
    finally { refreshCheckSummary(); }
  }
  let summaryTimer = null;
  function refreshCheckSummary() {
    clearTimeout(summaryTimer);
    summaryTimer = setTimeout(async () => {
      const l = selLabel(); if (!l || !state.block) return;
      try {
        const b = await api(`/v1/block?a=${l.a}&b=${l.b}`);
        if (state.blockKey !== `${l.id}:${l.a}:${l.b}`) return;
        state.block = { ...b, samples: state.block.samples };
        const v = el.stats?.querySelector('.verdict'); if (v) v.textContent = b.verdict;
        const res = el.stats?.querySelector('.res'), txt = b.checks.n ? `你核对了 ${b.checks.n} 句：${b.checks.ok} 句全对` + (b.checks.cer != null ? `，平均错 ${b.checks.cer}% 的字` : '') : '';
        if (res) res.textContent = txt; else if (txt) el.stats?.querySelector('.checks')?.append(h('p', { class: 'res' }, txt));
        const hd = el.stats?.querySelector('.checks .ch h3'), list = state.block.samples;
        if (hd) hd.textContent = `核对几句（${list.filter(s => s.check && (s.check.verdict || s.check.fixed)).length}/${list.length}）`;
      } catch (_) { /* 不要紧 */ }
    }, 400);
  }

  async function tryOthers(list, btn) {
    btn.disabled = true;
    for (let i = 0; i < list.length; i++) {
      btn.textContent = `在试 ${i + 1}/${list.length}…`;
      try { const r = await api('/v1/lab', { method: 'POST', body: { id: list[i].id } }); list[i].variants = { firered: r.firered, denoise: r.denoise }; refreshSample(list[i]); }
      catch (e) { toast(`第 ${i + 1} 句没试成：${e.message}`); }
    }
    btn.textContent = '试完了'; btn.disabled = false;
  }

  function refreshSample(s, focus) {
    const old = document.querySelector(`.sample[data-sid="${s.id}"]`);
    if (!old) return;
    const card = buildSample(s);
    old.replaceWith(card);
    if (focus) card.focus({ preventScroll: true });
  }

  /** 核对完一句：跳到下一句还没核对的；刚才在听的话，下一句接着放。 */
  function advance(s) {
    const list = state.block?.samples || [];
    const i = list.indexOf(s), next = list.slice(i + 1).find(x => !(x.check && (x.check.verdict || x.check.fixed)));
    if (!next) return;
    const card = document.querySelector(`.sample[data-sid="${next.id}"]`);
    card?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
    card?.focus({ preventScroll: true });
    if (lastPlayed === s.id) { const w = makeWave(next.id); if (w?.ready) w.ws.play(); else w?.ws?.once('ready', () => w.ws.play()); }
  }

  function _ensurePersonasLoaded() {
    if (window.__moloPersonasLoaded) return;
    window.__moloPersonasLoaded = true;
    window.__moloPersonas = window.__moloPersonas || [];
    api('/v1/molo/speakers').then(r => {
      window.__moloPersonas = (r && r.personas) ? r.personas : [];
      if (state.block) paintPanel();
    }).catch(() => {});
  }

  function buildSample(s) {
    _ensurePersonasLoaded();
    const personas = (window.__moloPersonas || []).filter(p => p.speaker_id && p.speaker_id !== 'me');
    const personaName = id => (personas.find(p => p.speaker_id === id) || {}).display_name || '';
    const c = s.check || {}, grade = s.conf == null ? 'pending' : s.conf >= 0.7 ? 'clear' : s.conf >= 0.5 ? 'low' : 'unclear';
    const who = c.fixed_who || s.who || '';
    const whoLabel = who === 'me' ? '我' : (personaName(who) || (who === 'other' ? '别人' : (who || '谁？')));
    const st = c.verdict === 'ok' && !c.fixed ? 'ok' : (c.fixed || c.verdict === 'bad') ? 'bad' : '';
    const act = (patch, next) => async () => { if (await setCheck(s, patch)) { refreshSample(s, !next); if (next) advance(s); } };
    const enrollSel = personas.length ? h('select', {
      class: 'who',
      title: '把这句话认领给人物画像并录入声纹（建议选 ≥2 秒清晰原声）',
      onchange: async e => {
        const sid = e.target.value;
        e.target.value = '';
        if (!sid) return;
        const pObj = personas.find(p => p.speaker_id === sid);
        try {
          const r = await api('/v1/molo/speakers/enroll', {
            method: 'POST',
            body: { speaker_id: sid, ids: [s.id], display_name: pObj?.display_name || sid, relation: pObj?.relation || 'other', persona_note: pObj?.persona_note || '' },
          });
          s.who = sid;
          toast(`已将此句录入「${pObj?.display_name || sid}」声纹（累计 ${Number(r.seconds || 0).toFixed(1)}s），正在自动重标近 7 天对话！`);
          refreshSample(s);
        } catch (err) {
          toast('录入声纹失败：' + (err.message || err) + '（请选一句 ≥2 秒的清晰说话）');
        }
      },
    }, [h('option', { value: '' }, '+ 录给谁…'), ...personas.map(p => h('option', { value: p.speaker_id }, p.display_name))]) : null;
    const ta = h('textarea', { class: 'fix', rows: 1, value: c.fixed || s.text, spellcheck: false,
      oninput: e => { e.target.style.height = 'auto'; e.target.style.height = e.target.scrollHeight + 'px'; },
      onkeydown: e => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); e.target.blur(); } if (e.key === 'Escape') { e.target.value = c.fixed || s.text; e.target.blur(); } },
      onblur: async e => {
        const v = e.target.value.trim();
        if (!v || v === (c.fixed || s.text)) return;
        if (await setCheck(s, v === s.text ? { fixed: '', verdict: 'ok' } : { fixed: v, verdict: 'bad' })) { refreshSample(s); advance(s); }
      } });
    requestAnimationFrame(() => { ta.style.height = 'auto'; ta.style.height = ta.scrollHeight + 'px'; });
    const v = s.variants || {}, names = { firered: '另一个模型', denoise: '降噪后' };
    const card = h('div', { class: `sample ${st}`, tabIndex: 0, 'data-sid': s.id },
      h('div', { class: 'sh' },
        h('button', { class: 'play', title: '听这一句（空格）', onclick: e => { e.stopPropagation(); toggle(s.id); } }),
        h('span', { class: 'when' }, clock(s.t, true)), h('i', { class: 'g ' + grade, title: { clear: '听得清', low: '拿不准', unclear: '听不清', pending: '还没复核' }[grade] }),
        s.lvl != null ? h('span', { class: 'sub', title: '人声多响' }, `${Math.round(s.lvl)} dB`) : null,
        h('button', { class: 'who' + (who === 'me' ? ' me' : who ? ' other' : '') + (c.fixed_who ? ' sure' : ''),
          title: c.fixed_who ? '你确认过的。点一下换成另一边' : '机器认的，还没确认。点一下改成另一边',
          onclick: act({ fixed_who: who === 'me' ? 'other' : 'me' }) }, whoLabel + (c.fixed_who ? ' ✓' : '')),
        enrollSel,
        h('span', { class: 'sp' }),
        h('button', { class: 'ok' + (st === 'ok' ? ' on' : ''), title: '对的（Y）', onclick: act(st === 'ok' ? { verdict: '' } : { verdict: 'ok', fixed: '' }, st !== 'ok') }, '✓'),
        h('button', { class: 'no' + (st === 'bad' ? ' on' : ''), title: '不对，再把字改对（N）',
          onclick: async () => { if (await setCheck(s, st === 'bad' ? { verdict: '', fixed: '' } : { verdict: 'bad' })) { refreshSample(s); if (st !== 'bad') document.querySelector(`.sample[data-sid="${s.id}"] textarea`)?.focus(); } } }, '✗')),
      waveBox(s),
      ta,
      Object.keys(names).some(k => v[k] != null) ? h('div', { class: 'vars' },
        Object.entries(names).map(([k, n]) => v[k] == null ? null : h('div', { class: 'var' + (c.pick === k ? ' on' : '') },
          h('span', { class: 'vn' }, n), h('span', { class: 'vt' }, v[k] || '（什么都没听出来）'),
          h('button', { class: 'chipbtn sm', onclick: act(c.pick === k ? { pick: '' } : { pick: k, fixed: v[k] && v[k] !== s.text ? v[k] : '', verdict: v[k] === s.text ? 'ok' : 'bad' }, c.pick !== k) }, c.pick === k ? '已选' : '这个对'))),
        h('div', { class: 'varfoot' },
          h('button', { class: 'link sm' + (c.pick === 'qwen' ? ' on' : ''), onclick: act({ pick: 'qwen', verdict: 'ok', fixed: '' }, true) }, '原来的对'),
          h('button', { class: 'link sm' + (c.pick === 'none' ? ' on' : ''), onclick: act({ pick: 'none', verdict: 'bad' }) }, '都不对'))) : null);
    if (waves.get(s.id)?.ws?.isPlaying()) card.querySelector('.play').classList.add('playing');
    return card;
  }

  /** 卡片上的键盘：空格 播放 · Y 对 · N 不对 · ↓ ↑ 换一句。 */
  function sampleKeys(e) {
    const card = document.activeElement?.closest?.('.sample');
    if (!card || isTyping()) return false;
    const id = Number(card.dataset.sid), s = (state.block?.samples || []).find(x => x.id === id);
    if (!s) return false;
    const k = e.key.toLowerCase();
    if (k === ' ') { toggle(id); return true; }
    if (k === 'y' || k === 'enter') { card.querySelector('.ok:not(.on)')?.click() ?? advance(s); return true; }
    if (k === 'n') { card.querySelector('.no')?.click(); return true; }
    if (k === 'arrowdown' || k === 'arrowup') {
      const sib = k === 'arrowdown' ? card.nextElementSibling : card.previousElementSibling;
      if (sib?.classList.contains('sample')) { sib.focus({ preventScroll: true }); sib.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); }
      return true;
    }
    return false;
  }

  // =====================================================================
  // 分析：按场景看准不准
  // =====================================================================
  async function scenesView() {
    show(shell('scenes', null, h('main', { class: 'page' }, h('p', { class: 'boot' }, '正在算…'))));
    let o;
    try { o = state.scenes = await api('/v1/scenes'); } catch (e) { return state.authed && show(shell('scenes', null, h('main', { class: 'page' }, h('p', { class: 'boot' }, e.message)))); }
    const G = o.groups, agreeT = o.agree.same + o.agree.diff;
    const stat = (v, k) => h('div', { class: 'stat' }, h('div', { class: 'v' }, v), h('div', { class: 'k' }, k));
    const table = (rows, first, color) => rows.length ? h('div', { class: 'tbl' }, h('table', {},
      h('thead', {}, h('tr', {}, [first, '标了多久', '句子', '听得清', '听不清', '你核对的', '主要原因'].map(x => h('th', {}, x)))),
      h('tbody', {}, rows.map(([name, g]) => h('tr', {},
        h('td', {}, color ? h('i', { class: 'dot', style: `--c:${sceneColor(name)}` }) : null, name || '（没填）'), h('td', {}, hours(g.ms)), h('td', {}, g.n),
        h('td', {}, g.clear == null ? '–' : bar(g.clear, 'clear')), h('td', {}, g.unclear == null ? '–' : bar(g.unclear, 'unclear')),
        h('td', {}, g.chk_n ? `${g.chk_ok}/${g.chk_n} 全对` + (g.cer != null ? ` · 错 ${g.cer}% 字` : '') : '–'),
        h('td', { class: 'wrap' }, g.causes.join('、') || '–')))))) : h('p', { class: 'empty' }, '还没有标注。');
    const bar = (v, cls) => h('span', { class: 'pbar' }, h('span', { class: 'tr' }, h('i', { class: cls, style: `width:${v}%` })), h('span', {}, `${v}%`));
    const sortG = obj => Object.entries(obj || {}).sort((a, b) => b[1].ms - a[1].ms);
    const picks = o.picks || {}, pickN = Object.values(picks).reduce((s, v) => s + v, 0);
    const teach = h('button', { class: 'btn', disabled: o.me_checked.seconds < 10, onclick: async e => {
      e.target.disabled = true;
      try { const r = await api('/v1/teach', { method: 'POST' }); toast(`教好了：用了 ${r.sentences} 句、${Math.round(r.seconds)} 秒。正在把以前的句子重新认一遍是谁说的`); }
      catch (x) { toast(x.message); e.target.disabled = false; }
    } }, '用这些句子补教我的声音');
    show(shell('scenes', null, h('main', { class: 'page' },
      h('h1', {}, '分析'), h('p', { class: 'sub lead' }, '你标的场景是答案。这里看每种场景下转写准不准、为什么不准，以及机器猜场景猜得怎么样。'),
      h('div', { class: 'stats4' },
        stat(hours(o.labeled_ms), `标了（录了 ${hours(o.recorded_ms)}，覆盖 ${pct(o.labeled_ms, o.recorded_ms)}%）`),
        stat(`${o.checks} 句`, '你核对过的'),
        stat(agreeT ? `${pct(o.agree.same, agreeT)}%` : '–', agreeT ? `机器猜的场景和你一致（比了 ${hours(agreeT)}）` : '机器猜场景：还没有能比的'),
        stat(o.features[1] ? `${o.features[0] - o.features[1]}/${o.features[0]}` : '都算好了', '句子的声音特征')),
      h('h2', {}, '按场景'), table(sortG(G.scene), '场景', true),
      h('h2', {}, '按吊坠戴在哪'), h('p', { class: 'sub' }, '同样的场景，戴在衣服外和衣服里差多少，看这张表。'), table(sortG(G.wear).map(([k, g]) => [wearName(k) || '（没填）', g]), '戴在'),
      h('h2', {}, '按周围有什么'), table(sortG(G.env), '周围'),
      h('div', { class: 'two' },
        h('div', { class: 'card' }, h('h3', {}, '换个办法有没有用'),
          pickN ? h('div', { class: 'picks' }, [['qwen', '原来的对'], ['firered', '另一个模型对'], ['denoise', '降噪后对'], ['none', '都不对']].map(([k, n]) =>
            h('div', {}, h('span', {}, n), bar(pct(picks[k] || 0, pickN), k === 'qwen' ? 'clear' : k === 'none' ? 'unclear' : 'low'), h('b', {}, picks[k] || 0))))
            : h('p', { class: 'sub' }, '在标注里点「试试别的办法」，再选哪个对，这里就会告诉你降噪、换模型到底有没有用。'),
          h('p', { class: 'sub' }, `参考：你平时清楚的话，人声约 ${o.ref.lvl} dB，比底噪高 ${o.ref.snr} dB；吊坠敞开时（11-24 在家）高频约 ${o.ref.hf} dB。`)),
        h('div', { class: 'card' }, h('h3', {}, '认人'),
          h('p', {}, `核对时你确认「是我」的句子：${o.me_checked.n} 句、${o.me_checked.seconds} 秒。`),
          h('p', { class: 'sub' }, (o.voice_seconds != null ? `现在它凭 ${Math.round(o.voice_seconds)} 秒的样本认你。` : '现在还没教过你的声音。') + '样本少的时候，同事的话常被标成「我」。确认是你的句子攒够 10 秒，就能拿来补教，再把以前的句子重新认一遍。'),
          teach)),
      h('div', { class: 'foot' }, h('a', { class: 'btn ghost', href: '/v1/export', download: '' }, '导出全部标注（JSON）'),
        h('span', { class: 'sub' }, '每条标注带着那段时间的句子、声音特征、准不准、你的核对；私密的不带句子。')))));
  }

  // =====================================================================
  // 总览（含 Molo 四段式实时同步与转写看板）
  // =====================================================================
  function buildMoloCard(o, onRefresh) {
    const t = o.days[o.today] || {}, st = o.status || {}, ps = st.phone_sync || null;
    const fmtMdHm = ms => {
      if (ms == null) return '';
      const d = new Date(ms);
      const p2 = n => String(n).padStart(2, '0');
      return `${p2(d.getMonth() + 1)}-${p2(d.getDate())} ${p2(d.getHours())}:${p2(d.getMinutes())}`;
    };
    const ago = st.last_received_ms ? o.now_ms - st.last_received_ms : null;
    const hbAge = st.worker_heartbeat_ms ? Math.max(0, Math.round((o.now_ms - st.worker_heartbeat_ms) / 1000)) : null;
    const pendChunks = st.pending_chunks || 0, pendMs = st.pending_ms || 0;
    const failedChunks = st.failed_chunks || 0, retryChunks = st.retrying_chunks || 0, drafts = st.drafts || 0;
    const rebuilding = Boolean(st.rebuild_running);
    const recToday = t.recorded_ms || 0, pendToday = t.pending_ms || 0, pendTodayChunks = t.pending_chunks || 0;
    const doneToday = Math.max(0, recToday - pendToday);
    const todayPct = recToday > 0 ? Math.min(100, Math.max(0, Math.round(doneToday / recToday * 100))) : 0;

    const psFresh = ps && ps.freshness === 'fresh';
    const psStale = ps && ps.freshness === 'stale';
    const psUploadLive = ps && (ps.upload_freshness === 'fresh' || ps.freshness === 'fresh');
    const psPend = psUploadLive ? (ps.pending_chunks || 0) : null;
    const psPendMs = psUploadLive ? (ps.pending_ms || 0) : null;
    const psInitializing = psFresh && ps.recording_state === 'initializing';
    const psHasErr = psFresh && (Boolean(ps.storage_error) || (ps.failed_chunks || 0) > 0 || ps.recording_state === 'storage_error');

    let badgeTxt = '手机与 Mac 已全部同步定稿', badgeCls = 'good';
    if (!st.asr_ok || failedChunks > 0 || st.worker_last_error || psHasErr) {
      badgeTxt = failedChunks > 0 ? `Mac 异常 · 失败 ${failedChunks} 包` : !st.asr_ok ? '转写服务离线' : psHasErr ? '手机端存储/上传异常' : '后台重试中';
      badgeCls = 'bad';
    } else if (rebuilding) {
      badgeTxt = '重转任务运行中'; badgeCls = 'warn';
    } else if (psInitializing) {
      badgeTxt = '手机端正在初始化本地队列'; badgeCls = 'warn';
    } else if (psPend != null && psPend > 0) {
      badgeTxt = `手机补传中 · 剩 ${psPend} 包（${dur(psPendMs)}）`; badgeCls = 'warn';
    } else if (pendChunks > 0) {
      badgeTxt = `Mac 排队转写中 · 全局剩 ${dur(pendMs)}`; badgeCls = 'warn';
    } else if (drafts > 0) {
      badgeTxt = `待二次定稿 · ${drafts} 句`; badgeCls = 'warn';
    } else if (hbAge != null && hbAge > 30) {
      badgeTxt = `Worker 心跳滞后（${hbAge}s）`; badgeCls = 'warn';
    } else if (!psFresh) {
      badgeTxt = psStale ? 'Mac 队列已清空 · 手机状态滞后' : 'Mac 队列已清空 · 手机状态未知'; badgeCls = 'warn';
    }

    const hasErr = Boolean(st.worker_last_error);
    const etaTxt = !st.asr_ok
      ? '转写服务离线，恢复后自动继续'
      : failedChunks > 0
        ? `存在 ${failedChunks} 个失败包，需检查日志`
        : hasErr
          ? '后台存在异常，重试恢复中'
          : retryChunks > 0
            ? `有 ${retryChunks} 个包退避重试中，暂不估算耗时`
            : rebuilding
              ? '正在执行历史重转，排队暂挂'
              : st.eta_min_low != null && st.eta_min_high != null
                ? `预计还需 ${st.eta_min_low === st.eta_min_high ? st.eta_min_low : `${st.eta_min_low}–${st.eta_min_high}`} 分钟${st.realtime_x ? `（近期 ${st.realtime_x}× 实时）` : ''}`
                : pendChunks > 0 ? '正在估算剩余耗时…' : '当前队列已清空';

    const syncAudioMs = (psFresh && ps.uploading_start_ms) || st.last_received_audio_start_ms || st.last_audio_ms;
    const s1State = psFresh && ps.recording_state === 'recording'
      ? `录音中${ps.pendant_battery != null ? ` · ${ps.pendant_battery}%` : ''}`
      : psFresh && ps.recording_state === 'paused' ? '已暂停'
        : ago != null && ago < 90000 ? '正在收包' : '空闲/离线';
    const s1Cls = (psFresh && ps.recording_state === 'recording') || (ago != null && ago < 90000) ? 'good' : (psFresh && ps.recording_state === 'disconnected' ? 'bad' : '');
    const s1 = h('div', { class: 'molo-step' },
      h('div', { class: 'st-top' }, h('span', {}, '① 吊坠与音频接收'), h('span', { class: s1Cls }, s1State)),
      h('div', { class: 'st-val' }, syncAudioMs ? `同步至 ${fmtMdHm(syncAudioMs)}` : '尚未收到音频'),
      h('div', { class: 'st-sub' }, ago == null ? '等待首次收包' : `今日已收 ${recToday ? hours(recToday) : '0'} · 最近收包 ${dur(ago)}前（${clock(st.last_received_ms, true)}）`));

    let s2Right = '状态未知', s2Cls = 'warn', s2Val = '手机未上报或已离线', s2Sub = '安装新版 Molo App 并连上家里 Wi-Fi 后将实时显示手机待传量。';
    if (ps) {
      const pAge = ps.progress_age_sec != null ? ps.progress_age_sec : ps.age_sec;
      const ageTxt = pAge < 60 ? `${pAge} 秒前更新` : `${Math.round(pAge / 60)} 分钟前更新`;
      if (ps.freshness === 'offline' && !psUploadLive) {
        s2Right = '手机离线/滞后'; s2Cls = 'warn';
        s2Val = `上次已知剩 ${ps.pending_chunks} 包（${dur(ps.pending_ms)}）`;
        s2Sub = `${ageTxt} · 手机离家或未连接，当前积压未知（不视作已清空）。`;
      } else if (psInitializing) {
        s2Right = '初始化中'; s2Cls = 'warn';
        s2Val = '手机正在扫描本地缓存队列';
        s2Sub = `${ageTxt} · 扫描完成前暂不判定手机已清空。`;
      } else if (psHasErr) {
        s2Right = '手机异常'; s2Cls = 'bad';
        s2Val = ps.storage_error ? `写盘异常：${ps.storage_error}` : (ps.failed_chunks > 0 ? `隔离异常包 ${ps.failed_chunks} 个` : '手机存储状态异常');
        s2Sub = `${ageTxt} · 待传 ${ps.pending_chunks} 包（${dur(ps.pending_ms)}）`;
      } else if (psUploadLive && ps.pending_chunks > 0) {
        s2Right = ps.upload_freshness === 'fresh' ? '正在补传' : '状态略滞后'; s2Cls = 'warn';
        s2Val = `手机剩 ${ps.pending_chunks} 包（${dur(ps.pending_ms)}）`;
        s2Sub = `${ageTxt}${ps.oldest_pending_start_ms ? ` · 最早待传 ${fmtMdHm(ps.oldest_pending_start_ms)}` : ''} · 确认落盘后才删`;
      } else if (!psFresh) {
        s2Right = '手机状态滞后'; s2Cls = 'warn';
        s2Val = `上次完整状态剩 ${ps.pending_chunks} 包（${dur(ps.pending_ms)}）`;
        s2Sub = `完整心跳已超 2 分钟未更新，暂不判定手机已清空。`;
      } else {
        s2Right = '手机已清空'; s2Cls = 'good';
        s2Val = '待传 0 包 · 已全部传到 Mac';
        s2Sub = `${ageTxt}${ps.last_acked_end_ms ? ` · 已确认至 ${fmtMdHm(ps.last_acked_end_ms)}` : ''} · 定位待传 ${ps.track_pending || 0}`;
      }
    }
    const s2 = h('div', { class: 'molo-step' },
      h('div', { class: 'st-top' }, h('span', {}, '② 手机上传到 Mac'), h('span', { class: s2Cls }, s2Right)),
      h('div', { class: 'st-val' }, s2Val),
      h('div', { class: 'st-sub' }, s2Sub));

    let s3Right = '100%', s3PctWidth = 100, s3Val = `今日已转 ${t.sentences || 0} 句`, barCls = '';
    if (failedChunks > 0 || !st.asr_ok || hasErr) {
      s3Right = failedChunks > 0 || !st.asr_ok ? '异常' : '重试中';
      barCls = 'bad'; s3PctWidth = Math.min(92, Math.max(8, todayPct));
      s3Val = failedChunks > 0 ? `失败 ${failedChunks} 包待处理` : !st.asr_ok ? '转写服务离线' : '后台异常重试中';
    } else if (rebuilding) {
      s3Right = '重转中'; barCls = 'busy'; s3PctWidth = Math.min(92, Math.max(15, todayPct));
      s3Val = '历史重转执行中';
    } else if (pendChunks > 0) {
      s3Right = recToday > 0 ? `今日 ${todayPct}%` : '补传中';
      barCls = 'busy'; s3PctWidth = recToday > 0 ? Math.min(96, Math.max(4, todayPct)) : 15;
      s3Val = pendTodayChunks < pendChunks
        ? `全局剩 ${pendChunks} 包（含历史 ${pendChunks - pendTodayChunks} 包）`
        : `剩余 ${pendChunks} 包（${dur(pendMs)}）`;
    } else if (recToday === 0) {
      s3Right = '空闲'; s3PctWidth = 0; s3Val = '今日暂无待转音频';
    }

    const s3 = h('div', { class: 'molo-step' },
      h('div', { class: 'st-top' }, h('span', {}, '③ Mac 后台转写'), h('span', { class: badgeCls }, s3Right)),
      h('div', { class: 'molo-bar' }, h('i', { class: barCls, style: `width:${s3PctWidth}%` })),
      h('div', { class: 'st-val' }, s3Val),
      h('div', { class: 'st-sub' }, `${etaTxt} · 处理中 ${st.processing_chunks || 0} / 缓冲 ${st.buffered_chunks || 0} / 初稿 ${drafts}${retryChunks ? ` / 重试 ${retryChunks}` : ''}${failedChunks ? ` / 失败 ${failedChunks}` : ''}`));

    const todayFailed = t.failed_chunks || 0;
    const phoneBlocksToday = !psFresh || psInitializing || (psPend != null && psPend > 0) || psHasErr;
    const s4Ready = Boolean(t.review_ready) && !rebuilding && failedChunks === 0 && st.asr_ok && !hasErr && !phoneBlocksToday;
    const s4Badge = !st.asr_ok ? '转写服务离线' : rebuilding ? '等待重转完成' : todayFailed > 0 ? '今日异常阻断' : failedChunks > 0 ? '历史异常待查' : hasErr ? '后台重试中' : psHasErr ? '手机异常待查' : psInitializing ? '等手机初始化' : (psPend != null && psPend > 0) ? '等手机传完' : !psFresh ? '待确认手机状态' : s4Ready ? '数据已就绪' : '等待转写定稿';
    const s4Cls = (!st.asr_ok || failedChunks > 0 || hasErr || psHasErr) ? 'bad' : s4Ready ? 'good' : 'warn';
    const s4Val = !st.asr_ok ? '等待转写服务恢复' : rebuilding ? '历史重转中，暂不复盘' : todayFailed > 0 ? `今日异常 ${todayFailed} 包` : failedChunks > 0 ? `历史队列异常 ${failedChunks} 包` : hasErr ? '后台存在异常，重试恢复中' : psHasErr ? '手机存在未解决异常包' : psInitializing ? '手机正在扫描本地缓存' : (psPend != null && psPend > 0) ? `手机尚有 ${dur(psPendMs)} 未上传` : !psFresh ? 'Mac 今日已转，手机状态未知' : s4Ready ? '手机与 Mac 均已定稿' : `今日待转 ${pendTodayChunks} 包 / 初稿 ${t.drafts || 0} 句`;
    const s4 = h('div', { class: 'molo-step' },
      h('div', { class: 'st-top' }, h('span', {}, '④ 复盘与提醒'), h('span', { class: s4Cls }, s4Badge)),
      h('div', { class: 'st-val' }, s4Val),
      h('div', { class: 'st-sub' }, '两段式复盘引擎（工作复盘 + 睡前沟通/待办）将在 Phase 1B 接入并自动通过 Bark 推送。'));

    const recent3 = [shift(o.today, -2), shift(o.today, -1), o.today].map((d, idx) => {
      const v = o.days[d] || {};
      const lbl = idx === 2 ? '今天' : idx === 1 ? '昨天' : '前天';
      const rec = v.recorded_ms || 0, sent = v.sentences || 0, dPend = v.pending_chunks || 0, dFail = v.failed_chunks || 0, dDraft = v.drafts || 0;
      const dayStartMs = dparse(d).getTime(), dayEndMs = dayStartMs + 86400000;
      const phonePendingThisDay = psUploadLive && ps.pending_chunks > 0 && (ps.oldest_pending_start_ms == null || (ps.oldest_pending_start_ms < dayEndMs && (ps.newest_pending_end_ms == null || ps.newest_pending_end_ms > dayStartMs)));
      let tag = '无录音', cls = '';
      if (dFail > 0) { tag = `异常 ${dFail} 包`; cls = 'bad'; }
      else if (psHasErr) { tag = '手机异常'; cls = 'bad'; }
      else if (psInitializing) { tag = '手机初始化'; cls = 'warn'; }
      else if (phonePendingThisDay) { tag = '手机补传中'; cls = 'warn'; }
      else if (dPend > 0) { tag = `转写中(${dPend})`; cls = 'warn'; }
      else if (dDraft > 0) { tag = `待定稿(${dDraft})`; cls = 'warn'; }
      else if (rec > 0 || sent > 0) { tag = (!psFresh || v.review_ready === false) ? 'Mac 已转' : '已定稿'; cls = (!psFresh || v.review_ready === false) ? 'warn' : 'good'; }
      return h('a', { class: 'molo-day', href: `#/day/${d}` },
        h('div', {}, h('b', {}, `${lbl} ${d.slice(5)}`), h('div', { class: 'd-meta' }, rec || sent ? `${rec ? hours(rec) : '0'} · ${sent} 句` : '暂无数据')),
        h('span', { class: `d-tag ${cls}` }, tag));
    });

    return h('section', { class: 'card molo-card' },
      h('div', { class: 'molo-head' },
        h('h2', {}, 'Molo · 实时同步与转写进度'),
        h('span', { class: `molo-badge ${badgeCls}` }, badgeTxt)),
      h('div', { class: 'molo-steps' }, s1, s2, s3, s4),
      h('div', { class: 'molo-days' }, ...recent3),
      h('div', { class: 'molo-foot' },
        h('span', {}, `最后刷新 ${clock(o.now_ms, true)}${hbAge != null ? ` · Worker 心跳 ${hbAge}s 前` : ''}${st.worker_last_error ? ` · 最近异常：${st.worker_last_error}` : ''}`),
        h('button', { class: 'btn ghost', style: 'padding:4px 10px;font-size:12px', onclick: onRefresh }, '立即刷新')));
  }

  async function overviewView(silent = false) {
    if (silent && overviewActiveGen !== 0 && overviewActiveGen === overviewGen) return;
    const gen = ++overviewGen;
    overviewActiveGen = gen;
    if (!silent) show(shell('overview', null, h('main', { class: 'page' }, h('p', { class: 'boot' }, '正在读…'))));
    let o;
    try { o = await api('/v1/overview?days=30', { deferAuth: true }); }
    catch (e) {
      if (overviewActiveGen === gen) overviewActiveGen = 0;
      if (e.status === 401) {
        if (gen === overviewGen) { state.authed = false; render(); }
        return;
      }
      if (!silent && gen === overviewGen && state.authed && route().view === 'overview') {
        show(shell('overview', null, h('main', { class: 'page' }, h('p', { class: 'boot' }, e.message))));
      }
      return;
    }
    if (overviewActiveGen === gen) overviewActiveGen = 0;
    if (gen !== overviewGen || !state.authed || route().view !== 'overview') return;
    const t = o.days[o.today] || {}, st = o.status, snd = t.sound_ms || {};
    const stat = (v, k) => h('div', { class: 'stat' }, h('div', { class: 'v' }, v), h('div', { class: 'k' }, k));
    const list = []; for (let i = 29; i >= 0; i--) list.push(shift(o.today, -i));
    const tot = d => { const s = o.days[d]?.sound_ms; return Math.max(s ? KINDS.reduce((a, [k]) => a + (s[k] || 0), 0) : 0, o.days[d]?.recorded_ms || 0); };
    const max = Math.max(1, ...list.map(tot));
    const chart = h('div', { class: 'chart' }, list.map(d => {
      const s = o.days[d]?.sound_ms, rec = tot(d);
      const parts = s ? KINDS.map(([k]) => s[k] ? h('span', { class: 'k-' + k, style: `height:${(s[k] / max * 100).toFixed(2)}%` }) : null) : rec ? [h('span', { class: 'k-quiet', style: `height:${(rec / max * 100).toFixed(2)}%` })] : [];
      return h('a', { href: `#/day/${d}`, title: `${dname(d)}　录了 ${rec ? dur(rec) : '0'}　${o.days[d]?.sentences || 0} 句` }, parts);
    }));
    const xs = h('div', { class: 'chart-x' }, list.map(d => { const x = dparse(d); return h('span', { class: x.getDay() % 6 === 0 ? 'wk' : '' }, x.getDate() === 1 ? `${x.getMonth() + 1}月` : x.getDate()); }));
    const rows = Object.keys(o.days).sort().reverse().filter(d => o.days[d].recorded_ms || o.days[d].sentences).map(d => {
      const v = o.days[d], s = v.sound_ms || {};
      return h('tr', { onclick: () => go(`#/day/${d}`) },
        h('td', {}, dname(d)), h('td', {}, v.recorded_ms ? hours(v.recorded_ms) : '–'), h('td', {}, v.sentences || '–'), h('td', {}, v.sentences ? `${pct(v.unclear || 0, v.sentences)}%` : '–'),
        h('td', {}, Math.round(((s.speech || 0) + (s.mixed || 0)) / 60000) + ' 分'), h('td', {}, Math.round((s.music || 0) / 60000) + ' 分'),
        h('td', {}, v.labeled_ms ? hours(v.labeled_ms) : '–'));
    });
    const kv = (k, v, cls) => h('div', {}, h('span', {}, k), h('span', { class: cls || '' }, v));
    const ago = st.last_received_ms ? o.now_ms - st.last_received_ms : null;
    const moloCard = buildMoloCard(o, () => overviewView(true));
    show(shell('overview', null, h('main', { class: 'page' },
      h('h1', {}, '今天'), h('p', { class: 'sub lead' }, dname(o.today) + (ago == null ? '' : ago < 90000 ? ' · 最近在收包' : ` · 最后一次收到声音是 ${dur(ago)}前`)),
      moloCard,
      h('div', { class: 'stats4' }, stat(t.recorded_ms ? hours(t.recorded_ms) : '0', '录了'), stat(`${t.sentences || 0} 句`, `其中听不清 ${t.unclear || 0}`),
        stat(`${Math.round(((snd.speech || 0) + (snd.mixed || 0)) / 60000)} 分`, '有人声'), stat(t.labeled_ms ? hours(t.labeled_ms) : '0', '已标注')),
      h('h2', {}, '最近 30 天'), h('div', { class: 'card' }, h('div', { class: 'legend' }, KINDS.map(([k, n]) => h('span', {}, h('i', { class: 'k-' + k }), n))), chart, xs),
      rows.length ? h('div', { class: 'tbl', style: 'margin-top:18px' }, h('table', {}, h('thead', {}, h('tr', {}, ['日期', '录了', '句子', '听不清', '人声', '音乐', '已标注'].map(x => h('th', {}, x)))), h('tbody', {}, rows))) : null,
      h('h2', {}, '家里这台电脑'), h('div', { class: 'card kv' },
        kv('转写服务', st.asr_ok ? '正常' : '连不上', st.asr_ok ? 'good' : 'bad'), kv('认得我的声音', st.me ? '认得' : '还没教', st.me ? '' : 'bad'),
        kv('异步队列待转', `${st.pending_chunks || 0} 包（${dur(st.pending_ms || 0)}）`, (st.failed_chunks || 0) > 0 ? 'bad' : ''),
        kv('还没整理的初稿', `${st.drafts} 句`), kv('原始声音', `${size(st.audio_bytes)}${st.retain_days ? `（留 ${st.retain_days} 天）` : '（一直留）'}`),
        kv('数据库', size(st.db_bytes)), kv('磁盘还剩', size(st.disk_free)), kv('配对的手机', `${st.devices} 台`), kv('服务版本', `${st.version} · 已运行 ${dur(st.uptime_s * 1000)}`)))));
    clearInterval(refreshTimer);
    const ps = st.phone_sync || null;
    const busy = (st.pending_chunks || 0) > 0 || (st.drafts || 0) > 0 || st.rebuild_running || (ps && (ps.freshness === 'fresh' || ps.upload_freshness === 'fresh') && (ps.pending_chunks || 0) > 0);
    refreshTimer = setInterval(() => {
      if (state.authed && route().view === 'overview' && !document.hidden) overviewView(true);
    }, busy ? 5000 : 30000);
  }

  // =====================================================================
  // 复盘与经验（Phase 1C：一页式分类复盘 + 手动补跑 + 场景标记 + 周月汇总 + 全量经验库 + 人物画像）
  // =====================================================================
  let reviewSubTab = 'daily';       // 'daily' | 'periodic' | 'playbook' | 'speakers'
  let reviewDailyType = 'work';     // 'work' | 'life' | 'todos' | 'marks'
  let reviewModelTab = 'primary';   // 'primary' | 'gemini'
  let reviewPeriodicType = 'weekly';
  let reviewPlaybookCat = 'work';   // 'inbox' | 'work' | 'social' | 'relationship'
  let reviewSelectedDate = null;
  let reviewToast = '';
  let reviewEditingCardId = null;
  let reviewEditingSpeaker = null;
  let reviewJobPollTimer = null;

  const genIdem = prefix => `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
  const MARK_TAGS = [
    ['meeting', '开会 / 评审'],
    ['one_on_one', '1对1 汇报/沟通'],
    ['social', '关键社交 / 饭局'],
    ['relationship', '亲密关系 / 深聊'],
    ['entertainment', '娱乐 / 刷视频（复盘过滤）'],
    ['idea', '灵感 / 个人备忘'],
    ['travel', '出差 / 休假 / 加班'],
    ['custom', '自定义标记'],
  ];
  const MARK_TAG_MAP = Object.fromEntries(MARK_TAGS);
  const SPEAKER_RELS = [
    ['partner', '亲密伴侣'],
    ['direct_boss', '直系领导'],
    ['exec_boss', '公司高层'],
    ['colleague', '同事'],
    ['client', '客户 / 供应商'],
    ['friend', '朋友'],
    ['family', '家人'],
    ['other', '其他'],
  ];
  const SPEAKER_REL_MAP = Object.fromEntries([['self', '本人'], ...SPEAKER_RELS]);

  function hhmmFromMs(ms) {
    if (!ms) return '';
    const d = new Date(ms);
    return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
  }
  function msFromDateHHMM(dateStr, hhmm) {
    const [h, m] = String(hhmm || '09:00').split(':').map(x => parseInt(x, 10) || 0);
    const [Y, M, D] = dateStr.split('-').map(x => parseInt(x, 10));
    return new Date(Y, M - 1, D, h, m, 0, 0).getTime();
  }

  async function reviewsView(routeDate = null) {
    dropCalendar();
    if (reviewJobPollTimer) { clearTimeout(reviewJobPollTimer); reviewJobPollTimer = null; }
    if (routeDate) reviewSelectedDate = routeDate;
    show(shell('reviews', null, h('div', { class: 'page molo-rev' }, h('p', { class: 'boot' }, '正在加载 Molo 复盘与成长中心…'))));

    let listData, pbData, jobsData, periodicData = { periodic: [] }, speakersData = { personas: [] };
    try {
      const reqs = [
        api('/v1/molo/reviews?limit=30'),
        api('/v1/molo/playbooks'),
        api('/v1/molo/jobs'),
      ];
      if (reviewSubTab === 'periodic') reqs.push(api(`/v1/molo/periodic?type=${encodeURIComponent(reviewPeriodicType)}`));
      if (reviewSubTab === 'speakers') reqs.push(api('/v1/molo/speakers'));
      const res = await Promise.all(reqs);
      listData = res[0]; pbData = res[1]; jobsData = res[2];
      if (reviewSubTab === 'periodic') periodicData = res[3] || { periodic: [] };
      if (reviewSubTab === 'speakers') speakersData = res[3] || { personas: [] };
    } catch (e) {
      return show(shell('reviews', null, h('div', { class: 'page molo-rev' }, h('p', { class: 'err' }, '加载失败：' + e.message))));
    }

    const reviews = listData.reviews || [];
    const pb = pbData.playbooks || { work: [], social: [], relationship: [], relationship_inbox: [] };
    const inboxCount = (pb.relationship_inbox || []).length;
    const jobs = jobsData.jobs || [];
    const runningJobs = jobs.filter(j => j.status === 'running');
    if (runningJobs.length) {
      reviewJobPollTimer = setTimeout(() => { if (route().view === 'reviews') reviewsView(reviewSelectedDate); }, 4500);
    }

    const todayStr = today();
    if (!reviewSelectedDate) reviewSelectedDate = reviews.length ? reviews[0].date : todayStr;

    let detail = null;
    let dayMarks = [];
    if (reviewSubTab === 'daily' && reviewSelectedDate) {
      try {
        detail = await api(`/v1/molo/review?date=${encodeURIComponent(reviewSelectedDate)}`);
        dayMarks = detail.context_marks || [];
      } catch (_) {
        detail = null;
        try {
          const mkRes = await api(`/v1/molo/marks?date=${encodeURIComponent(reviewSelectedDate)}`);
          dayMarks = mkRes.marks || [];
        } catch (__) { dayMarks = []; }
      }
    }

    const pendingIdemKeys = window.__moloIdemKeys || (window.__moloIdemKeys = new Map());
    const getOrCreateIdem = (prefix, id, action, version) => {
      const k = `${prefix}:${id}:${action}:${version}`;
      if (!pendingIdemKeys.has(k)) pendingIdemKeys.set(k, genIdem(prefix));
      return { cacheKey: k, idemKey: pendingIdemKeys.get(k) };
    };

    const doTodoAction = async (td, action, btn) => {
      btn.disabled = true;
      const { cacheKey, idemKey } = getOrCreateIdem('todo', td.todo_id, action, td.version);
      try {
        const res = await api('/v1/molo/todos/action', {
          method: 'POST',
          body: { todo_id: td.todo_id, action, version: td.version, idempotency_key: idemKey },
        });
        pendingIdemKeys.delete(cacheKey);
        reviewToast = res.message || (action === 'promote' ? '已秒速写入明早 07:30 iCloud 提醒' : '已撤销提醒');
      } catch (e) {
        if (e && e.status && e.status >= 400 && e.status < 500) pendingIdemKeys.delete(cacheKey);
        reviewToast = '操作失败：' + e.message;
      }
      reviewsView(reviewSelectedDate);
    };

    const doPlaybookAction = async (card, action, btn, edits = null) => {
      if (btn) btn.disabled = true;
      const { cacheKey, idemKey } = getOrCreateIdem('pb', card.card_id, action, card.version);
      try {
        const body = { card_id: card.card_id, action, version: card.version, idempotency_key: idemKey };
        if (edits) body.edits = edits;
        await api('/v1/molo/playbooks/action', { method: 'POST', body });
        pendingIdemKeys.delete(cacheKey);
        reviewEditingCardId = null;
        reviewToast = action === 'approve' ? '已认可并写入经验库' : action === 'edit' ? '已保存修改并同步 iCloud' : '已从经验库删除';
      } catch (e) {
        if (e && e.status && e.status >= 400 && e.status < 500) pendingIdemKeys.delete(cacheKey);
        reviewToast = '操作失败：' + e.message;
      }
      reviewsView(reviewSelectedDate);
    };

    const doRerun = async (dateStr, stage, btn) => {
      if (btn) btn.disabled = true;
      try {
        const res = await api('/v1/molo/reviews/rerun', { method: 'POST', body: { date: dateStr, stage } });
        reviewToast = res.already_running
          ? `${dateStr}（${stage}）正在后台补跑中，完成后会自动刷新…`
          : `已触发 ${dateStr}（${stage}）后台补跑，完成后将自动刷新页面！`;
      } catch (e) {
        reviewToast = '触发补跑失败：' + e.message;
      }
      reviewsView(reviewSelectedDate);
    };

    const doGeneratePeriodic = async (ptype, dateStr, btn) => {
      if (btn) btn.disabled = true;
      try {
        await api('/v1/molo/periodic/generate', { method: 'POST', body: { period_type: ptype, date: dateStr } });
        reviewToast = `已开始生成 ${ptype === 'weekly' ? '周' : '月'}复盘（基于 ${dateStr} 所在周期），完成后自动刷新…`;
      } catch (e) {
        reviewToast = '触发周期汇总失败：' + e.message;
      }
      reviewsView(reviewSelectedDate);
    };

    const subTabBtn = (key, label) => h('button', {
      class: 'molo-seg' + (reviewSubTab === key ? ' on' : ''),
      onclick: () => { reviewSubTab = key; reviewToast = ''; reviewsView(reviewSelectedDate); },
    }, label);

    const renderListBullets = items => {
      const arr = (items || []).filter(Boolean);
      if (!arr.length) return h('p', { class: 'muted' }, '（无）');
      return h('ul', { class: 'molo-ul' }, arr.map(x => h('li', {}, typeof x === 'string' ? x : JSON.stringify(x))));
    };

    const renderSecondOpinionPanel = (so, dateStr, stageKey) => {
      if (!so || so.status === 'disabled' || so.status === 'skipped') {
        return h('div', { class: 'molo-so muted' }, '未启用 Gemini 第二视角');
      }
      if (so.status === 'skipped_failover') {
        const rerunBtn = h('button', { class: 'btn molo-act ghost' }, '用 Codex 补跑对比');
        rerunBtn.onclick = () => doRerun(dateStr, stageKey, rerunBtn);
        return h('div', { class: 'molo-so' },
          h('p', { class: 'muted' }, so.note || '主复盘已由 Gemini 自动兜底完成。'),
          rerunBtn);
      }
      if (so.status !== 'done') {
        const rerunBtn = h('button', { class: 'btn molo-act' }, '立即补跑双视角');
        rerunBtn.onclick = () => doRerun(dateStr, stageKey, rerunBtn);
        return h('div', { class: 'molo-so' },
          h('p', { class: 'molo-warn' }, `Gemini 第二视角状态：${so.status === 'deferred_quota' ? '额度顺延，可手动立即补跑' : so.status}`),
          rerunBtn);
      }
      const phrasings = (so.better_phrasings || []).map(p => h('div', { class: 'molo-phrase' },
        p.original ? h('div', { class: 'muted' }, `原话：「${p.original}」`) : null,
        p.suggested ? h('div', {}, `更圆滑说法：「${p.suggested}」`) : null,
        p.why ? h('div', { class: 'muted' }, `原因：${p.why}`) : null));
      return h('div', { class: 'molo-so' },
        h('div', { class: 'molo-so-hd' }, `Gemini 第二视角（${so._model || 'gemini-4-neon-high'}）`),
        so.blind_spots?.length ? h('div', {}, h('b', {}, '盲点与另一种解读'), renderListBullets(so.blind_spots)) : null,
        phrasings.length ? h('div', {}, h('b', {}, '高情商替代话术'), ...phrasings) : null,
        so.long_term_takeaway ? h('div', { class: 'molo-takeaway' }, `长期成长建议：${so.long_term_takeaway}`) : null);
    };

    const renderStageSingleView = (title, stObj, kind, stageKey) => {
      const rerunBtn = h('button', { class: 'btn molo-act ghost' }, '立即补跑 / 重算');
      rerunBtn.onclick = () => doRerun(reviewSelectedDate, stageKey, rerunBtn);
      if (!stObj || stObj.status === 'pending') {
        return h('div', { class: 'card molo-stage' },
          h('div', { class: 'molo-stage-hd' }, h('h3', {}, title), rerunBtn),
          h('p', { class: 'muted' }, '尚未生成（等待区间音频与转写定稿，或点击右上角立即手动触发）'));
      }
      if (stObj.status === 'empty') {
        return h('div', { class: 'card molo-stage' },
          h('div', { class: 'molo-stage-hd' }, h('h3', {}, title), rerunBtn),
          h('p', { class: 'muted' }, '该时段无有效对话记录'));
      }
      if (stObj.status === 'deferred_quota' || stObj.status === 'failed_retryable' || stObj.status === 'failed_permanent' || stObj.status === 'blocked') {
        const primaryBtn = h('button', { class: 'btn molo-act' }, '立即补跑');
        primaryBtn.onclick = () => doRerun(reviewSelectedDate, stageKey, primaryBtn);
        return h('div', { class: 'card molo-stage' },
          h('div', { class: 'molo-stage-hd' }, h('h3', {}, title), primaryBtn),
          h('p', { class: 'molo-warn' }, `当前状态：${stObj.status === 'deferred_quota' ? '额度受限已顺延（开启互备后将自动切换另一模型，也可点此立即补跑）' : stObj.status}`));
      }
      const p = stObj.primary || {};
      const blocks = [];
      if (p._failover_from) {
        blocks.push(h('p', { class: 'molo-pill good' }, `主模型限流，已自动切换 ${p._model || 'Gemini'} 兜底生成（未扣主模型额度）`));
      }
      if (kind === 'work') {
        if (p.headline) blocks.push(h('p', { class: 'molo-lead' }, p.headline));
        if (p.highlights?.length) blocks.push(h('h4', {}, '核心推进'), renderListBullets(p.highlights));
        if (p.tech_and_project?.length) blocks.push(h('h4', {}, '技术 / 项目管理'), renderListBullets(p.tech_and_project));
        if (p.communication_and_org?.length) blocks.push(h('h4', {}, '沟通与跨部门协同'), renderListBullets(p.communication_and_org));
        if (p.growth_insights?.length) blocks.push(h('h4', {}, '个人成长洞察'), renderListBullets(p.growth_insights));
      } else {
        if (p.life_headline) blocks.push(h('p', { class: 'molo-lead' }, p.life_headline));
        if (p.highlights?.length) blocks.push(h('h4', {}, '要点'), renderListBullets(p.highlights));
        if (p.work_supplement?.length) blocks.push(h('h4', {}, '晚间工作补充'), renderListBullets(p.work_supplement));
        if (p.relationship_coach?.length) {
          blocks.push(h('h4', {}, '亲密关系沟通教练'), ...p.relationship_coach.map(c => (typeof c === 'object' && c)
            ? h('div', { class: 'molo-coach' },
                c.scene ? h('b', {}, c.scene) : null,
                c.quote ? h('div', { class: 'muted' }, `原话：「${c.quote}」`) : null,
                c.needs ? h('div', {}, `双方需求：${c.needs}`) : null,
                c.better_phrasing ? h('div', {}, `下次可换说法：「${c.better_phrasing}」`) : null)
            : h('div', { class: 'molo-coach' }, String(c))));
        }
        if (p.social_playbook?.length) blocks.push(h('h4', {}, '社交与向上表达'), renderListBullets(p.social_playbook));
        if (p.growth_insights?.length) blocks.push(h('h4', {}, '个人成长洞察'), renderListBullets(p.growth_insights));
      }
      const hasSo = stObj.second_opinion && stObj.second_opinion.status === 'done';
      const switchBar = h('div', { class: 'molo-chips', style: 'margin:8px 0 12px' },
        h('button', {
          class: 'molo-chip' + (reviewModelTab === 'primary' ? ' on' : ''),
          onclick: () => { reviewModelTab = 'primary'; reviewsView(reviewSelectedDate); },
        }, `主视角 (${p._model || 'Codex'})`),
        h('button', {
          class: 'molo-chip' + (reviewModelTab === 'gemini' ? ' on' : ''),
          onclick: () => { reviewModelTab = 'gemini'; reviewsView(reviewSelectedDate); },
        }, `Gemini 第二视角${hasSo ? ' ✦' : ''}`));

      return h('div', { class: 'card molo-stage' },
        h('div', { class: 'molo-stage-hd' },
          h('h3', {}, title),
          h('div', { class: 'molo-btn-row' },
            stObj.tail_confidence === 'provisional_tail' ? h('span', { class: 'molo-pill warn' }, '暂定尾包') : null,
            rerunBtn)),
        switchBar,
        reviewModelTab === 'primary' ? h('div', {}, ...blocks) : renderSecondOpinionPanel(stObj.second_opinion, reviewSelectedDate, stageKey));
    };

    const renderTodosCard = todos => {
      const arr = todos || [];
      if (!arr.length) return h('div', { class: 'card molo-stage' }, h('h3', {}, '次日 07:30 提醒与候选待办'), h('p', { class: 'muted' }, '今日暂无提取到的待办事项'));
      const statusLabel = {
        synced: '已入 07:30 提醒',
        candidate: '待确认候选',
        syncing: '同步中',
        revoked: '已撤销',
        failed: '待重试',
        skipped_past: '已过期跳过',
        disabled: '提醒已关闭',
        stale: '原话已变更',
        conflict_manual_edit: '手机已手动修改',
        conflict_duplicate_tags: '存在重复提醒冲突',
        needs_recheck_source_changed: '来源原话已变化，请核对',
      };
      return h('div', { class: 'card molo-stage' },
        h('h3', {}, `次日 07:30 提醒与候选待办（共 ${arr.length} 条）`),
        ...arr.map(td => {
          const actions = [];
          if (td.status === 'candidate' || td.status === 'revoked' || td.status === 'failed') {
            const b = h('button', { class: 'btn molo-act' }, '加入 07:30 提醒');
            b.onclick = () => doTodoAction(td, 'promote', b);
            actions.push(b);
          } else if (td.status === 'synced' || td.status === 'needs_recheck_source_changed') {
            const b = h('button', { class: 'btn molo-act ghost' }, '撤销提醒');
            b.onclick = () => doTodoAction(td, 'revoke', b);
            actions.push(b);
          }
          const bad = td.status.startsWith('conflict_') || td.status === 'needs_recheck_source_changed' || td.status === 'failed';
          return h('div', { class: 'molo-todo' + (bad ? ' conflict' : '') },
            h('div', { class: 'molo-todo-main' },
              h('div', { class: 'molo-todo-top' },
                h('span', { class: 'molo-pill ' + (td.status === 'synced' ? 'good' : bad ? 'warn' : '') }, statusLabel[td.status] || td.status),
                h('span', { class: 'muted' }, `${td.due_date || ''} ${td.due_time || '07:30'} · ${td.category === 'work' ? '工作' : '生活'}`)),
              h('div', { class: 'molo-todo-title' }, td.title),
              td.source_quote ? h('div', { class: 'muted molo-quote' }, `原话：「${td.source_quote}」`) : null,
              td.conflict_reason ? h('div', { class: 'molo-warn' }, `提示：${td.conflict_reason}`) : null),
            h('div', { class: 'molo-todo-acts' }, ...actions));
        }));
    };

    const renderMarksPanel = () => {
      const tagSel = h('select', { class: 'molo-inp' }, MARK_TAGS.map(([k, lbl]) => h('option', { value: k }, lbl)));
      const locInp = h('input', { class: 'molo-inp', type: 'text', placeholder: '地点（如：办公室 / 会议室 / 家里）' });
      const startInp = h('input', { class: 'molo-inp', type: 'time', value: '09:30' });
      const endInp = h('input', { class: 'molo-inp', type: 'time', value: '11:00' });
      const titleInp = h('input', { class: 'molo-inp', type: 'text', placeholder: '场景/会议主题（如：电热合金数据平台评审会）' });
      const noteInp = h('textarea', { class: 'molo-inp', rows: 2, placeholder: '补充上下文：关键参会人、讨论核心、你希望 AI 重点关注什么…' });
      const exclChk = h('input', { type: 'checkbox' });
      tagSel.onchange = () => { exclChk.checked = (tagSel.value === 'entertainment'); };
      const saveBtn = h('button', { class: 'btn molo-act' }, '保存场景标记');
      saveBtn.onclick = async () => {
        saveBtn.disabled = true;
        try {
          await api('/v1/molo/marks', {
            method: 'POST',
            body: {
              date: reviewSelectedDate,
              start_ms: msFromDateHHMM(reviewSelectedDate, startInp.value),
              end_ms: endInp.value ? msFromDateHHMM(reviewSelectedDate, endInp.value) : null,
              tag: tagSel.value,
              location: locInp.value.trim(),
              title: titleInp.value.trim(),
              note: noteInp.value.trim(),
              exclude_from_review: exclChk.checked,
              source: 'web',
            },
          });
          reviewToast = '已保存场景标记！点击「立即补跑」即可结合新上下文重新总结。';
        } catch (e) {
          reviewToast = '保存失败：' + e.message;
        }
        reviewsView(reviewSelectedDate);
      };
      const rerunDayBtn = h('button', { class: 'btn molo-act ghost' }, '按最新标记重跑当天复盘');
      rerunDayBtn.onclick = () => doRerun(reviewSelectedDate, 'both', rerunDayBtn);

      return h('div', {},
        h('div', { class: 'card molo-stage' },
          h('div', { class: 'molo-stage-hd' }, h('h3', {}, `为 ${reviewSelectedDate} 添加场景 / 会议上下文`), rerunDayBtn),
          h('div', { class: 'molo-form-grid' },
            h('label', {}, '类型', tagSel),
            h('label', {}, '地点（选填）', locInp),
            h('label', {}, '开始时间', startInp),
            h('label', {}, '结束时间', endInp)),
          h('div', { class: 'molo-form-row' }, titleInp),
          h('div', { class: 'molo-form-row' }, noteInp),
          h('div', { class: 'molo-stage-hd', style: 'margin-top:8px' },
            h('label', { class: 'muted', style: 'display:flex;align-items:center;gap:6px;font-size:13px' }, exclChk, '复盘时过滤忽略此时间段（省 Token，适合刷视频/娱乐）'),
            saveBtn)),
        h('div', { class: 'card molo-stage' },
          h('h3', {}, `当天已保存的场景标记（${dayMarks.length}）`),
          dayMarks.length
            ? h('div', {}, ...dayMarks.map(m => {
                const delBtn = h('button', { class: 'btn molo-act ghost' }, '删除');
                delBtn.onclick = async () => {
                  delBtn.disabled = true;
                  try {
                    await api('/v1/molo/marks/delete', { method: 'POST', body: { mark_id: m.mark_id } });
                    reviewToast = '已删除场景标记';
                  } catch (e) { reviewToast = '删除失败：' + e.message; }
                  reviewsView(reviewSelectedDate);
                };
                const span = m.end_ms ? `${hhmmFromMs(m.start_ms)}–${hhmmFromMs(m.end_ms)}` : hhmmFromMs(m.start_ms);
                return h('div', { class: 'molo-todo' },
                  h('div', { class: 'molo-todo-main' },
                    h('div', { class: 'molo-todo-top' },
                      h('span', { class: 'molo-pill ' + (m.exclude_from_review ? 'warn' : 'good') }, MARK_TAG_MAP[m.tag] || m.tag),
                      h('span', { class: 'muted' }, `${span}${m.location ? ' · ' + m.location : ''}${m.exclude_from_review ? ' · 复盘自动忽略' : ''}`)),
                    h('div', { class: 'molo-todo-title' }, m.title || '（无标题）'),
                    m.note ? h('div', { class: 'muted molo-quote' }, m.note) : null),
                  h('div', { class: 'molo-todo-acts' }, delBtn));
              }))
            : h('p', { class: 'muted' }, '当天暂无手动标记。添加了会议主题或娱乐过滤后，AI 复盘将更精准。')));
    };

    const renderPlaybookSection = () => {
      const catBtn = (k, label, cnt) => h('button', {
        class: 'molo-chip' + (reviewPlaybookCat === k ? ' on' : ''),
        onclick: () => { reviewPlaybookCat = k; reviewEditingCardId = null; reviewsView(reviewSelectedDate); },
      }, `${label} (${cnt})`);
      const cards = reviewPlaybookCat === 'inbox' ? (pb.relationship_inbox || []) : (pb[reviewPlaybookCat] || []);
      return h('div', {},
        h('div', { class: 'molo-chips' },
          catBtn('inbox', '待审批', inboxCount),
          catBtn('work', '工作经验', (pb.work || []).length),
          catBtn('social', '社交秘诀', (pb.social || []).length),
          catBtn('relationship', '亲密关系', (pb.relationship || []).length)),
        cards.length
          ? h('div', {}, ...cards.map(c => {
              if (reviewEditingCardId === c.card_id) {
                const tInp = h('input', { class: 'molo-inp', value: c.title || '' });
                const iInp = h('textarea', { class: 'molo-inp', rows: 2 }, c.insight || '');
                const rInp = h('input', { class: 'molo-inp', value: c.actionable_rule || '', placeholder: '可执行准则' });
                const cSel = h('select', { class: 'molo-inp' },
                  [['work', '工作经验'], ['social', '社交秘诀'], ['relationship', '亲密关系']].map(([k, l]) =>
                    h('option', { value: k, selected: c.display_category === k }, l)));
                const saveB = h('button', { class: 'btn molo-act' }, '保存');
                const cancelB = h('button', { class: 'btn molo-act ghost' }, '取消');
                saveB.onclick = () => doPlaybookAction(c, 'edit', saveB, {
                  title: tInp.value, insight: iInp.value, actionable_rule: rInp.value, display_category: cSel.value,
                });
                cancelB.onclick = () => { reviewEditingCardId = null; reviewsView(reviewSelectedDate); };
                return h('div', { class: 'card molo-stage' },
                  h('h3', {}, '编辑经验卡片'),
                  h('div', { class: 'molo-form-row' }, tInp),
                  h('div', { class: 'molo-form-row' }, iInp),
                  h('div', { class: 'molo-form-row' }, rInp),
                  h('div', { class: 'molo-form-row' }, cSel),
                  h('div', { class: 'molo-btn-row' }, saveB, cancelB));
              }
              const btns = [];
              if (c.status === 'pending') {
                const okBtn = h('button', { class: 'btn molo-act' }, '认可入库');
                okBtn.onclick = () => doPlaybookAction(c, 'approve', okBtn);
                btns.push(okBtn);
              }
              const editBtn = h('button', { class: 'btn molo-act ghost' }, '编辑');
              editBtn.onclick = () => { reviewEditingCardId = c.card_id; reviewsView(reviewSelectedDate); };
              const delBtn = h('button', { class: 'btn molo-act ghost' }, c.status === 'pending' ? '丢弃' : '删除');
              delBtn.onclick = () => doPlaybookAction(c, 'delete', delBtn);
              btns.push(editBtn, delBtn);
              return h('div', { class: 'card molo-stage' },
                h('div', { class: 'molo-stage-hd' },
                  h('h3', {}, c.title),
                  h('span', { class: 'muted' }, `${c.date}${c.topic ? ' · ' + c.topic : ''}`)),
                h('p', {}, c.insight),
                c.actionable_rule ? h('p', { class: 'molo-lead' }, `准则：${c.actionable_rule}`) : null,
                c.source_quote ? h('p', { class: 'muted molo-quote' }, `原话：「${c.source_quote}」`) : null,
                h('div', { class: 'molo-btn-row' }, ...btns));
            }))
          : h('div', { class: 'card molo-stage' }, h('p', { class: 'muted' }, reviewPlaybookCat === 'inbox' ? '目前没有待审批的经验卡片。' : '该分类暂无经验卡片。')));
    };

    const renderPeriodicSection = () => {
      const items = periodicData.periodic || [];
      const genBtn = h('button', { class: 'btn molo-act' }, reviewPeriodicType === 'weekly' ? '生成本周复盘汇总' : '生成本月复盘汇总');
      genBtn.onclick = () => doGeneratePeriodic(reviewPeriodicType, reviewSelectedDate || todayStr, genBtn);
      return h('div', {},
        h('div', { class: 'molo-stage-hd', style: 'margin-bottom:10px' },
          h('div', { class: 'molo-chips', style: 'margin:0' },
            h('button', { class: 'molo-chip' + (reviewPeriodicType === 'weekly' ? ' on' : ''), onclick: () => { reviewPeriodicType = 'weekly'; reviewsView(reviewSelectedDate); } }, '周复盘'),
            h('button', { class: 'molo-chip' + (reviewPeriodicType === 'monthly' ? ' on' : ''), onclick: () => { reviewPeriodicType = 'monthly'; reviewsView(reviewSelectedDate); } }, '月复盘')),
          genBtn),
        items.length
          ? h('div', {}, ...items.map(it => {
              const s = it.summary || {};
              return h('div', { class: 'card molo-stage' },
                h('div', { class: 'molo-stage-hd' },
                  h('h3', {}, `${it.period_key.split(':').pop()}（${it.start_date} ~ ${it.end_date}）`),
                  h('span', { class: 'muted' }, `${it.model || it.provider}`)),
                s.headline ? h('p', { class: 'molo-lead' }, s.headline) : null,
                s.work_summary?.length ? h('div', {}, h('h4', {}, '工作与研发汇总'), renderListBullets(s.work_summary)) : null,
                s.life_and_social?.length ? h('div', {}, h('h4', {}, '生活与社交观察'), renderListBullets(s.life_and_social)) : null,
                s.recurring_patterns?.length ? h('div', {}, h('h4', {}, '反复出现的模式'), renderListBullets(s.recurring_patterns)) : null,
                s.growth_wins?.length ? h('div', {}, h('h4', {}, '亮点与经验沉淀'), renderListBullets(s.growth_wins)) : null,
                s.next_period_focus?.length ? h('div', {}, h('h4', {}, '下一周期抓手'), renderListBullets(s.next_period_focus)) : null);
            }))
          : h('div', { class: 'card molo-stage' }, h('p', { class: 'muted' }, '暂无已生成的周期汇总，点击右上角按钮即可基于每日复盘一键生成并同步 iCloud Markdown。')));
    };

    const renderSpeakersSection = () => {
      const personas = speakersData.personas || [];
      const ed = reviewEditingSpeaker;
      const nameInp = h('input', { class: 'molo-inp', value: ed ? (ed.display_name || '') : '', placeholder: '称呼（如：女朋友、陶总、杨工）' });
      const idInp = h('input', { class: 'molo-inp', value: ed ? (ed.speaker_id || '') : '', disabled: !!ed, placeholder: '英文ID（选填，如 gf / boss_tao）' });
      const relSel = h('select', { class: 'molo-inp' }, SPEAKER_RELS.map(([k, l]) => h('option', { value: k, selected: ed ? ed.relation === k : false }, l)));
      const noteInp = h('textarea', { class: 'molo-inp', rows: 2, placeholder: '人物画像：性格特点、沟通偏好、关系背景（如：看重结论先行与数据价值 / 下班累了先共情别讲道理）' }, ed ? (ed.persona_note || '') : '');
      const addBtn = h('button', { class: 'btn molo-act' }, ed ? '保存修改' : '保存人物画像');
      const cancelEditBtn = ed ? h('button', { class: 'btn molo-act ghost', onclick: () => { reviewEditingSpeaker = null; reviewsView(reviewSelectedDate); } }, '取消编辑') : null;
      addBtn.onclick = async () => {
        if (!nameInp.value.trim()) { reviewToast = '请填写人物称呼'; return reviewsView(reviewSelectedDate); }
        addBtn.disabled = true;
        try {
          await api('/v1/molo/speakers', {
            method: 'POST',
            body: {
              speaker_id: ed ? ed.speaker_id : idInp.value.trim(),
              display_name: nameInp.value.trim(),
              relation: relSel.value,
              persona_note: noteInp.value.trim(),
            },
          });
          reviewEditingSpeaker = null;
          window.__moloPersonasLoaded = false;
          reviewToast = `已保存「${nameInp.value.trim()}」的人物画像，复盘时将自动带入参考！`;
        } catch (e) { reviewToast = '保存失败：' + e.message; }
        reviewsView(reviewSelectedDate);
      };
      return h('div', {},
        h('div', { class: 'card molo-stage' },
          h('h3', {}, ed ? `正在编辑人物：${ed.display_name}` : '新增 / 更新关键人物画像'),
          h('div', { class: 'molo-form-grid' },
            h('label', {}, '称呼', nameInp),
            h('label', {}, '关系', relSel),
            h('label', {}, 'ID（选填）', idInp)),
          h('div', { class: 'molo-form-row' }, noteInp),
          h('div', { class: 'molo-btn-row' }, addBtn, cancelEditBtn)),
        h('div', { class: 'card molo-stage' },
          h('h3', {}, `已配置的人物与声纹库（${personas.length}）`),
          personas.length
            ? h('div', {}, ...personas.map(p => {
                const editBtn = p.speaker_id !== 'me' ? h('button', { class: 'btn molo-act ghost', onclick: () => { reviewEditingSpeaker = p; reviewsView(reviewSelectedDate); } }, '编辑') : null;
                const delBtn = p.speaker_id !== 'me' ? h('button', { class: 'btn molo-act ghost' }, '删除') : null;
                if (delBtn) delBtn.onclick = async () => {
                  delBtn.disabled = true;
                  try {
                    await api('/v1/molo/speakers/delete', { method: 'POST', body: { speaker_id: p.speaker_id } });
                    if (reviewEditingSpeaker?.speaker_id === p.speaker_id) reviewEditingSpeaker = null;
                    window.__moloPersonasLoaded = false;
                    reviewToast = `已删除人物「${p.display_name}」`;
                  } catch (e) { reviewToast = '删除失败：' + e.message; }
                  reviewsView(reviewSelectedDate);
                };
                return h('div', { class: 'molo-todo' },
                  h('div', { class: 'molo-todo-main' },
                    h('div', { class: 'molo-todo-top' },
                      h('span', { class: 'molo-pill ' + (p.voice_enrolled ? 'good' : '') }, p.voice_enrolled ? `声纹已录 (${Number(p.voice_seconds || 0).toFixed(1)}s)` : '仅画像（待录声纹）'),
                      h('span', { class: 'muted' }, `${SPEAKER_REL_MAP[p.relation] || p.relation} · id: ${p.speaker_id}`)),
                    h('div', { class: 'molo-todo-title' }, p.display_name),
                    p.persona_note ? h('div', { class: 'muted molo-quote' }, p.persona_note) : null),
                  h('div', { class: 'molo-todo-acts' }, editBtn, delBtn));
              }))
            : h('p', { class: 'muted' }, '暂无人物画像。添加伴侣、领导或核心同事后，AI 复盘会结合其画像给出更贴合情境的沟通建议。')));
    };

    const q = listData.quotas || {};
    const qLine = `今日配额：Codex 逻辑 ${q.codex?.logical_used || 0}/5（物理 ${q.codex?.physical_attempted || 0}/30） · Gemini 逻辑 ${q.gemini?.logical_used || 0}/5（物理 ${q.gemini?.physical_attempted || 0}/30）`;
    const recentFailed = jobs.filter(j => j.status === 'failed' && j.finished_ms && (Date.now() - j.finished_ms) < 600000);
    const jobBanner = runningJobs.length
      ? h('div', { class: 'molo-toast' }, `⏳ 后台任务运行中：${runningJobs.map(j => j.label).join('、')}（完成后将自动刷新）`)
      : (recentFailed.length
        ? h('div', { class: 'molo-toast' }, `⚠️ 最近补跑未完成：${recentFailed[0].label} — ${(recentFailed[0].error || '阶段被门禁/配额拦截').slice(0, 140)}`)
        : null);

    let bodyNode;
    if (reviewSubTab === 'periodic') {
      bodyNode = renderPeriodicSection();
    } else if (reviewSubTab === 'playbook') {
      bodyNode = renderPlaybookSection();
    } else if (reviewSubTab === 'speakers') {
      bodyNode = renderSpeakersSection();
    } else {
      const dateItems = reviews.some(r => r.date === todayStr)
        ? reviews
        : [{ date: todayStr, has_gemini: false }, ...reviews];
      const dateChips = h('div', { class: 'molo-chips' }, dateItems.map(r => h('button', {
        class: 'molo-chip' + (r.date === reviewSelectedDate ? ' on' : ''),
        onclick: () => { reviewSelectedDate = r.date; go(`#/reviews/${r.date}`); },
      }, `${r.date.slice(5)}${r.has_gemini ? ' ✦' : ''}`)));

      const stages = detail?.stages || {};
      const todoCount = (detail?.todos || []).length;
      const typeBtn = (k, label) => h('button', {
        class: 'molo-seg small' + (reviewDailyType === k ? ' on' : ''),
        onclick: () => { reviewDailyType = k; reviewsView(reviewSelectedDate); },
      }, label);

      let activeCard;
      if (reviewDailyType === 'work') {
        activeCard = renderStageSingleView('今日工作复盘', stages.work_base, 'work', 'work_base');
      } else if (reviewDailyType === 'life') {
        activeCard = h('div', {},
          renderStageSingleView('今日生活复盘 & 晚间工作补充', stages.evening_base, 'evening', 'evening_base'),
          stages.late_delta && stages.late_delta.status !== 'pending' && stages.late_delta.status !== 'empty'
            ? renderStageSingleView('22:20 后静默补齐', stages.late_delta, 'evening', 'late_delta') : null,
          stages.correction_delta && stages.correction_delta.status !== 'pending' && stages.correction_delta.status !== 'empty'
            ? renderStageSingleView('迟到 / 精修增量纠偏', stages.correction_delta, 'evening', 'correction_delta') : null);
      } else if (reviewDailyType === 'todos') {
        activeCard = renderTodosCard(detail?.todos || []);
      } else {
        activeCard = renderMarksPanel();
      }

      bodyNode = h('div', {},
        dateChips,
        h('div', { class: 'molo-segs molo-typebar' },
          typeBtn('work', '工作复盘'),
          typeBtn('life', '生活复盘'),
          typeBtn('todos', `待办提醒 (${todoCount})`),
          typeBtn('marks', `场景标记 (${dayMarks.length})`)),
        activeCard);
    }

    show(shell('reviews', null, h('div', { class: 'page molo-rev' },
      h('div', { class: 'molo-segs' },
        subTabBtn('daily', '每日复盘'),
        subTabBtn('periodic', '周/月汇总'),
        subTabBtn('playbook', `经验库${inboxCount ? ` (${inboxCount}待审)` : ''}`),
        subTabBtn('speakers', '人物画像')),
      h('p', { class: 'muted molo-quota' }, qLine),
      jobBanner,
      reviewToast ? h('div', { class: 'molo-toast' }, reviewToast) : null,
      bodyNode)));
  }

  // ---------- 快捷键 ----------
  document.addEventListener('keydown', e => {
    if (route().view !== 'day' || !state.day || isTyping() || e.metaKey || e.ctrlKey || e.altKey) return;
    if (sampleKeys(e)) { e.preventDefault(); return; }
    const l = selLabel();
    if ((e.key === '[' || e.key === ']') && state.labels.length) { stepLabel(e.key === ']' ? 1 : -1); return; }
    if (e.key === 'Escape' && state.sel) { select(null); return; }
    if ((e.key === 'Delete' || e.key === 'Backspace') && l) { e.preventDefault(); deleteLabel(l); return; }
    if (e.key === 'ArrowLeft') { go(`#/day/${shift(state.date, -1)}`); return; }
    if (e.key === 'ArrowRight' && state.date !== today()) { go(`#/day/${shift(state.date, 1)}`); return; }
    const n = Number(e.key);
    if (n >= 1 && n <= 9 && state.sel) {
      const learned = (state.vocab.scene || []).map(x => x[0]).filter(x => !PRESETS.some(p => p[0] === x));
      const name = [...PRESETS.map(p => p[0]), ...learned][n - 1];
      if (!name) return;
      if (state.sel.type === 'draft') createLabel({ a: state.sel.a, b: state.sel.b, scene: name, activity: state.sel.sug?.activity || '' });
      else if (l) { l.scene = name; saveLabel(l); syncEvents(); paintPanel(); }
    }
  });

  render();
})();
