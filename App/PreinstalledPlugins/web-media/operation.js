// Web Media: the app's local proxy sends a `sniff` event when it sees video or audio; this only counts them and fills the panel.
// The requests themselves (cookies, User-Agent, Referer) stay in the app; the plug-in gets a name for each, `ref`.

const added = new Map(); // ref -> the task's id, for "Added" in the panel

async function activeTab() {
  return (await indium.browser.tabs()).find((t) => t.active) || null;
}

// The number on the toolbar button: how much media this page has so far.
async function updateBadge() {
  const tab = await activeTab();
  const count = tab ? (await tab.requests()).length : 0;
  await indium.browser.setBadge('media', count ? String(count) : '');
}

indium.on('sniff', async (e) => { if (e.tab && e.tab.active) await updateBadge(); });
indium.on('navigation', async (e) => { if (e.state === 'committed' && e.tab && e.tab.active) await updateBadge(); }); // another page: count again
indium.on('tabActivated', updateBadge);
indium.on('tabClosed', updateBadge);

function describe(r) {
  let name = '';
  try {
    const path = new URL(r.url).pathname.split('/').filter(Boolean);
    name = decodeURIComponent(path[path.length - 1] || new URL(r.url).host);
  } catch (_) { name = r.url; }
  return {
    ref: r.ref,
    media: r.media,
    url: r.url,
    name,
    type: (r.response && r.response.type) || null,
    size: (r.response && r.response.size) || null,
    playing: r.playing === true,
    task: added.get(r.ref) || null,
  };
}

// Tasks and files are named after the page's title (the user can change it in the new-task window). The ending comes from the address,
// or else from the type the server gives. With neither, or without a title, the app's own name is used (the end of the address).
const endings = ['mp4', 'm4v', 'mov', 'webm', 'mkv', 'avi', '3gp', 'ts', 'mp3', 'm4a', 'aac', 'ogg', 'oga', 'opus', 'flac', 'wav'];
const types = { 'video/quicktime': 'mov', 'video/x-matroska': 'mkv', 'video/mp2t': 'ts', 'video/ogg': 'ogg',
  'audio/mpeg': 'mp3', 'audio/mp4': 'm4a', 'audio/x-m4a': 'm4a' };

function ending(r) {
  if (['hls', 'dash', 'mse'].includes(r.media)) return 'mp4';
  const last = (r.url || '').split(/[?#]/)[0].split('.').pop().toLowerCase();
  if (endings.includes(last)) return last;
  const type = ((r.response && r.response.type) || '').split(';')[0].trim().toLowerCase();
  const kind = types[type] || type.split('/').pop().replace(/^x-/, '');
  return endings.includes(kind) ? kind : null;
}

function named(r, page) {
  const title = Array.from((page || '').replace(/\s+/g, ' ').trim()).slice(0, 100).join('').trim();
  const end = ending(r);
  if (!title) return { files: [{ ref: r.ref }] };
  return { name: title, files: [end ? { ref: r.ref, name: `${title}.${end}` } : { ref: r.ref }] };
}

// Is what a page is about to open a file to download? The app tells what the response's head says, the settings what counts.
function isDownload({ asked, url, response }) {
  if (asked) return true;
  const { attachments, unshowable, largerThan, extensions } = indium.settings;
  if (attachments && response.attachment) return true;
  if (unshowable && !response.canShow) return true;
  if (largerThan > 0 && response.size > largerThan * 1e6) return true;
  const wanted = String(extensions || '').toLowerCase().split(/[\s,;\uFF0C\u3001]+/).map((e) => e.replace(/^\.+/, '')).filter(Boolean);
  const names = [response.name || '', url.split(/[?#]/)[0]].map((n) => n.toLowerCase());
  return wanted.some((e) => names.some((n) => n.endsWith('.' + e)));
}

// No task: the page keeps it. A task the user cancels goes back to the page, too.
indium.on('download', async (e) => {
  if (isDownload(e)) await indium.tasks.create({ files: [{ ref: e.ref }] });
});

// A link another app takes: the user's setting says whether it opens there.
indium.on('openApp', () => indium.settings.openApps);

// A video that goes full screen is the one the user wants: the app asks before it does. Without a task (the user cancelled) it
// goes on into full screen. On until somebody turns it off.
async function watching(on) {
  const now = await indium.browser.detect('fullscreen', on);
  return now === null ? indium.browser.detect('fullscreen', true) : now;
}
watching().catch(() => {}); // before the first page plays anything

indium.on('fullscreen', async (e) => {
  await indium.tasks.create(named(e, e.title));
});

// MSE recording: some pages put their video together themselves, so there is no list to find. When this is on, the app sends
// `mediaSource` as a page is about to play. Making a task moves the page into it to be recorded; without one it plays as usual.
const recording = async (on) => (await indium.browser.record('mse', on)) === true;

indium.on('mediaSource', async (e) => {
  await indium.tasks.create(named({ ref: e.ref, media: 'mse', url: e.url || '' }, e.title));
});

// The switches of the panel: `on` is '1', '0' or missing (only tell).
const asked = (req) => ({ 1: true, 0: false })[new URLSearchParams(req.query || '').get('on')];

indium.operation.onRequest(async (req) => {
  if (req.path === '/api/texts') return { language: indium.language, texts: indium.texts };
  if (req.path === '/api/media') {
    const tab = await activeTab();
    const switches = { mse: await recording(), fullscreen: await watching() };
    if (!tab) return { title: null, items: [], ...switches };
    const items = (await tab.requests()).map(describe);
    // What plays now first, then playlists (HLS, DASH): usually the video the user wants.
    const order = { hls: 0, dash: 1, video: 2, audio: 3 };
    items.sort((a, b) => b.playing - a.playing || (order[a.media] ?? 9) - (order[b.media] ?? 9));
    return { title: tab.title || tab.url, items, ...switches };
  }
  if (req.path === '/api/mse') return { on: await recording(asked(req)) };
  if (req.path === '/api/fullscreen') return { on: await watching(asked(req)) };
  if (req.path === '/api/add') {
    const ref = new URLSearchParams(req.query || '').get('ref');
    if (!ref) return { status: 400, body: { error: 'ref is missing' } };
    const tab = await activeTab();
    const found = tab && (await tab.requests()).find((r) => r.ref === ref);
    const task = await indium.tasks.create(found ? named(found, tab.title) : { files: [{ ref }] });
    if (!task) return { cancelled: true };
    added.set(ref, task.id);
    return { task: task.id };
  }
  return { status: 404, body: { error: 'no such path' } };
});
