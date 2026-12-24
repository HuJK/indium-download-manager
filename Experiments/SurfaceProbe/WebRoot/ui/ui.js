'use strict';
// The plugin's own UI page (BrowserDownload's toolbar and tab manager). No window.webkit here:
// it talks to the "operation logic" only by fetch to its own origin, like the design says.
const q = new URLSearchParams(location.search);
const cfg = { layout: q.get('layout') || 'fixed', urlbar: q.get('urlbar') || 'top', vv: q.get('vv') === '1',
  collapse: q.get('collapse') === '1', transition: q.get('transition') !== '0', ovorder: q.get('ovorder') || 'hide-first',
  closeorder: q.get('closeorder') || 'unhide-first' };
document.documentElement.classList.add(cfg.layout);
document.body.classList.add(cfg.layout, cfg.urlbar);
if (cfg.transition) document.body.classList.add('anim');

const $ = (id) => document.getElementById(id);
const now = () => performance.timeOrigin + performance.now();
const surfaceEl = document.querySelector('web-surface');
const state = { tabs: new Map(), order: [], current: -1, editing: false, overview: false, lat: [], shots: [] };

async function api(path, body) {
  const r = await fetch(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });
  return r.json();
}
const cmd = (op, args) => api('/api/cmd', Object.assign({ op }, args || {}));
const log = (what, data) => api('/api/log', Object.assign({ what, t: now() }, data || {})).catch(() => {});

// Events from the logic: a streamed response read line by line (stand-in for server-sent events).
async function events() {
  try {
    const r = await fetch('/api/events');
    const reader = r.body.getReader();
    const dec = new TextDecoder();
    let buf = '';
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += dec.decode(value, { stream: true });
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        if (line) onEvent(JSON.parse(line));
      }
    }
  } catch (e) { log('events-error', { error: String(e) }); }
  setTimeout(events, 500);
}

function onEvent(e) {
  const recv = now();
  if (typeof e.nt === 'number') state.lat.push({ type: e.type, ms: recv - e.nt });
  switch (e.type) {
    case 'tabs':
      state.order = e.tabs.map((t) => t.id);
      state.tabs = new Map(e.tabs.map((t) => [t.id, t]));
      state.current = e.current;
      render();
      break;
    case 'tab':
      state.tabs.set(e.tab.id, e.tab);
      if (!state.order.includes(e.tab.id)) state.order.push(e.tab.id);
      render();
      break;
    case 'newWindow':
      // windows: "tabs": the app already made the page; showing it makes it a tab, closing it blocks it.
      log('newWindow-received', { tab: e.tab, opener: e.opener, lat: recv - e.nt });
      if (window.__declineNext) {
        window.__declineNext = false;
        cmd('close', { tab: e.tab }).then(() => log('newWindow-declined', { tab: e.tab }));
      } else {
        cmd('show', { tab: e.tab }).then(() => log('newWindow-shown', { tab: e.tab, ms: now() - recv }));
      }
      break;
    case 'closed': {
      log('closed-received', { tab: e.tab, lat: recv - e.nt });
      const wasCurrent = state.current === e.tab;
      const back = state.tabs.has(e.opener) ? e.opener : state.order.filter((id) => id !== e.tab).slice(-1)[0];
      cmd('close', { tab: e.tab })
        .then(() => (wasCurrent && back != null ? cmd('show', { tab: back }) : null))
        .then(() => log('closed-handled', { tab: e.tab, showed: wasCurrent ? back : null }));
      break;
    }
    case 'ping':
      fetch('/api/cmd?hop=0', { method: 'POST', body: JSON.stringify({ op: 'pong', id: e.id }) });
      break;
    case 'scroll':
      setCollapsed(e.dir === 'down');
      log('scroll-received', { dir: e.dir, lat: recv - e.nt });
      break;
    default:
      break;
  }
}

function displayURL(u) {
  try {
    const x = new URL(u);
    return x.protocol === 'https:' || x.protocol === 'http:' ? x.host.replace(/^www\./, '') + (x.pathname === '/' ? '' : x.pathname) : u;
  } catch (_) { return u || ''; }
}

function render() {
  const cur = state.tabs.get(state.current);
  $('tabcount').textContent = String(state.order.length);
  $('back').disabled = !(cur && cur.canGoBack);
  $('fwd').disabled = !(cur && cur.canGoForward);
  if (!state.editing) $('url').value = cur ? displayURL(cur.url) : '';
  $('reload').textContent = cur && cur.loading ? '\u2715' : '\u27F3';
  $('progressfill').style.width = cur && cur.loading ? Math.round(cur.progress * 100) + '%' : '0';
  const fav = $('fav');
  if (cur && cur.favicon) {
    if (fav.getAttribute('src') !== cur.favicon) fav.src = cur.favicon;
    fav.hidden = false;
  } else fav.hidden = true;
  if (state.overview) renderGrid();
}

function setCollapsed(on) {
  document.body.classList.toggle('collapsed', !!on);
}

// Tab overview: thumbnails from page.snapshot, drawn in the UI page. The native page is taken
// off the placeholder first because nothing can be drawn over it.
async function openOverview() {
  const t0 = now();
  state.overview = true;
  const shot = await cmd('snapshot', { width: 180 });
  const t1 = now();
  state.shots = shot.tabs || [];
  if (cfg.ovorder === 'draw-first') {
    // Draw the overview under the native page first, hide the page once that frame is on screen.
    $('overview').hidden = false;
    renderGrid();
    await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    surfaceEl.hidden = true;
  } else {
    surfaceEl.hidden = true;
    $('overview').hidden = false;
    renderGrid();
  }
  const imgs = [...document.querySelectorAll('#grid img')];
  await Promise.all(imgs.map((img) => (img.complete ? 0 : new Promise((r) => { img.onload = img.onerror = r; }))));
  const result = { snapshotMs: t1 - t0, totalMs: now() - t0, tabs: state.shots.length,
    perTab: state.shots.map((s) => ({ tab: s.tab, ok: s.ok, ms: s.ms, inWindow: s.inWindow })) };
  $('ovinfo').textContent = `${state.shots.length} tabs, thumbnails ${Math.round(t1 - t0)} ms`;
  log('overview', result);
  return result;
}

async function closeOverview(showTab) {
  state.overview = false;
  if (cfg.closeorder === 'show-first' && showTab != null) {
    // Put the chosen page on the (still hidden) placeholder first, then reveal it.
    await cmd('show', { tab: showTab });
    $('overview').hidden = true;
    surfaceEl.hidden = false;
    return;
  }
  $('overview').hidden = true;
  surfaceEl.hidden = false;
  if (showTab != null) return cmd('show', { tab: showTab });
}

function renderGrid() {
  const grid = $('grid');
  grid.textContent = '';
  for (const id of state.order) {
    const t = state.tabs.get(id) || {};
    const s = state.shots.find((x) => x.tab === id);
    const cell = document.createElement('div');
    cell.className = 'cell' + (id === state.current ? ' current' : '');
    const img = document.createElement('img');
    if (s && s.thumb) img.src = s.thumb;
    const title = document.createElement('div');
    title.className = 't';
    title.textContent = t.title || t.url || ('#' + id);
    const x = document.createElement('button');
    x.className = 'x';
    x.textContent = '\u2715';
    x.addEventListener('click', (ev) => { ev.stopPropagation(); cmd('close', { tab: id }); });
    cell.append(img, title, x);
    cell.addEventListener('click', () => closeOverview(id));
    grid.append(cell);
  }
}

// Toolbar.
$('back').addEventListener('click', () => cmd('back'));
$('fwd').addEventListener('click', () => cmd('forward'));
$('reload').addEventListener('click', () => {
  const cur = state.tabs.get(state.current);
  cmd(cur && cur.loading ? 'stop' : 'reload');
});
$('newtab').addEventListener('click', async () => {
  const r = await cmd('newTab', { url: 'probe://a.test/home.html' });
  await cmd('show', { tab: r.tab });
});
$('tabsbtn').addEventListener('click', () => (state.overview ? closeOverview() : openOverview()));
$('ovdone').addEventListener('click', () => closeOverview());
$('ovnew').addEventListener('click', async () => {
  const r = await cmd('newTab', { url: 'probe://a.test/home.html' });
  closeOverview(r.tab);
});
$('urlform').addEventListener('submit', (ev) => {
  ev.preventDefault();
  cmd('navigate', { url: $('url').value });
  $('url').blur();
});
$('url').addEventListener('focus', () => {
  state.editing = true;
  if (cfg.collapse) { $('suggest').hidden = false; surfaceEl.hidden = true; }
  setTimeout(() => $('url').select(), 0);
});
$('url').addEventListener('blur', () => {
  state.editing = false;
  if (cfg.collapse) { $('suggest').hidden = true; surfaceEl.hidden = state.overview; }
  render();
});

// Bottom URL bar follows the keyboard with visualViewport.
function vvUpdate() {
  const vv = window.visualViewport;
  if (!vv) return;
  const kb = Math.max(0, Math.round(innerHeight - vv.height - vv.offsetTop));
  const root = document.documentElement.style;
  root.setProperty('--kb', kb + 'px');
  root.setProperty('--pb', kb > 0 ? '0px' : 'var(--sab)');
}
if (cfg.vv && cfg.urlbar === 'bottom' && window.visualViewport) {
  visualViewport.addEventListener('resize', vvUpdate);
  visualViewport.addEventListener('scroll', vvUpdate);
}

// A direct third-party image must be blocked by the CSP (favicons have to come through the app).
document.addEventListener('securitypolicyviolation', (e) => log('csp-violation', { uri: e.blockedURI, directive: e.violatedDirective }));

// Hooks for the scripted scenarios.
window.__probe = {
  // performance.now() is coarsened to 1 ms here, so time the whole run and divide.
  benchFetch: async (n, hop) => {
    const t0 = performance.now();
    for (let i = 0; i < n; i++) await fetch('/api/cmd?hop=' + hop, { method: 'POST', body: '{"op":"ping"}' });
    return (performance.now() - t0) / n;
  },
  eventLatency: () => { const l = state.lat; state.lat = []; return l; },
  state: () => ({ tabs: state.order.length, order: state.order, current: state.current, overview: state.overview,
    collapsed: document.body.classList.contains('collapsed'), url: $('url').value, back: !$('back').disabled,
    fwd: !$('fwd').disabled, progress: $('progressfill').style.width, fav: $('fav').hidden ? '' : $('fav').getAttribute('src'),
    tabcount: $('tabcount').textContent }),
  setCollapsed,
  openOverview,
  closeOverview,
  tryExternalImage: (src) => { const i = new Image(); i.src = src; document.body.append(i); },
  click: (id) => $(id).click(),
};

events();
