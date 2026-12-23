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
  meta.textContent = [new URL(item.url).host, item.type, size(item.size)].filter(Boolean).join(' · ');
  text.append(name, meta);
  const button = document.createElement('button');
  button.type = 'button';
  const done = () => { button.textContent = '已加入'; button.disabled = true; };
  if (item.task) done(); else button.textContent = '下載';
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
  error.textContent = '出錯了：' + (e && e.message ? e.message : e);
  error.hidden = false;
}

const mse = document.getElementById('mse');
const mseSwitch = mse.querySelector('input');
let switching = false;

function showRecording(on) {
  mse.hidden = typeof on !== 'boolean';
  if (!switching) mseSwitch.checked = on === true;
}

mseSwitch.onchange = async () => {
  switching = true;
  try {
    const result = await api('mse?on=' + (mseSwitch.checked ? 1 : 0));
    switching = false;
    showRecording(result.mse);
  } catch (e) {
    switching = false;
    mseSwitch.checked = !mseSwitch.checked;
    show(e);
  }
};

async function refresh() {
  try {
    const { title: page, items, mse } = await api('media');
    showRecording(mse);
    title.textContent = page || '這一頁的媒體';
    list.replaceChildren(...items.map(row));
    empty.hidden = items.length > 0;
    error.hidden = true;
  } catch (e) {
    show(e);
  }
}

document.getElementById('refresh').onclick = refresh;
refresh();
// 面板開著時，新找到的媒體也會出現。
setInterval(refresh, 3000);
