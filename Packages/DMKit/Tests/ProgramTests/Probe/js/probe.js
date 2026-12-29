// The probe in JavaScript, for one task and as a daemon: see ../README.md.
const isDaemon = typeof DAEMON !== 'undefined';
const of = (task) => (isDaemon ? indium.task(task) : indium);

// What a scenario waits for, by task and kind of event.
const waiting = new Map();
const next = (task, kind) => new Promise((resolve) => waiting.set(task + kind, resolve));
const came = (task, kind, value) => {
  const resolve = waiting.get(task + kind);
  waiting.delete(task + kind);
  if (resolve) resolve(value);
};
const refusal = async (work) => { try { await work(); return null; } catch (e) { return e.name; } };
const server = () => indium.settings.server;
const text = (bytes) => new TextDecoder().decode(bytes);

const change = (event) => (event.action ? `action ${event.action}` : event.leftOut ? `leftOut ${event.leftOut}`
  : event.renamed ? `renamed ${event.renamed.from} ${event.renamed.to}` : event.again ? `again ${event.again}` : 'options');

const scenarios = {
  context: async () => ({ api: indium.apiVersion, word: indium.settings.word, languages: indium.languages, language: indium.language, texts: indium.texts }),

  begin: async (t, start) => ({
    files: start.files, kind: start.kind, name: start.name, saved: start.saved, children: start.children, pages: start.pages, choose: start.choose,
    file: start.file, url: start.descriptor.requests[0].url, headers: start.descriptor.requests[0].headers, options: start.descriptor.options,
  }),

  play: async (t, start) => {
    const event = next(start.task, 'priority');
    t.setFileName('film.mkv');
    t.files([{ path: 'film.mkv', size: 100, received: 40, ready: [[0, 40]] }]);
    t.progress({ received: 40, expected: 100, rate: 7, phase: 'half', info: { peers: '3' } });
    return (await event).files;
  },

  // All a task says of its work, and all the user does to it.
  work: async (t, start) => {
    t.stages([{ id: 'get', title: 'Getting', weight: 80 }, { id: 'make', title: 'Making', weight: 20 }]);
    t.fields({ depth: { value: 4, enabled: false, title: 'Deep' } });
    t.files([{ path: 'film.mkv', size: 100, origin: { url: `${server()}/film.mkv`, headers: { 'X-Probe': '1' } } }]);
    t.state('elsewhere');
    const heard = [];
    for (let i = 0; i < 4; i += 1) {
      const event = next(start.task, 'update');
      t.progress({ stage: 'make', fraction: 0.5, uploadRate: 5, phase: `heard ${i}` });
      heard.push(change(await event));
    }
    return { heard, idle: start.idle, again: start.again };
  },

  folder: async (t) => {
    t.fs.writeText('sub/a.txt', 'hello');
    t.fs.appendText('sub/a.txt', ' there');
    t.fs.move('sub/a.txt', 'b.txt');
    const link = await refusal(async () => t.fs.readText('../outside'));
    return { text: t.fs.readText('b.txt'), size: t.fs.size('b.txt'), old: t.fs.exists('sub/a.txt'), outside: link !== null };
  },

  names: async (t) => {
    const { mode, names, forbidden, reserved, maxName } = t.fs.info();
    t.fs.writeText('.config/a.txt', 'dot');
    t.fs.writeText('b.txt', 'one');
    t.files([{ path: '.config/a.txt', size: 3, received: 3 }, { path: 'b.txt', size: 3, received: 3 }]);
    return { colon: (await refusal(async () => t.fs.writeText('a:b', 'x'))) !== null, own: indium.fs.info().mode, mode, names, forbidden, reserved, maxName };
  },

  storage: async () => {
    const before = indium.storage.get('k');
    indium.storage.set('k', 'v');
    const answer = { before, now: indium.storage.get('k'), keys: indium.storage.keys().filter((k) => k === 'k') };
    indium.storage.remove('k');
    return Object.assign(answer, { after: indium.storage.get('k'), full: await refusal(async () => indium.storage.set('full', 'v')) });
  },

  crypto: async () => {
    const { subtle } = crypto, bytes = (n, from = 0) => Uint8Array.from({ length: n }, (_, i) => i + from);
    const hex = (b) => Array.from(new Uint8Array(b), (x) => x.toString(16).padStart(2, '0')).join('');
    const name = async (work) => { try { await work; return null; } catch (e) { return e.name; } };
    const data = bytes(100), answer = { digest: hex(await subtle.digest('SHA-256', data)), empty: hex(await subtle.digest('SHA-1', bytes(0))) };
    const secret = await subtle.importKey('raw', bytes(20, 7), { name: 'HMAC', hash: 'SHA-512' }, false, ['sign']);
    answer.hmac = hex(await subtle.sign('HMAC', secret, data));
    const ways = { cbc: { name: 'AES-CBC', iv: bytes(16, 1) }, ctr: { name: 'AES-CTR', counter: bytes(16).fill(255), length: 32 },
      gcm: { name: 'AES-GCM', iv: bytes(12), additionalData: bytes(3) } };
    for (const [short, way] of Object.entries(ways)) {
      const key = await subtle.importKey('raw', bytes(32, 100), way.name, false, ['encrypt', 'decrypt']), made = await subtle.encrypt(way, key, data);
      answer[short] = [hex(await subtle.digest('SHA-1', made)), hex(await subtle.decrypt(way, key, made)) === hex(data)];
      if (short === 'gcm') { const other = new Uint8Array(made); other[0] ^= 1; answer.altered = await name(subtle.decrypt(way, key, other)); }
    }
    answer.unknown = await name(subtle.digest('MD5', data));
    return answer;
  },

  // Folders of the user's: with the functions of the handle, and with the environment's own.
  handles: async (t) => {
    const work = await t.prompt.folder({ id: 'work', title: 'Work', write: true }), again = await t.prompt.folder({ id: 'work', title: 'Work', write: true });
    const look = await t.prompt.folder({ id: 'look', title: 'Look' }), read = async (path) => text(await work.read(path, 0, 100));
    const answer = { about: [work.kind, work.name, work.writable, look.writable], same: again.id === work.id, mode: (await work.info()).mode };
    answer.list = (await work.list()).map((e) => [e.name, e.folder, e.size ?? null]);
    answer.part = text(await work.read('sub/b.txt', 1, 2));
    await work.write('new/c.txt', 'one');
    await work.write('new/c.txt', 'two', { offset: 3 });
    answer.written = await read('new/c.txt');
    await work.move('a.txt', 'sub/a.txt');
    await work.make('empty');
    answer.errors = [await refusal(() => work.read('none', 0, 1)), await refusal(() => work.read('../out', 0, 1)), await refusal(() => work.read('link', 0, 9)),
      await refusal(() => work.remove('sub')), await refusal(() => work.remove('empty')), await refusal(() => look.write('x', 'x')), await refusal(() => look.remove('r.txt'))];
    const at = await t.fs.mount(work), there = await t.fs.mount(look), { fs } = t;
    const fails = async (act) => { try { await act(); return false; } catch (_) { return true; } };
    fs.writeText(`${at}/native.txt`, 'from inside');
    answer.mounted = { read: fs.readText(`${at}/new/c.txt`), moved: fs.exists(`${at}/sub/a.txt`), back: await read('native.txt'), missing: fs.readText(`${at}/none`) === null,
      look: fs.readText(`${there}/r.txt`), write: await fails(() => fs.writeText(`${there}/x.txt`, 'x')), remove: await fails(() => fs.remove(`${there}/r.txt`)) };
    let link = '';
    try { link = fs.readText(`${at}/link`); } catch (_) { /* no way out */ }
    answer.leaks = String(link).includes('secret');
    await t.fs.unmount(work);
    answer.gone = await fails(() => { if (fs.readText(`${at}/native.txt`) === null) throw new Error('gone'); });
    answer.still = await read('native.txt');
    return answer;
  },

  // What `indium.fs` leaves alone in a folder of the user's.
  keeps: async (t) => {
    const work = await t.prompt.folder({ id: 'work', title: 'Work', write: true }), at = await t.fs.mount(work), { fs } = t;
    const no = (act) => { try { act(); return null; } catch (e) { return e.name; } };
    const answer = { folder: no(() => fs.remove(`${at}/sub`)), all: no(() => fs.remove(at)), over: no(() => fs.move(`${at}/a.txt`, `${at}/sub`)), nothing: no(() => fs.move(`${at}/none`, `${at}/a.txt`)),
      itself: no(() => fs.writeText(at, 'x')), other: no(() => fs.readText('/mnt/d_other/a.txt')), out: no(() => fs.readText(`${at}/../out`)), list: fs.list(at).sort() };
    fs.writeText(`${at}/b.txt`, 'new');
    fs.move(`${at}/b.txt`, `${at}/a.txt`);
    fs.writeText('own/c.txt', 'own');
    fs.move('own/c.txt', `${at}/c.txt`);
    fs.remove('own');
    return Object.assign(answer, { list: answer.list.map((p) => p.slice(at.length)), then: [fs.readText(`${at}/a.txt`), fs.readText(`${at}/c.txt`), fs.exists('own')] });
  },

  // The user takes a folder back.
  lost: async (t, start) => {
    const event = next(start.task, 'priority'), work = await t.prompt.folder({ id: 'work', title: 'Work', write: true }), at = await t.fs.mount(work);
    t.progress({ received: 0, phase: t.fs.readText(`${at}/native.txt`) });
    await event;
    let native = false;
    try { native = t.fs.readText(`${at}/native.txt`) === null; } catch (_) { native = true; }
    return { functions: await refusal(() => work.read('native.txt', 0, 1)), native };
  },

  subtask: async (t, start) => {
    const done = next(start.task, 'finished');
    const child = await t.create({ files: [{ name: 'data.bin', url: server() + '/data.bin' }] });
    const last = await done;
    return { engine: child.engine, first: child.state, same: child.id === last.id, state: last.state, files: last.files };
  },

  refused: async (t) => ({
    scheme: await refusal(() => t.create({ files: [{ url: 'file:///etc/passwd' }] })),
    page: await refusal(() => t.web.open({ url: 'https://elsewhere.test/' })),
    host: await refusal(() => fetch('https://elsewhere.test/')),
  }),

  page: async (t, start) => {
    const message = next(start.task, 'message');
    const page = await t.web.open({ url: 'https://a.test/page' });
    const value = await page.evaluate('return arg.x', { x: [1, 'two'] });
    const event = await message;
    const pages = (await t.web.pages()).length;
    await page.close();
    return { url: page.url, title: page.title, value, data: event.data, from: event.url, mainFrame: event.mainFrame, pages, left: (await t.web.pages()).length };
  },

  ask: async (t) => {
    const form = await t.prompt.form({ title: 'Password', message: 'Which?', fields: [{ name: 'word', title: 'Word', type: 'string' }] });
    const files = await t.prompt.files([{ name: 'a' }, { name: 'b', path: 'sub', size: 3 }, { name: 'c' }]);
    const closed = await t.prompt.form({ title: 'Again', fields: [{ name: 'word', title: 'Word', type: 'string' }] });
    return { form, files: files.map((f) => f.name), closed };
  },

  fetch: async () => {
    const response = await fetch(server() + '/echo?q=1', { method: 'POST', headers: { 'X-Probe': 'yes' }, body: 'body' });
    return { status: response.status, type: response.headers.get('content-type'), body: await response.text() };
  },

  jar: async () => {
    const before = await indium.jar.has('a.test', 'sid');
    await indium.jar.save('mine');
    await indium.jar.clear();
    const cleared = await indium.jar.has('a.test', 'sid');
    await indium.jar.load('mine');
    const list = await indium.jar.list();
    const cookies = await indium.jar.read('https://a.test/');
    await indium.jar.remove('mine');
    return { before, cleared, loaded: await indium.jar.has('a.test', 'sid'), list, cookies: cookies.map((c) => [c.name, c.value]),
      other: await refusal(() => indium.jar.read('https://elsewhere.test/')), left: await indium.jar.list() };
  },

  media: async (t) => {
    const seen = [];
    const probed = await t.ffprobe('b.txt');
    await t.ffmpeg(['-i', 'b.txt', 'out.mp4'], { onProgress: (p) => seen.push(p.seconds) });
    return { probed, last: seen[seen.length - 1], failed: await refusal(() => t.ffmpeg(['fail'])) };
  },

  socket: async (t) => {
    const { hostname, port } = new URL(server());
    const socket = t.net.connect({ hostname, port: Number(port) });
    const writer = socket.writable.getWriter();
    await writer.write('GET /data.bin HTTP/1.0\r\nHost: probe\r\n\r\n');
    let all = '';
    for await (const chunk of socket.readable) all += text(chunk);
    return { answer: all.split('\r\n')[0].split(' ')[1], body: all.slice(all.indexOf('\r\n\r\n') + 4),
      refused: (await refusal(() => t.net.connect('10.9.9.9:80').opened)) !== null };
  },

  settings: async (t, start) => {
    const event = next('', 'settings');
    t.progress({ received: 0, phase: 'listening' });
    const { settings, changed } = await event;
    return { word: settings.word, changed, now: indium.settings.word };
  },

  update: async (t, start) => {
    const event = next(start.task, 'update');
    t.progress({ received: 0, phase: 'listening' });
    return { options: (await event).options };
  },

  fail: async () => { throw new indium.MessageError('told you'); },
  login: async (t) => { t.state({ needsLogin: 'site', message: 'again' }); return undefined; },
  stop: async (t) => { t.progress({ received: 0, phase: 'listening' }); return undefined; },
};

const run = async (start) => {
  const t = of(start.task);
  try {
    const value = await scenarios[new URL(start.descriptor.requests[0].url).hostname](t, start);
    if (value === undefined) return;
    t.save(value);
    t.state('completed');
  } catch (e) {
    t.state({ failed: e.name === 'MessageError' ? e.message : `${e.name}: ${e.message}` });
  }
};

indium.engine.onAdd(async (offer, options) => {
  if (offer.file) {
    const { file } = offer, at = await indium.fs.mount(file), whole = indium.fs.readText(at);
    let kept = false;
    try { indium.fs.writeText(at, ''); } catch (_) { kept = await refusal(async () => indium.fs.remove(at)) !== null; }
    return { files: [{ name: file.name, size: file.size }, { name: text(await file.read(2, 3)) }, { name: `${whole} ${kept}` }] };
  }
  switch (new URL(offer.url).hostname) {
    case 'no': return null;
    case 'list': return { name: 'Album', files: [{ name: 'a.bin', size: 5, request: { url: 'https://a.test/a.bin', headers: { 'X-Probe': '1' } } }, { name: 'b.bin', path: 'sub', labels: { n: '1' } }] };
    case 'login': return indium.needsLogin('site', 'sign in');
    case 'settings': return indium.needsSettings();
    case 'message': throw new indium.MessageError('told you');
    default: return true;
  }
});
indium.engine.onStart((start) => { if (!start.idle) run(start); });
indium.engine.onUpdate((event) => {
  if (event.action) indium.storage.set('action', event.action);
  came(event.task, 'update', event);
});
indium.engine.onPriority((event) => came(event.task, 'priority', event));
indium.engine.onChild((event) => came(event.task, event.type, event.child));
indium.engine.onPage((event) => came(event.task, event.type, event));
indium.engine.onStop((event) => indium.storage.set('stopped', event.reason === 'cancel' ? `cancel ${event.deleteFiles} ${event.descriptor.requests[0].url} ${JSON.stringify(event.saved)}` : event.reason));
indium.on('settings', (event) => came('', 'settings', event));

if (isDaemon) {
  let known = null, states = [], heard = [];
  indium.on('download', (event) => { heard.push(['download', event.ref, event.response.type, event.can.reissue, event.tab.id]); });
  indium.on('message', (event) => { heard.push(['message', event.data, event.url, event.mainFrame, event.tab.title]); });
  indium.on('openApp', (event) => event.url.startsWith('mail'));
  indium.daemon.onTasks((tasks) => { known = tasks.map((t) => ({ title: t.title, state: t.state })); });
  indium.on('task', (event) => states.push(event.task.state));
  indium.operation.onRequest(async (req) => {
    switch (req.path) {
      case '/api/known': return { known };
      case '/api/echo': return { status: 201, headers: { 'X-Probe': req.headers['x-probe'] }, body: { method: req.method, query: req.query, body: req.body } };
      case '/api/bytes': return { bodyBase64: 'AP8Q' };
      case '/api/create': {
        const made = await indium.tasks.create({ name: 'Made', files: [{ name: 'a.bin', url: 'https://a.test/a.bin' }, 'https://a.test/b.bin'], options: { depth: 2 }, request: 'r1' });
        if (!made) return { made: null };
        const added = await made.add({ name: 'c.bin', url: 'https://a.test/c.bin' });
        return { managed: made.managed, added: added.length, files: (await made.info()).files.map((f) => f.name), mine: (await indium.tasks.mine()).map((t) => t.title) };
      }
      case '/api/states': return { states };
      case '/api/browser': {
        const [tab] = await indium.browser.tabs();
        const value = await tab.evaluate('return arg', { a: [1] });
        await indium.browser.setBadge('go', '3');
        const [found] = await tab.requests();
        return { heard, title: tab.title, value, opened: (await indium.browser.open({ url: 'https://a.test/new', active: false })).url,
          found: [found.ref, found.response.size, found.headers.Referer], wrong: await refusal(() => indium.browser.present()), records: await indium.browser.record('mse') };
      }
      default: throw new indium.MessageError('told you');
    }
  });
}
