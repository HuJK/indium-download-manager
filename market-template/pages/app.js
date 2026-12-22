// The market page: reads lists.json (written by CI) and each signed list, and shows the plugins.
// It only displays; the app verifies signatures and hashes itself. All text goes in with
// textContent, and only http(s) links are made, because index content comes from plugin authors.
'use strict';

const el = (tag, cls, text) => {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = String(text);
  return node;
};
const safeURL = (value) => {
  try {
    const url = new URL(String(value));
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : null;
  } catch { return null; }
};
const link = (href, text) => {
  const url = safeURL(href);
  if (!url) return el('span', null, text);
  const a = el('a', null, text);
  a.href = url;
  a.rel = 'noopener noreferrer';
  return a;
};
const formatSize = (bytes) => bytes >= 1048576 ? `${(bytes / 1048576).toFixed(1)} MB` : `${Math.max(1, Math.round(bytes / 1024))} KB`;

// The same fingerprint the app shows: the first 16 hex digits of SHA-256 over the raw key, in fours.
async function fingerprint(publicKey) {
  try {
    const raw = Uint8Array.from(atob(publicKey), (c) => c.charCodeAt(0));
    if (raw.length !== 32 || !crypto.subtle) return null;
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', raw));
    const hex = [...hash.slice(0, 8)].map((b) => b.toString(16).padStart(2, '0')).join('');
    return hex.match(/.{4}/g).join(' ');
  } catch { return null; }
}

// What it may do, in the words the app uses when it asks. An empty list means it did not ask.
function permissionTags(permissions) {
  const p = permissions || {}, web = p.web || {}, tags = [];
  const hosts = (list) => (list.includes('*') ? '任何網站' : `${list.slice(0, 4).join('、')}${list.length > 4 ? '…' : ''}`);
  const has = (list) => Array.isArray(list) && list.length > 0;
  if (has(p.network)) tags.push(`連線：${hosts(p.network)}`);
  if (has(web.navigate)) tags.push(`開啟網站：${hosts(web.navigate)}`);
  if (has(web.sniff)) tags.push('偵測媒體');
  if (web.script === 'page') tags.push('在網頁自己的環境裡執行程式');
  if (p.cookies === 'read') tags.push('讀取登入資料');
  else if (p.cookies === 'managed') tags.push('使用登入資料（由 app 附上）');
  if (p.transfers) tags.push('在背景下載它指定的任何網址');
  if (p.tasks) tags.push('建立下載任務');
  if (p.storage) tags.push('儲存資料');
  if (has(p.sockets)) tags.push(`連線（Linux）：${p.sockets.join('、')}`);
  return tags;
}

// Opens the app on this plugin (the market screen, with its permissions); the user taps 安裝 there.
// Only markets already added in the app are accepted. Built from fixed parts, not from index text.
function installLink(listURL, plugin) {
  const a = el('a', 'install', '在 Indium 安裝');
  a.href = `indium://install?list=${encodeURIComponent(listURL)}&id=${encodeURIComponent(String(plugin.id))}`;
  return a;
}

function pluginCard(plugin, listURL) {
  const card = el('article', 'card');
  card.dataset.search = [plugin.id, plugin.name, plugin.summary, plugin.author].join(' ').toLowerCase();
  const title = el('h3', null, plugin.name);
  title.append(el('span', 'ver', plugin.version));
  const head = el('div', 'head');
  head.append(title, installLink(listURL, plugin));
  card.append(head, el('p', null, plugin.summary));
  const meta = el('div', 'meta');
  meta.append(`作者：${plugin.author}　`);
  if (plugin.source && plugin.source.repo) {
    const repo = String(plugin.source.repo).replace(/\.git$/, '');
    const commit = String(plugin.source.commit || '');
    const tree = /^https:\/\/github\.com\//.test(repo) && /^[0-9a-f]{40}$/.test(commit) ? `${repo}/tree/${commit}` : repo;
    meta.append(link(tree, plugin.release && plugin.release.closedSource ? '作者的說明' : `原始碼 ${commit.slice(0, 12)}`), '　');
  }
  if (plugin.homepage) meta.append(link(plugin.homepage, '首頁'), '　');
  if (plugin.bundle && plugin.bundle.size) meta.append(formatSize(plugin.bundle.size));
  card.append(meta);
  const tags = el('div', 'tags');
  for (const env of plugin.envs || []) tags.append(el('span', 'tag', `環境：${env}`));
  const release = plugin.release || {};
  if (release.origin === 'build') tags.append(el('span', 'tag', '從原始碼編譯'));
  else if (release.closedSource) tags.append(el('span', 'tag warn', '作者提供的檔案，未公開原始碼'));
  else if (release.verified) tags.append(el('span', 'tag', `作者提供的檔案，已由 ${release.verified.by} 核對原始碼`));
  else tags.append(el('span', 'tag warn', '作者提供的檔案，未核對原始碼'));
  if (plugin.compat) tags.append(el('span', 'tag', plugin.compat.startsWith('gopeed') ? 'Gopeed 擴充' : plugin.compat));
  for (const text of permissionTags(plugin.permissions)) tags.append(el('span', 'tag', text));
  card.append(tags);
  if (plugin.description) {
    const details = el('details');
    details.append(el('summary', null, '說明'), el('p', null, plugin.description));
    card.append(details);
  }
  return card;
}

async function showList(container, list, root) {
  const section = el('section');
  // A page of its own for one list (data-list) has these in its heading.
  if (!container.dataset.list) {
    section.append(el('h2', null, list.title || list.name));
    if (list.description) section.append(el('p', 'muted', list.description));
  }
  const meta = el('div', 'meta');
  section.append(meta);
  container.append(section);
  const print = await fingerprint(list.publicKey);
  const listURL = new URL(list.file, root).href;
  try {
    const response = await fetch(listURL, { cache: 'no-cache' });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const index = await response.json();
    // Delisted plugins stay in the signed list (so apps learn they were pulled) but are not shown.
    const plugins = (index.plugins || []).filter((p) => p.minimumVersion !== 'inf' && p.bundle).sort((a, b) => String(a.name).localeCompare(String(b.name), 'zh-Hant'));
    meta.textContent = [
      `${plugins.length} 個插件`,
      `清單網址：${listURL}`,
      print ? `公鑰指紋：${print}` : null,
      index.generatedAt ? `更新於 ${new Date(index.generatedAt).toLocaleString('zh-TW')}` : null,
    ].filter(Boolean).join('　');
    // The app shows what is there and the key's fingerprint; the user adds it (full build only).
    const add = el('a', null, '加入更新源');
    add.href = `indium://source?url=${encodeURIComponent(`${listURL}#key=${encodeURIComponent(String(list.publicKey))}`)}`;
    meta.append('　', add);
    if (!plugins.length) section.append(el('p', 'muted', '這份清單目前沒有插件。'));
    for (const plugin of plugins) section.append(pluginCard(plugin, listURL));
  } catch (error) {
    meta.textContent = print ? `公鑰指紋：${print}` : '';
    section.append(el('p', 'error', `讀不到 ${list.file}：${error.message}`));
  }
}

// The container may say where lists.json is (data-root) and that only one list is meant (data-list).
async function main() {
  const container = document.getElementById('lists');
  const root = new URL(container.dataset.root || './', location.href);
  try {
    const response = await fetch(new URL('lists.json', root), { cache: 'no-cache' });
    const site = await response.json();
    container.textContent = '';
    const only = container.dataset.list;
    const lists = (site.lists || []).filter((list) => !only || list.name === only);
    if (!only && lists.length === 1) document.getElementById('title').textContent = lists[0].title;
    const home = safeURL(site.homepage), homepage = document.getElementById('homepage');
    if (home && homepage) Object.assign(homepage, { href: home, hidden: false });
    for (const list of lists) await showList(container, list, root);
  } catch (error) {
    container.textContent = '';
    container.append(el('p', 'error', `讀不到 lists.json：${error.message}`));
  }
  document.getElementById('search').addEventListener('input', (event) => {
    const query = event.target.value.trim().toLowerCase();
    for (const card of document.querySelectorAll('.card')) card.hidden = !!query && !card.dataset.search.includes(query);
  });
}

main();
