// The texts are written in English; the program hands over those of locales/<language>.json (indium.texts).
let texts = {};
const t = (english, ...values) => (texts[english] || english).replace(/\{(\d)\}/g, (_, i) => values[i]);
async function translate() {
  const found = await api('texts');
  texts = found.texts;
  document.documentElement.lang = found.language;
  document.title = t(document.title);
  for (const e of document.querySelectorAll('h1, #refresh, #empty, .switch span, .meta')) e.textContent = t(e.textContent);
}

const list = document.getElementById('list');
const empty = document.getElementById('empty');
const error = document.getElementById('error');
const title = document.getElementById('title');

async function api(path) {
  const response = await fetch('/api/' + path);
  const body = await response.json();
  if (!response.ok) throw new Error(body.error || response.statusText);
  return body;
}

function size(bytes) {
  if (!bytes) return '';
  const units = ['B', 'KB', 'MB', 'GB'];
  let n = bytes, i = 0;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i += 1; }
  return `${n.toFixed(i ? 1 : 0)} ${units[i]}`;
}

function row(item) {
  const li = document.createElement('li');
  li.className = item.playing ? 'playing' : '';
  const kind = document.createElement('span');
  kind.className = 'kind';
  kind.textContent = item.media;
  const text = document.createElement('div');
  text.className = 'text';
  const name = document.createElement('div');
  name.className = 'name';
  name.textContent = item.name;
  const meta = document.createElement('div');
  meta.className = 'meta';
  meta.textContent = [item.playing && t('Playing'), new URL(item.url).host, item.type, size(item.size)].filter(Boolean).join(' \u00b7 ');
  text.append(name, meta);
  const button = document.createElement('button');
  button.type = 'button';
  const done = () => { button.textContent = t('Added'); button.disabled = true; };
  if (item.task) done(); else button.textContent = t('Download');
  button.onclick = async () => {
    button.disabled = true;
    try {
      const result = await api('add?ref=' + encodeURIComponent(item.ref));
      if (result.cancelled) { button.disabled = false; return; }
      done();
    } catch (e) {
      button.disabled = false;
      show(e);
    }
  };
  li.append(kind, text, button);
  return li;
}

function show(e) {
  error.textContent = t('Something went wrong: ') + (e && e.message ? e.message : e);
  error.hidden = false;
}

// The switches: `/api/fullscreen` and `/api/mse`.
const switches = ['fullscreen', 'mse'].map((id) => document.getElementById(id));
let switching = false;

for (const box of switches) {
  box.onchange = async () => {
    switching = true;
    try {
      box.checked = (await api(`${box.id}?on=${box.checked ? 1 : 0}`)).on;
    } catch (e) {
      box.checked = !box.checked;
      show(e);
    }
    switching = false;
  };
}

async function refresh() {
  try {
    const { title: page, items, ...states } = await api('media');
    if (!switching) for (const box of switches) box.checked = states[box.id];
    title.textContent = page || t('Media on This Page');
    list.replaceChildren(...items.map(row));
    empty.hidden = items.length > 0;
    error.hidden = true;
  } catch (e) {
    show(e);
  }
}

document.getElementById('refresh').onclick = refresh;
translate().finally(refresh);
// Media found while the panel is open appears too.
setInterval(refresh, 3000);
