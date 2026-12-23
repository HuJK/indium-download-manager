// The plugin API of Indium's own plugins (plugin format v2, docs/architecture-next.md sections 4–6),
// on top of the DMRuntime prelude. One script per area:
//
//   Operation logic (operation.entry):
//     indium.operation.onResolve(async (input, options) => ({ name, tasks: [...] }))
//       input: the line typed in the new-task window; options: the newTask field values.
//       Each task: a URL string, or { name, path?, size?, request: { url, method?, headers?, body?, cookies? } | url string,
//                    engine?: "self" | "auto" | "<engine id>", options? }
//       Not signed in, or settings missing: return (or throw) indium.needsLogin(account?, message?) or
//       indium.needsSettings(message?). The app opens its login window or the settings page, then asks again.
//
//     indium.operation.onRequest(async (req) => response)
//       A page of the plugin (ext://<plugin>/) fetched its own /api/… path (plan section 6, HTTP 形式的接口).
//       req: { method, path, query, headers, body (text), bodyBase64 (when not text) }.
//       Return a Response-like { status?, headers?, body? (string or object, sent as JSON), bodyBase64? },
//       or a plain value (sent as JSON with status 200). Nothing registered: 404.
//     indium.tasks.create({ name?, files: [...as in onResolve, or { ref }...], folder?, engine?, origin?, request? })
//       Opens the new-task window filled in; the user may change it, agrees or cancels. -> null when cancelled,
//       else { id, managed }. One task: a folder task for several files (folder defaults to that); one
//       file otherwise, and with folder: false its engine must make one, too.
//       engine: "self" or an engine id; left out, the app picks (the user can choose for a single file).
//       A daemon gets a handle (managed: true): add(files), info(), pause(), resume() without asking again.
//       Refused while the app is in the background. Needs operation.permissions.tasks.
//     indium.tasks.mine() -> [{ id, title, state, received, expected, engine }] (this plugin's tasks)
//       A folder task whose files are on different engines is one entry, with engine "mixed".
//
//     indium.on(event, async (e) => answer)   events from the app (the operation logic is started for them):
//       tabCreated { tab, reason: "user" | "window" | "link" | "plugin", opener }, tabClosed { tab, by },
//       tabActivated { tab }, navigation { tab }, toolbar { button, tab }, menu { item, url, text, tab },
//       download { ref, url, method, response, by: "page" | "user", tab, can: { reissue, resume, background } }
//         -> false: not a download, the page keeps it; anything else: the new-task window asks the user.
//         Or hand it to tasks.create({ files: [{ ref }] }) yourself,
//       task { task: as in tasks.mine() } one of this plugin's tasks changed state or was removed (state
//         "removed"); only while the runtime is running, progress is not reported,
//       sniff { ref, media: "hls" | "dash" | "video" | "audio", url, response, tab } (permissions.web.sniff):
//         tasks.create({ files: [{ ref }] }) downloads it with the page's headers and the plugin's cookies.
//     indium.browser (operation.browser declared): tabs(), open({ url, active }), present(),
//       setBadge(button, text), openPanel(button), closePanel(), record("mse", on) (web.sniff "mse": a page that
//       plays through a media source is offered as a task that records it). A tab: { id, url, title, loading, active }
//       plus navigate(url), reload(), back(), forward(), stop(), activate(), close(), state(), requests() (sniffed),
//       evaluate(fn | body, arg) (a function is called with arg; a string is a function body that sees `arg`;
//       runs in the plugin's script world).
//
//   Engine area (engine.entry), one runtime per task, ended at any time and started again:
//     indium.engine.onStart(async (start) => ...)      start: { task, descriptor, saved, transfers, options,
//                                                              files: [{ name, path, size }] (where each goes),
//                                                              kind: "file" | "folder" | "unknown", name }
//       kind: a file task keeps one of the files it reports; an unknown one becomes a file task when there is one in
//       the end, else a folder task. Only reported files are kept. A folder task keeps all in its folder.
//       name: what the user called it; null: indium.setFileName(name) may name it (a folder once), until the end.
//     indium.engine.onUpdate(async (update) => ...)    update: { options } or { descriptor }
//     indium.engine.onStop(async (stop) => ...)        stop: { reason: "pause" | "background" | "cancel" }
//     indium.engine.onTransfer(async (event) => ...)   event: { type: "progress" | "finished" | "failed", id, file, ... }
//     Reports: indium.progress({ received, expected, phase, info }), indium.files([{ path, size, received }]),
//              indium.state("running" | "seeding" | "completed" | { failed: msg } | { needsUser: msg }
//                           | { needsLogin: account | true, message? }),  (the sign-in expired: resumed after login)
//              indium.save(value), await indium.transfer({ request, file }) -> id, indium.cancelTransfer(id),
//              indium.setFileName(name)
//     Task folder: indium.fs.writeText(path, text), appendText, readText(path), writeBase64, appendBase64,
//                  readBase64(path, offset?, length?) (a piece: at most 16 MB), size(path), exists(path),
//                  move(from, to), remove(path), list()
//
//   Daemon (type "daemon", runtime.entry): one runtime for the whole plugin, ended when nothing needs it
//   (and at any time) and started again; the app keeps the task records:
//     indium.daemon.onTasks(async (tasks) => ...)   first thing after a start: [{ task, title, state, descriptor, saved }]
//     indium.daemon.onAdd(async (input, options) => ({ name?, files: [{ name, path?, size?, request? }] }))
//       a line of the new-task window (or a page's indium.tasks.create with engine "self"); each file
//       becomes a task of this daemon; a file's request defaults to the input. Throw MessageError to refuse.
//     indium.engine.onStart / onUpdate / onStop / onTransfer as above, each payload with its `task` id.
//       Return quickly: work started there keeps running in the runtime.
//     indium.operation.onRequest: its pages' /api/… requests (the pages are runtime.pages).
//     indium.task(id): { id, progress, files, state, save, transfer, cancelTransfer, setFileName, fs } of one task.
//     indium.fs: the plugin's own data folder, shared by its tasks.
//
//   Both: indium.settings (values), indium.storage.get/set/remove/keys, indium.log(...)
//   Login data (permissions.cookies "managed"): fetch(url, { credentials: "jar" }) sends the plugin's
//     cookies and keeps what the response sets (the plugin sees neither); a request { cookies: "jar" }
//     in a task or a transfer gets them when it is sent; await indium.jar.has(host, name),
//     indium.jar.clear(), save(name), load(name), remove(name), list() -> names.
(() => {
  'use strict';
  const g = globalThis;
  const host = g.__dm_host;
  const handlers = Object.create(null);
  const on = (name) => (fn) => {
    if (typeof fn !== 'function') throw new TypeError(`${name} expects a function`);
    handlers[name] = fn;
  };
  const call = (op, args) => host.call('indium.' + op, args || {});

  const storage = Object.freeze({
    get: (key) => call('storage', { action: 'get', key: String(key) }),
    set: (key, value) => { call('storage', { action: 'set', key: String(key), value: String(value) }); },
    remove: (key) => { call('storage', { action: 'remove', key: String(key) }); },
    keys: () => call('storage', { action: 'keys' }),
  });

  const makeFs = (fsCall) => Object.freeze({
    writeText: (path, text) => { fsCall({ action: 'write', path: String(path), text: String(text) }); },
    appendText: (path, text) => { fsCall({ action: 'write', path: String(path), text: String(text), append: true }); },
    readText: (path) => fsCall({ action: 'read', path: String(path) }),
    writeBase64: (path, data) => { fsCall({ action: 'write', path: String(path), base64: String(data) }); },
    appendBase64: (path, data) => { fsCall({ action: 'write', path: String(path), base64: String(data), append: true }); },
    readBase64: (path, offset, length) => fsCall(offset == null ? { action: 'read', path: String(path), base64: true }
      : { action: 'read', path: String(path), base64: true, offset: Number(offset), length: Number(length) }),
    size: (path) => fsCall({ action: 'size', path: String(path) }),
    exists: (path) => fsCall({ action: 'exists', path: String(path) }),
    move: (from, to) => { fsCall({ action: 'move', path: String(from), to: String(to) }); },
    remove: (path) => { fsCall({ action: 'remove', path: String(path) }); },
    list: () => fsCall({ action: 'list' }),
  });
  const fs = makeFs((args) => call('fs', args));

  const normalizeRequest = (r) => {
    if (typeof r === 'string') return { url: r };
    if (!r || typeof r.url !== 'string') throw new TypeError('a request needs a url');
    return { url: r.url, method: r.method, headers: r.headers, body: r.body, cookies: r.cookies };
  };

  // The plugin's login data (permissions.cookies "managed"): never the values, only whether a cookie
  // is there, and whole sign-in states saved by the app under a name.
  const jarCall = (action, extra) => host.start('indium.jar', Object.assign({ action }, extra || {})).promise;
  const jar = Object.freeze({
    has: (site, name) => jarCall('has', { host: String(site), name: String(name) }),
    clear: () => jarCall('clear'),
    save: (name) => jarCall('save', { name: String(name) }),
    load: (name) => jarCall('load', { name: String(name) }),
    remove: (name) => jarCall('remove', { name: String(name) }),
    list: () => jarCall('list'),
  });

  // A message shown to the user as it is (resolve: next to the input; engine: the task's error).
  class MessageError extends Error {
    constructor(message) {
      super(message);
      this.name = 'MessageError';
    }
  }
  if (!g.MessageError) Object.defineProperty(g, 'MessageError', { value: MessageError, writable: true, configurable: true });

  // What resolve returns (or throws) when the user has to sign in or fill in settings first.
  const normalizeTask = (item) => {
    const t = typeof item === 'string' ? { request: item } : (item || {});
    // A request the app saw (a download event's `ref`): the app fills in the request itself.
    if (t.ref) t.request = { url: 'indium-ref:' + encodeURIComponent(String(t.ref)) };
    return {
    name: t.name ? String(t.name) : '',
    path: t.path ? String(t.path) : '',
    size: typeof t.size === 'number' ? t.size : null,
    request: normalizeRequest(t.request || t.url),
    engine: t.engine ? String(t.engine) : null,
    options: t.options || null,
    };
  };
  const normalizeDraft = (draft) => ({
    name: draft.name ? String(draft.name) : null,
    engine: draft.engine ? String(draft.engine) : null,
    origin: draft.origin ? String(draft.origin) : null,
    tasks: (draft.files || []).map(normalizeTask),
  });

  // Task handles (plan section 7): a daemon that created a task keeps adding files to it without
  // asking again. Anyone else gets the plain answer (`{ id }`).
  const taskCall = (action, args) => host.start('indium.tasks', Object.assign({ action }, args || {})).promise;
  const makeHandle = (info) => {
    if (!info || typeof info !== 'object' || !info.id) return null;
    const id = String(info.id);
    if (!info.managed) return Object.freeze({ id, managed: false });
    const call = (action, extra) => taskCall(action, Object.assign({ id }, extra || {}));
    return Object.freeze({
      id,
      managed: true,
      add: (files) => call('add', { draft: normalizeDraft({ files: Array.isArray(files) ? files : [files] }) }),
      info: () => call('info'),
      pause: () => call('pause'),
      resume: () => call('resume'),
    });
  };

  // RichWebview (operation.browser): tabs are plain snapshots with methods that ask the app.
  const browserCall = (action, args) => host.start('indium.browser', Object.assign({ action }, args || {})).promise;
  const makeTab = (info) => {
    if (!info || typeof info !== 'object') return null;
    const id = String(info.id);
    const tabCall = (action, extra) => browserCall(action, Object.assign({ tab: id }, extra || {}));
    return Object.freeze(Object.assign({}, info, {
      navigate: (url) => tabCall('navigate', { url: String(url) }),
      reload: () => tabCall('reload'),
      back: () => tabCall('back'),
      forward: () => tabCall('forward'),
      stop: () => tabCall('stop'),
      activate: () => tabCall('activate'),
      close: () => tabCall('close'),
      requests: () => tabCall('requests'),
      state: async () => makeTab(await tabCall('state')),
      evaluate: (script, arg) => tabCall('evaluate', {
        body: typeof script === 'function' ? `return await (${script.toString()})(arg);` : String(script),
        arg: arg === undefined ? null : arg,
      }),
    }));
  };
  const browser = Object.freeze({
    tabs: async () => (await browserCall('tabs')).map(makeTab),
    open: async (opts) => makeTab(await browserCall('open', {
      url: opts && opts.url ? String(opts.url) : null, active: !(opts && opts.active === false) })),
    present: () => browserCall('present'),
    setBadge: (button, text) => browserCall('setBadge', { button: String(button), text: text == null ? '' : String(text) }),
    openPanel: (button) => browserCall('openPanel', { button: String(button) }),
    closePanel: () => browserCall('closePanel'),
    // MSE recording on or off for this browser; without `on` it only tells which.
    record: (kind, on) => browserCall('record', { kind: String(kind), on: typeof on === 'boolean' ? on : null }),
    // The next navigation goes to the background session (plan section 10): once, within `timeout` seconds.
    backgroundRoute: (opts) => browserCall('backgroundRoute', {
      on: !(opts === false || (opts && opts.on === false)),
      timeout: opts && typeof opts.timeout === 'number' ? opts.timeout : null,
    }),
  });

  // The engine reports; a daemon's name their task.
  function reports(task) {
    const with_ = (args) => (task == null ? args : Object.assign({ task }, args));
    const r = {
      id: task,
      progress: (p) => { call('progress', with_(Object.assign({}, p || {}))); },
      files: (list) => { call('files', with_({ files: Array.isArray(list) ? list : [] })); },
      state: (s) => { call('state', with_(typeof s === 'string' ? { state: s } : Object.assign({}, s || {}))); },
      save: (value) => { call('save', with_({ value: value === undefined ? null : value })); },
      transfer: async (order) => {
        const o = order || {};
        if (typeof o.file !== 'string' || !o.file) throw new TypeError('transfer needs a file');
        const request = o.ref ? { ref: String(o.ref) } : normalizeRequest(o.request);
        return host.start('indium.transfer', with_({ request, file: o.file })).promise;
      },
      cancelTransfer: (id) => { call('cancelTransfer', with_({ id: String(id) })); },
      setFileName: (name) => { call('setFileName', with_({ name: String(name) })); },
    };
    if (task != null) r.fs = makeFs((args) => call('fs', with_(args)));
    return task == null ? r : Object.freeze(r);
  }

  const NEEDS = Symbol('indium.needs');
  const needs = (kind, account, message) => {
    const value = { needs: kind, account: account == null ? null : String(account), message: message == null ? null : String(message) };
    Object.defineProperty(value, NEEDS, { value: true });
    return Object.freeze(value);
  };
  const isNeeds = (v) => !!v && typeof v === 'object' && (v[NEEDS] === true || v.needs === 'login' || v.needs === 'settings');

  const indium = {
    MessageError,
    needsLogin: (account, message) => needs('login', account, message),
    needsSettings: (message) => needs('settings', null, message),
    settings: {},
    storage,
    fs,
    jar,
    log: (...args) => console.log(...args),
    operation: Object.freeze({ onResolve: on('resolve'), onRequest: on('request') }),
    on: (event, fn) => on('event:' + String(event))(fn),
    browser,
    tasks: Object.freeze({
      mine: () => host.start('indium.tasks', { action: 'mine' }).promise,
      create: async (draft) => {
        const d = draft || {};
        return makeHandle(await taskCall('create', {
          draft: normalizeDraft(d),
          folder: d.folder == null ? null : !!d.folder,
          // The plugin's own name for this ask, handed back by onAnswer if the runtime ends first.
          request: d.request == null ? null : String(d.request),
        }));
      },
      onAnswer: (fn) => on('answer')((p) => fn(p && p.request, makeHandle(p && p.task))),
      handle: async (id) => makeHandle(await taskCall('handle', { id: String(id) })),
    }),
    engine: Object.freeze({
      onStart: on('start'), onUpdate: on('update'), onStop: on('stop'), onTransfer: on('transfer'),
    }),
    daemon: Object.freeze({ onTasks: on('tasks'), onAdd: on('add') }),
    task: (id) => reports(String(id)),
  };
  Object.assign(indium, reports(null));
  delete indium.id;
  Object.defineProperty(g, 'indium', { value: Object.freeze(indium), writable: false, configurable: false });

  const define = (name, value) => Object.defineProperty(g, name, { value, writable: false, configurable: true });
  define('__indium_install', (config) => {
    Object.assign(indium.settings, (config && config.settings) || {});
  });
  define('__indium_has', (name) => typeof handlers[name] === 'function');
  define('__indium_dispatch', async (name, payload) => {
    const fn = handlers[name];
    if (typeof fn !== 'function') return null;
    const value = await fn(payload);
    return value === undefined ? null : value;
  });
  define('__indium_resolve', async (input, options) => {
    const fn = handlers.resolve;
    if (typeof fn !== 'function') return null;
    let result;
    try {
      result = await fn(String(input), options || {});
    } catch (e) {
      if (isNeeds(e)) result = e; else throw e;
    }
    if (!result) return null;
    if (isNeeds(result)) {
      return { needs: String(result.needs), account: result.account || null, message: result.message || null, tasks: [] };
    }
    const tasks = (Array.isArray(result) ? result : result.tasks || []).map(normalizeTask);
    return { name: Array.isArray(result) ? null : (result.name || null), tasks };
  });
  // A daemon's onAdd: { name, tasks } in the shape resolve answers, each file's request defaulting to the input.
  define('__indium_add', async (input, options) => {
    const fn = handlers.add;
    if (typeof fn !== 'function') return null;
    const result = await fn(String(input), options || {});
    if (!result) return null;
    const files = Array.isArray(result) ? result : result.files || result.tasks || [];
    const tasks = files.map((f) => normalizeTask(typeof f === 'string' ? { name: f, request: String(input) }
      : Object.assign({}, f, { request: f.request || f.url || String(input) })));
    return { name: Array.isArray(result) ? null : (result.name || null), tasks };
  });
  // An event from the app: tab payloads become tab objects.
  define('__indium_event', async (name, payload) => {
    const fn = handlers['event:' + name];
    if (typeof fn !== 'function') return null;
    const e = Object.assign({ type: String(name) }, payload || {});
    for (const key of ['tab', 'opener']) if (e[key]) e[key] = makeTab(e[key]);
    const value = await fn(Object.freeze(e));
    return value === undefined ? null : value;
  });
  // A page's /api/… request: always answers { status, headers, body | bodyBase64 }.
  define('__indium_request', async (req) => {
    const fn = handlers.request;
    const json = (status, value) => ({ status, headers: { 'content-type': 'application/json; charset=utf-8' },
                                       body: JSON.stringify(value === undefined ? null : value) });
    if (typeof fn !== 'function') return json(404, { error: 'this plugin answers no requests' });
    let value;
    try {
      value = await fn(Object.freeze(Object.assign({}, req, {
        json: () => JSON.parse(req.body == null ? 'null' : req.body),
      })));
    } catch (e) {
      return json(500, { error: String((e && e.message) || e) });
    }
    if (value && typeof value === 'object' && ('status' in value || 'body' in value || 'bodyBase64' in value)) {
      const headers = {};
      for (const [k, v] of Object.entries(value.headers || {})) headers[String(k).toLowerCase()] = String(v);
      if (value.bodyBase64 != null) return { status: value.status || 200, headers, bodyBase64: String(value.bodyBase64) };
      if (value.body != null && typeof value.body !== 'string') {
        if (!headers['content-type']) headers['content-type'] = 'application/json; charset=utf-8';
        return { status: value.status || 200, headers, body: JSON.stringify(value.body) };
      }
      return { status: value.status || 200, headers, body: value.body == null ? '' : value.body };
    }
    return json(200, value);
  });
})();
