// The market page: reads lists.json (written by CI) and each signed list, and shows the plugins.
// It only displays; the app verifies signatures and hashes itself. All text goes in with
// textContent, and only http(s) links are made, because index content comes from plugin authors.
'use strict';

// The texts are written in English; locales/<language>.json next to this file has them in other languages.
// A page written in one language (without data-translate on <html>) keeps this part in it too.
const LANGUAGES = ['en', 'zh-Hant'];
const GAP = '\u3000';
const here = document.currentScript.src;
let texts = {}, language = 'en';
const t = (english, ...values) => (texts[english] || english).replace(/\{(\d)\}/g, (_, i) => values[i]);

async function translate() {
  const page = document.documentElement;
  const own = 'translate' in page.dataset ? navigator.languages || [navigator.language || 'en'] : [page.lang];
  language = bestLanguage(own, LANGUAGES) || 'en';
  if (language !== 'en') {
    try {
      const response = await fetch(new URL(`locales/${language}.json`, here));
      if (response.ok) texts = await response.json(); else language = 'en';
    } catch { language = 'en'; }
  }
  if (!('translate' in page.dataset)) return;
  page.lang = language;
  document.title = t(document.title);
  for (const e of document.querySelectorAll('[data-text]')) e.textContent = t(e.textContent);
  const search = document.getElementById('search');
  search.placeholder = t(search.placeholder);
  search.setAttribute('aria-label', search.placeholder);
}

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
  const hosts = (list) => (list.includes('*') ? t('any website') : `${list.slice(0, 4).join(', ')}${list.length > 4 ? '...' : ''}`);
  const has = (list) => Array.isArray(list) && list.length > 0;
  if (has(p.network)) tags.push(t('Connects to: {0}', hosts(p.network)));
  if (has(web.navigate)) tags.push(t('Opens websites: {0}', hosts(web.navigate)));
  if (has(web.sniff)) tags.push(t('Finds media'));
  if (web.openApps === 'on' || web.openApps === 'event') tags.push(t('Opens other apps'));
  if (web.script === 'page') tags.push(t('Runs code in pages\' own environment'));
  if (p.cookies === 'read') tags.push(t('Reads sign-in data'));
  else if (p.cookies === 'managed') tags.push(t('Uses sign-in data (added by the app)'));
  if (p.tasks) tags.push(t('Makes download tasks'));
  if (p.storage) tags.push(t('Stores data'));
  if (has(p.sockets)) tags.push(t('Connects (Linux): {0}', p.sockets.join(', ')));
  return tags;
}

// Opens the app on this plugin (the market screen, with its permissions); the user taps "Install" there.
// Only markets already added in the app are accepted. Built from fixed parts, not from index text.
function installLink(listURL, plugin) {
  const a = el('a', 'install', t('Install in Indium'));
  a.href = `indium://install?list=${encodeURIComponent(listURL)}&id=${encodeURIComponent(String(plugin.id))}`;
  return a;
}

// A plugin's languages, picked the way the app does (DMCore, LanguageTag): the reader's own in order (the very
// same, the same script, the same language), then the plugin's default, then English, then as it was written.
function tagParts(tag) {
  const [language, ...rest] = String(tag).replace(/_/g, '-').toLowerCase().split('-');
  let script = rest.find((part) => /^[a-z]{4}$/.test(part)) || '';
  const region = rest.find((part) => /^([a-z]{2}|[0-9]{3})$/.test(part)) || '';
  if (language === 'zh' && !script) script = ['tw', 'hk', 'mo'].includes(region) ? 'hant' : 'hans';
  return { language, script, region };
}

function bestLanguage(preferred, available) {
  const known = [...available].sort().map((tag) => ({ tag, ...tagParts(tag) }));
  for (const wanted of preferred.map(tagParts)) {
    const same = known.filter((one) => one.language === wanted.language);
    const script = same.filter((one) => one.script === wanted.script);
    const found = script.find((one) => one.region === wanted.region) || script.find((one) => !one.region) || script[0]
      || same.find((one) => !one.region) || same[0];
    if (found) return found.tag;
  }
  return null;
}

function localized(plugin) {
  const locales = plugin.locales && typeof plugin.locales === 'object' ? plugin.locales : {};
  const all = Object.keys(locales).concat(plugin.language || []);
  const tag = bestLanguage(navigator.languages || [navigator.language || 'en'], all)
    || (plugin.defaultLanguage ? bestLanguage([plugin.defaultLanguage], all) : plugin.language && bestLanguage(['en'], all));
  const texts = (tag && tag !== plugin.language && locales[tag]) || {};
  return { ...plugin, original: [plugin.name, plugin.summary], name: texts.name || plugin.name, summary: texts.summary || plugin.summary, description: texts.description || plugin.description };
}

// The plugin's picture lies next to the list, named by its hash; without one: the first letter of its name.
function pluginIcon(plugin, listURL) {
  const box = el('div', 'icon', [...String(plugin.name)][0]);
  if (!/^icons\/[0-9a-f]{64}\.[a-z]+$/.test(plugin.icon || '')) return box;
  const picture = el('img', 'icon');
  picture.alt = '';
  picture.loading = 'lazy';
  picture.addEventListener('error', () => picture.replaceWith(box));
  picture.src = new URL(plugin.icon, listURL).href;
  return picture;
}

function pluginCard(plugin, listURL) {
  const card = el('article', 'card');
  const names = Object.values(plugin.locales || {}).flatMap((texts) => [texts.name, texts.summary]);
  card.dataset.search = [plugin.id, plugin.name, plugin.summary, plugin.author, ...names, ...plugin.original].join(' ').toLowerCase();
  const title = el('h3', null, plugin.name);
  title.append(el('span', 'ver', plugin.version));
  const head = el('div', 'head');
  head.append(pluginIcon(plugin, listURL), title, installLink(listURL, plugin));
  card.append(head, el('p', null, plugin.summary));
  const meta = el('div', 'meta');
  meta.append(t('Author: {0}', plugin.author), GAP);
  if (plugin.source && plugin.source.repo) {
    const repo = String(plugin.source.repo).replace(/\.git$/, '');
    const commit = String(plugin.source.commit || '');
    const tree = /^https:\/\/github\.com\//.test(repo) && /^[0-9a-f]{40}$/.test(commit) ? `${repo}/tree/${commit}` : repo;
    meta.append(link(tree, plugin.release && plugin.release.closedSource ? t('The author\'s description') : t('Source {0}', commit.slice(0, 12))), GAP);
  }
  if (plugin.homepage) meta.append(link(plugin.homepage, t('Home page')), GAP);
  if (plugin.bundle && plugin.bundle.size) meta.append(formatSize(plugin.bundle.size));
  card.append(meta);
  const tags = el('div', 'tags');
  for (const env of plugin.envs || []) tags.append(el('span', 'tag', t('Environment: {0}', env)));
  if (plugin.type === 'daemon') tags.append(el('span', 'tag', t('Daemon')));
  const release = plugin.release || {};
  if (release.origin === 'build') tags.append(el('span', 'tag', t('Built from source')));
  else if (release.closedSource) tags.append(el('span', 'tag warn', t('The author\'s file; source not public')));
  else if (release.verified) tags.append(el('span', 'tag', t('The author\'s file; checked against the source by {0}', release.verified.by)));
  else tags.append(el('span', 'tag warn', t('The author\'s file; not checked against the source')));
  if (plugin.compat) tags.append(el('span', 'tag', plugin.compat.startsWith('gopeed') ? t('Gopeed extension') : plugin.compat));
  for (const text of permissionTags(plugin.permissions)) tags.append(el('span', 'tag', text));
  card.append(tags);
  if (plugin.description) {
    const details = el('details');
    details.append(el('summary', null, t('Details')), el('p', null, plugin.description));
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
    const plugins = (index.plugins || []).filter((p) => p.minimumVersion !== 'inf' && p.bundle).map(localized).sort((a, b) => String(a.name).localeCompare(String(b.name), language));
    meta.textContent = [
      t('Plug-ins: {0}', plugins.length),
      t('List address: {0}', listURL),
      print ? t('Public key fingerprint: {0}', print) : null,
      index.generatedAt ? t('Updated {0}', new Date(index.generatedAt).toLocaleString(language)) : null,
    ].filter(Boolean).join(GAP);
    // The app shows what is there and the key's fingerprint; the user adds it (full build only).
    const add = el('a', null, t('Add as Update Source'));
    add.href = `indium://source?url=${encodeURIComponent(`${listURL}#key=${encodeURIComponent(String(list.publicKey))}`)}`;
    meta.append(GAP, add);
    if (!plugins.length) section.append(el('p', 'muted', t('There are no plug-ins in this list yet.')));
    for (const plugin of plugins) section.append(pluginCard(plugin, listURL));
  } catch (error) {
    meta.textContent = print ? t('Public key fingerprint: {0}', print) : '';
    section.append(el('p', 'error', t('Couldn\'t read {0}: {1}', list.file, error.message)));
  }
}

// The container may say where lists.json is (data-root) and that only one list is meant (data-list).
async function main() {
  await translate();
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
    container.append(el('p', 'error', t('Couldn\'t read {0}: {1}', 'lists.json', error.message)));
  }
  document.getElementById('search').addEventListener('input', (event) => {
    const query = event.target.value.trim().toLowerCase();
    for (const card of document.querySelectorAll('.card')) card.hidden = !!query && !card.dataset.search.includes(query);
  });
}

main();
