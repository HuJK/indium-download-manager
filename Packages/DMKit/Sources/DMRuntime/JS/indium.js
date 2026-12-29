// The plugin API of Indium's own plugins for scripts (plugin format v2, docs/architecture-next.md sections 4-6), on top of
// the DMRuntime prelude: the functions of Wasm/wit/indium.wit in the shape a script likes. One script per area:
//
//   Operation logic (operation.entry):
//     indium.operation.onRequest(async (req) => response)
//       A page of the plugin (ext://<plugin>/) fetched its own /api/... path (plan section 6, the HTTP-shaped interface).
//       req: { method, path, query, headers, body (text), bodyBase64 (when not text) }.
//       Return a Response-like { status?, headers?, body? (string or object, sent as JSON), bodyBase64? },
//       or a plain value (sent as JSON with status 200). Nothing registered: 404.
//     indium.tasks.create({ name?, files, engine?, options?, folder?, origin?, request? })
//       files: each an address, or { name?, path?, size?, url | request: { url, method?, headers?, body?, cookies?, proxy?,
//       fingerprint?, skipVerify? }, labels? }, or { ref } (below).
//       Opens the new-task window filled in; the user may change it, agrees or cancels. -> null when cancelled,
//       else { id, managed }. One task on one engine, which takes several addresses only with "url[]" in its parameters:
//       a folder task for several files (folder defaults to that); one file otherwise, and with folder: false its
//       engine must make one, too. An engine that is given one address is asked about it (indium.engine.onAdd).
//       { webview: tab }: the tab itself moves into the task, for the plugin's own engine ("webview" in its
//       parameters), which finds it in start.pages. As with mediaSource below: moved once the user agreed, never copied.
//       A file has either a ref or a url / request (with headers, cookies, ...), not both. The window shows the user
//       all of it; what is text can be changed there.
//       engine: "self" or an engine id; left out, the app picks (the user can choose for a single file).
//       Another plugin's engine: its plugin id, declared in permissions.engines; the login data does not go along.
//       A daemon gets a handle (managed: true): add(files), info(), pause(), resume() without asking again.
//       Refused while the app is in the background. Needs operation.permissions.tasks.
//     indium.tasks.mine() -> [{ id, title, state, received, expected, engine }] (this plugin's tasks)
//
//     indium.on(event, async (e) => answer)   events from the app (the operation logic is started for them):
//       tabCreated { tab, reason: "user" | "window" | "link" | "plugin", opener }, tabClosed { tab, by },
//         tabTransferred { tab }: a task owns the page now (below),
//       tabActivated { tab }, navigation { tab }, toolbar { button, tab }, menu { item, url, text, tab },
//       download { ref, asked, by: "page" | "user", url, method, response, tab, can: { reissue, resume, background } }
//         (web.downloads "event"): is it a file to download? Then tasks.create({ files: [{ ref }] }), which opens the
//         new-task window (cancelled, the page gets it). Make no task and the page keeps it.
//         asked: the user or the page wants a download ("Download Link", <a download>, a file the page made, a
//         magnet link). Else a page or frame is about to show a response, and its head says what it is, before the
//         body: response { status, name, type, size, attachment (Content-Disposition), canShow (the browser can) }.
//         It is sent for every page that opens, and the page waits: answer from what is there. No answer in
//         5 s, no handler, or an error: the app goes by attachment and canShow, as for "on",
//       task { task: as in tasks.mine() } one of this plugin's tasks changed state or was removed (state
//         "removed"); only while the runtime is running, progress is not reported,
//       sniff { ref, media: "hls" | "dash" | "video" | "audio", url, response, tab } (permissions.web.sniff):
//         tasks.create({ files: [{ ref }] }) downloads it with the page's headers and the plugin's cookies.
//       fullscreen { ref, media (as above, or "mse"), url, title, response, duration, currentTime, tab } (web.sniff
//         "fullscreen", and detect("fullscreen", true)): a video is about to go full screen, and waits. With a task it stays
//         where it is; without one it goes on.
//       mediaSource { ref, title, url, tab } (web.sniff "mse", and record("mse", true)): a page wants to play through
//         a media source and waits. tasks.create({ files: [{ ref }] }) moves the page into a task that records it.
//         There is one of the page: ownership is moved, never copied. Once the user agreed and the task is made,
//         the task owns it (tabTransferred): the user no longer sees it, and it lives until the task ends
//         (tabClosed, by "task"). The tab object goes on working (navigate, evaluate, its events and messages;
//         tabs() lists it with task: true), but close() and activate() are refused, and it cannot go to another
//         task. Going to another page spoils the recording. Cancelled, or not asked for, the page plays as it
//         always did.
//     indium.browser (operation.browser declared): tabs(), open({ url, active }), present(),
//       setBadge(button, text), openPanel(button), closePanel(), record("mse", on) (web.sniff "mse": `mediaSource`
//       events), detect("fullscreen", on) (web.sniff "fullscreen": `fullscreen` events); kept by the app, null: never set.
//       A tab: { id, url, title, loading, active, task }
//       plus navigate(url), reload(), back(), forward(), stop(), activate(), close(), state(), requests() (sniffed),
//       evaluate(fn | body, arg) (a function is called with arg; a string is a function body that sees `arg`;
//       runs in the plugin's script world).
//
//   Engine area (engine.entry), one runtime per task, ended at any time and started again:
//     indium.engine.onAdd(async (request, options) => answer)   before there is a task: is this address, or this file, for
//       this engine, and what is there? Asked in a runtime of its own (a daemon in its one), for as long as the user waits.
//       request: { url, rawURL?, method, headers, body, proxy, fingerprint, skipVerify, name?, size? }, or { name, size, file }
//       for a file the user picked. options: the values of the newTask fields. Answers:
//         null: not for this engine, the next one is asked. true, or no handler: the request is the task as it is.
//         { name?, files }: files as in tasks.create, for the user to choose from (one without an address stands for the
//         request itself). What onStart needs to know of a file goes into its request: url, headers, labels.
//         A MessageError is shown to the user. indium.needsLogin(account?, message?) and indium.needsSettings(message?),
//         returned or thrown: the app opens the login window or the settings page, then asks again.
//       It may connect, open web pages, ask the user and read the settings; there is no folder, no report and no subtask yet.
//     A plugin without onStart: the app fetches the files itself, each with a subtask on the engine that fits.
//     indium.engine.onStart(async (start) => ...)      start: { task, descriptor, saved, children, pages,
//                                                              files: [{ name, path, size }] (where each goes),
//                                                              kind: "file" | "folder" | "unknown", name, choose, file, idle, again }
//       idle: the task does not run, and is not to: the user used one of its fields that are always there (`always`), and onUpdate says
//       which, next. Only a report of another state makes the task run. again: paths of files the user wants once more, whatever saved says.
//       descriptor.requests: what the task is made of, in the order of files. file: the file the user picked, or null.
//       choose: the user wants to choose from the files and has not seen a list: indium.prompt.files(files) asks them.
//       kind: a file task keeps one of the files it reports; an unknown one becomes a file task when there is one in
//       the end, else a folder task. Only reported files are kept. A folder task keeps all in its folder.
//       name: what the user called it; null: indium.setFileName(name) may name it (a folder once), until the end.
//     indium.engine.onUpdate(async (update) => ...)    update: { options }, { descriptor }, { action: name } (a button of taskOptions),
//       and what the user did to files, where the engine's `handles` says that it can: { leftOut: [path] }, { renamed: { from, to } },
//       { again: [path] } (to be fetched once more).
//     indium.engine.onPriority(async (event) => ...)   event: { files: [{ path, rank, ranges, times }] }: what somebody plays. rank 1
//       plays now, 2 comes next, 3 the user wants before the others, the others as usual. ranges: [[start, end], ...], the bytes that are needed soon, the most
//       urgent first. times: the same in seconds, on the film's own clock, where it is played by time (the size is not known);
//       one of the two is empty, or both. They only say what comes first: all of the file is still to be fetched, in the end
//       also what was left out. Each event is all there is: what an earlier one had and this one has not is not urgent any more; an
//       empty list: nothing plays. start.priority has it, too. An engine without it still works: the file only plays once it
//       is finished, or when it gets there.
//     indium.engine.onStop(async (stop) => ...)        stop: { reason: "pause" | "background" }, or { reason: "cancel", deleteFiles,
//       descriptor, saved }: the task goes. With `handles: ["remove"]` that is said of tasks that do not run, too, in a program
//       started for it.
//     indium.engine.onChild(async (event) => ...)      event: { type: "progress" | "finished" | "failed" | "state", child }
//     indium.engine.onPage(async (event) => ...)       event: { type, page, ... }, of the task's web pages (below):
//       navigation { state: "committed" | "finished" | "failed", error }, message { data, url, mainFrame } (host.post),
//       download { ref, url, method, name, size, mime, content: "http" | "blob" | "data" | "other" }, mediaSource { ref, title, url },
//       closed { by }. indium.create({ files: [{ ref }] }) gives what was found to a subtask, on the engine it needs;
//       once, and before the handler is done. Nobody took it: the download is cancelled, the video just plays.
//     Reports: indium.stages([{ id, title, weight }]): the parts of the work, and how much of it each is; the app shows the one it is
//              at, and all of it where there is one bar for everything. May come again, changed. None: one part.
//              indium.progress({ stage, fraction, received, expected, rate, uploadRate, phase, info }): of that stage (left out: the
//                present one). fraction: 0...1, where bytes do not tell.
//              indium.fields({ name: { value, enabled, shown, title } }): what the task's own fields (taskOptions) are like now.
//              indium.files([{ path, size, received, ready, film, origin }]),
//                ready: what of an unfinished file can be read already, so many bytes from its start or [[from, to], ...]:
//                then it plays while it downloads. Left out: once it is finished. film: { from, to, live, lost }, seconds on
//                its own clock: what can be had of a film that is played by time (live: how far one can look back), and
//                [[from, to], ...] that does not come any more. origin: an address or a request where what is not here can be read.
//              indium.state("running" | "elsewhere" (it runs, and goes on without the app) | "seeding" | "completed" | { failed: msg } | { needsUser: msg }
//                           | { needsLogin: account | true, message? }),  (the sign-in expired: resumed after login)
//              indium.save(value), indium.setFileName(name)
//     Subtasks: await indium.create({ files: [as in indium.tasks.create], engine?, options?, firewall? }) -> child
//       A task of this one's own, on a built-in engine (builtin/http unless it says so, or
//       builtin/libcurl for a request with proxy, fingerprint or skipVerify; "auto": the app picks), with no window and no row in
//       the list. Its files go to the task's folder, where { path, name } say; a name left out is the server's. It goes
//       on in the background when its engine can, also after this runtime ended. It may connect only where the
//       plugin's firewall lets it; `firewall` can only add to that.
//       child: { id, engine, pause(), resume(), remove() }; in events and start.children also { state, received,
//       expected, files: [{ path, size, received }], error, needsLogin }. A finished child's files are in the folder already.
//       needsLogin: the site refused the login: the user is asked to sign in, and it goes on by itself then.
//       Pausing or removing this task does the same to its children; when it is done they are taken away.
//     Web pages (permissions.web.navigate): await indium.web.open({ url?, until?, timeout?, userAgent?, record?: "mse" }) -> page,
//              nobody sees it; await indium.web.pages(). A page: { id, url, title, loading, given, moved, gone,
//              navigate(url, { until, timeout }), back(), forward(), reload(), stop(), state(), evaluate(fn | body, arg),
//              addScript(fn | source, { runAt }), record("mse", on), close() }. One the program opened closes when the
//              program ends (paused, in the background); a given one (a tab, in start.pages) when the task does.
//              gone: null, or why a given one is no more (the app was closed meanwhile); all it does rejects with that then.
//              Its url is there still: indium.web.open(page.url) is another one.
//     A file the user picked: { name, size, type, gone, read(offset, length) -> Uint8Array (at most 16 MB), save(path) }; save
//              copies it to the task's folder. start.file is there in every start until the task is done.
//     Questions: await indium.prompt.form({ title, message?, fields }) -> their values,
//              indium.prompt.files([{ name, path?, size? }]) -> those of them the user ticked (at once when there is only one,
//              or they chose before),
//              indium.prompt.web({ url, title, message? }, async (page) => value): a website the user works with, watched by
//              the function; indium.prompt.page({ entry, title, params }): a page of the plugin's, which has
//              indiumPrompt { params, done(value), cancel() }. null when the user closed it. The task waits as "needs you",
//              the time does not count. The program may end meanwhile: asked again (same id, or kind and title), an answer
//              given already comes at once.
//              Both are there for the operation logic, too (operation.permissions.web), and in indium.task(id) of a daemon.
//     Media: await indium.ffmpeg([arguments], { onProgress({ seconds, bytes, speed, frame }), signal, credentials })
//              what anybody would write after `ffmpeg` (FFmpeg 9.1, LGPL). Names are of the task's folder, and nothing
//              else can be opened; web addresses go where the firewall lets them. Rejects with what FFmpeg complained of.
//              h264 and hevc encode with the system's encoder; libvpx, libvpx-vp9, libopus, libmp3lame, aac too.
//            await indium.ffprobe("file") -> { streams, format, chapters }, or ([arguments]) -> its JSON.
//     Task folder: indium.fs.writeText(path, text), appendText, readText(path), writeBase64, appendBase64,
//                  readBase64(path, offset?, length?) (a piece: at most 16 MB), size(path), exists(path),
//                  move(from, to), remove(path), list(), info() (what its disk can do; a name it would change is refused)
//
//   Daemon (type "daemon", runtime.entry): one runtime for the whole plugin, ended when nothing needs it
//   (and at any time) and started again; the app keeps the task records:
//     indium.daemon.onTasks(async (tasks) => ...)   first thing after a start: [{ task, title, state, descriptor, saved }]
//     indium.engine.onAdd / onStart / onUpdate / onPriority / onStop / onChild / onPage as above, each payload but onAdd's with
//       its `task` id.
//       Return quickly: work started there keeps running in the runtime.
//     indium.operation.onRequest: its pages' /api/... requests (the pages are runtime.pages).
//     indium.task(id): { id, stages, progress, fields, files, state, save, setFileName, create, web, prompt, fetch, ffmpeg, ffprobe, fs } of one task. Use its fetch for
//       whatever is downloaded for the task: the app holds it to the task's own firewall (start.descriptor.firewall)
//       besides the plugin's.
//     indium.fs: the plugin's own data folder, shared by its tasks.
//
//   Both: indium.settings (values), indium.storage.get/set/remove/keys, indium.log(...)
//     indium.apiVersion: the version of all this ('1.0.0'), for a plug-in that works with several (plugin.json, `apiVersion`).
//     indium.languages: what the user reads, best first, like navigator.languages (["zh-Hant-TW", "en-US"]).
//     indium.language: the one of the plugin's own languages the app shows its name and settings in, for texts
//       that go with them; null when that is plugin.json's and it does not say which language it is.
//     indium.texts: the `texts` of that language's locales/<language>.json, { text in the code: translation }.
//       Empty for the plugin's original language: indium.texts[text] ?? text.
//     indium.on('settings', async ({ settings, changed }) => ...): the user saved them (changed: the names).
//       indium.settings has the new values already. Only for a runtime that is running; the others read them
//       when they start.
//   Login data (permissions.cookies "managed"): fetch(url, { credentials: "jar" }) sends the plugin's
//     cookies and keeps what the response sets (the plugin sees neither); a request { cookies: "jar" }
//     in a task or a subtask gets them when it is sent; await indium.jar.has(host, name),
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

  // The functions of Wasm/wit/indium.wit, by name. `now` comes back at once, `ask` with a promise, and `wait` is an `ask` that takes
  // the user's time or the app's own work: the program's stands still.
  const now = (method, params) => host.call('app.now', { method, params: params || {} });
  const start = (op) => (method, params) => host.start(op, { method, params: params || {} });
  const ask = (method, params) => start('app.ask')(method, params).promise;
  const wait = (method, params) => start('app.wait')(method, params).promise;
  // Functions with many bytes: past JSON, to the same place. (A test may close this way, to compare.)
  const direct = (method, params, data) => new Uint8Array(host.bytes('app.bytes', { method, params }, data));
  const bytesFrom = async (method, params) => (host.call('app.isDirect') ? direct(method, params) : g.__dm_bytes.fromBase64(await ask(method, params)));
  // Of one task: what a daemon says of those it works for. A program that is for one task needs no name.
  const of = (task, args) => (task == null ? args || {} : Object.assign({ task }, args));
  const text = (value) => (value == null ? null : String(value));
  const number = (value) => (typeof value === 'number' ? value : null);

  const storage = Object.freeze({
    get: (key) => now('storage.get', { key: String(key) }),
    set: (key, value) => { now('storage.set', { key: String(key), value: String(value) }); },
    remove: (key) => { now('storage.remove', { key: String(key) }); },
    keys: () => now('storage.keys'),
  });

  // Scripts have no files of their own: this is not one of the interface's functions.
  const makeFs = (task) => {
    const fsCall = (args) => host.call('fs', of(task, args));
    return Object.freeze({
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
      list: (path) => fsCall({ action: 'list', path: path == null ? null : String(path) }),
      // Shows a file or a folder of the user's to these functions: its path.
      mount: (handle) => ask('files.mount', { id: String(handle.id) }),
      unmount: (handle) => ask('files.unmount', { id: String(handle.id) }),
      info: () => now('files.info', of(task, {})),
    });
  };

  // The plugin's login (permissions.cookies): whether a cookie is there, whole sign-ins kept by the app under a name, and
  // the cookies themselves for those that may read them.
  const jar = Object.freeze({
    has: (site, name) => ask('jar.has', { host: String(site), name: String(name) }),
    read: (url) => ask('jar.read', { url: String(url) }),
    clear: () => ask('jar.clear'),
    save: (name) => ask('jar.save', { name: String(name) }),
    load: (name) => ask('jar.load', { name: String(name) }),
    remove: (name) => ask('jar.remove', { name: String(name) }),
    list: () => ask('jar.list'),
  });

  // A message shown to the user as it is (resolve: next to the input; engine: the task's error).
  class MessageError extends Error {
    constructor(message) {
      super(message);
      this.name = 'MessageError';
    }
  }
  if (!g.MessageError) Object.defineProperty(g, 'MessageError', { value: MessageError, writable: true, configurable: true });

  const normalizeRequest = (r) => {
    if (typeof r === 'string') return { url: r };
    if (!r || typeof r.url !== 'string') throw new TypeError('a request needs a url');
    return { url: r.url, method: r.method, headers: r.headers, body: r.body, cookies: r.cookies, labels: r.labels,
      proxy: r.proxy, fingerprint: r.fingerprint, skipVerify: r.skipVerify };
  };
  // A file as programs name it: an address, or { name, path, size, url | request | ref, labels }.
  const normalizeTask = (item, own) => {
    const t = typeof item === 'string' ? { request: item } : (item || {});
    // What the app saw (an event's `ref`), or a tab of the plugin's own browser that moves into the task (engine "self" with
    // "webview" in its parameters). The app has the request: there is no address, header or cookie to give.
    const ref = t.webview ? 'tab:' + (t.webview.id || t.webview) : t.ref;
    if (ref && (t.url || t.request)) throw new TypeError('a file has either a ref or a url / request, not both');
    const file = { name: t.name ? String(t.name) : null, path: t.path ? String(t.path) : null, size: number(t.size) };
    if (t.labels) file.labels = t.labels;
    if (ref) file.ref = String(ref);
    // In an engine's list it may be left out: the request it was asked about.
    else if (own !== true || t.request || t.url) file.request = normalizeRequest(t.request || t.url);
    return file;
  };
  const normalizeFiles = (files) => (Array.isArray(files) ? files : [files]).map((file) => normalizeTask(file));

  // Task handles (plan section 7): a daemon that created a task keeps adding files to it without
  // asking again. Anyone else gets the plain answer (`{ id }`).
  const makeHandle = (info) => {
    if (!info || typeof info !== 'object' || !info.id) return null;
    const id = String(info.id);
    if (!info.managed) return Object.freeze({ kind: 'task', id, managed: false });
    return Object.freeze({
      kind: 'task',
      id,
      managed: true,
      add: (files) => ask('task.add', { id, files: normalizeFiles(files) }),
      info: () => ask('task.info', { id }),
      pause: () => ask('task.pause', { id }),
      resume: () => ask('task.resume', { id }),
    });
  };

  // RichWebview (operation.browser): tabs are plain snapshots with methods that ask the app.
  const body = (script) => (typeof script === 'function' ? `return await (${script.toString()})(arg);` : String(script));
  const makeTab = (info) => {
    if (!info || typeof info !== 'object') return null;
    const id = String(info.id);
    const tabCall = (method, extra) => ask('tab.' + method, Object.assign({ id }, extra || {}));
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
      evaluate: (script, arg) => tabCall('evaluate', { body: body(script), arg: arg === undefined ? null : arg }),
    }));
  };
  const browser = Object.freeze({
    tabs: async () => (await ask('browser.tabs')).map(makeTab),
    open: async (opts) => makeTab(await ask('browser.open', {
      url: opts && opts.url ? String(opts.url) : null, active: !(opts && opts.active === false) })),
    present: () => ask('browser.present'),
    setBadge: (button, text) => ask('browser.setBadge', { button: String(button), text: text == null ? '' : String(text) }),
    openPanel: (button) => ask('browser.openPanel', { button: String(button) }),
    closePanel: () => ask('browser.closePanel'),
    // MSE recording, and the detection of videos that go full screen, on or off; without `on` they only tell which.
    record: (kind, on) => ask('browser.record', { kind: String(kind), on: typeof on === 'boolean' ? on : null }),
    detect: (kind, on) => ask('browser.detect', { kind: String(kind), on: typeof on === 'boolean' ? on : null }),
    // The next navigation goes to the background session (plan section 10): once, within `timeout` seconds.
    backgroundRoute: (opts) => ask('browser.backgroundRoute', {
      on: !(opts === false || (opts && opts.on === false)),
      timeout: opts && typeof opts.timeout === 'number' ? opts.timeout : null,
    }),
  });

  // A subtask: a snapshot with methods.
  const makeChild = (task, info) => {
    const id = String(info.id);
    const act = (action) => () => ask('subtask.' + action, { id });
    return Object.freeze(Object.assign({}, info, { id, pause: act('pause'), resume: act('resume'), remove: act('remove') }));
  };

  // Pages of the program's own (`indium.web`), files it was given, and what it asks the user (`indium.prompt`). The app
  // has the pages and the files; the program has a code for each.
  const makeFile = (info) => {
    // A File as the web has it, and a handle: the bytes stay with the app until they are read.
    const id = String(info.id);
    const file = host.fileOf(info, (offset, length) => direct('file.read', { id, offset, length }));
    const own = { kind: 'file', id, name: info.name, size: info.size, type: info.type, gone: info.gone || null };
    for (const key of Object.keys(own)) Object.defineProperty(file, key, { value: own[key], enumerable: true });
    return Object.freeze(Object.defineProperties(file, {
      read: { value: (offset, length) => bytesFrom('file.read', { id, offset: Number(offset), length: Number(length) }) },
      save: { value: async (path) => { await ask('file.save', { id, path: String(path) }); } },
    }));
  };
  // A folder of the user's. Paths are inside it.
  const makeFolder = (info) => {
    const id = String(info.id), at = (path) => (path == null ? '' : String(path));
    return Object.freeze({
      kind: 'folder', id, name: info.name, writable: info.writable,
      info: () => ask('folder.info', { id }),
      list: (path) => ask('folder.list', { id, path: at(path) }),
      read: (path, offset, length) => bytesFrom('folder.read', { id, path: at(path), offset: Number(offset), length: Number(length) }),
      write: async (path, data, opts) => {
        const bytes = typeof data === 'string' ? new TextEncoder().encode(data) : g.__dm_bytes.toBytes(data);
        if (!bytes) throw new TypeError('write takes bytes or a string');
        const params = { id, path: at(path), offset: opts && opts.offset != null ? Number(opts.offset) : null };
        if (host.call('app.isDirect')) direct('folder.write', params, bytes);
        else await ask('folder.write', Object.assign(params, { data: g.__dm_bytes.toBase64(bytes) }));
      },
      make: async (path) => { await ask('folder.make', { id, path: at(path) }); },
      move: async (from, to) => { await ask('folder.move', { id, path: at(from), to: at(to) }); },
      remove: async (path) => { await ask('folder.remove', { id, path: at(path) }); },
    });
  };
  const load = (o) => ({ url: text(o.url), until: text(o.until), timeout: number(o.timeout), userAgent: text(o.userAgent), record: text(o.record) });
  const makePage = (info) => {
    if (!info || typeof info !== 'object') return null;
    const id = String(info.id);
    const does = (method) => () => ask('page.' + method, { id });
    return Object.freeze(Object.assign({}, info, {
      navigate: async (url, opts) => makePage(await ask('page.navigate', { id, options: load(Object.assign({}, opts || {}, { url })) })),
      back: does('back'),
      forward: does('forward'),
      reload: does('reload'),
      stop: does('stop'),
      close: does('close'),
      state: async () => makePage(await ask('page.state', { id })),
      evaluate: (script, arg) => ask('page.evaluate', { id, body: body(script), arg: arg === undefined ? null : arg }),
      addScript: (script, opts) => ask('page.addScript', {
        id, source: typeof script === 'function' ? `(${script.toString()})();` : String(script), runAt: opts && opts.runAt ? String(opts.runAt) : 'start' }),
      record: (kind, on) => ask('page.record', { id, kind: String(kind), on: on !== false }),
    }));
  };
  const makeWeb = (task) => Object.freeze({
    open: async (opts) => makePage(await ask('web.open', of(task, { options: load(typeof opts === 'string' ? { url: opts } : (opts || {})) }))),
    pages: async () => (await ask('web.pages', of(task))).map(makePage),
  });
  const makePrompt = (task) => {
    const about = (o) => ({ id: text(o.id), title: text(o.title), message: text(o.message) });
    return Object.freeze({
      form: async (o) => wait('prompt.form', of(task, { fields: (o && o.fields) || [], question: about(o || {}) })),
      files: async (list) => {
        const files = Array.from(list || []);
        const chosen = await wait('prompt.files', of(task, { files: files.map((f) => {
          const { name, path, size } = typeof f === 'string' ? { name: f } : f;
          return { name: String(name), path: text(path) || '', size: number(size) };
        }) }));
        return chosen ? chosen.map((i) => files[i]) : null;
      },
      folder: async (o) => {
        const info = await wait('prompt.folder', of(task, { write: !!(o && o.write), again: !!(o && o.again), question: about(o || {}) }));
        return info && makeFolder(info);
      },
      page: async (o) => wait('prompt.page', of(task, { entry: text(o && o.entry), params: (o && o.params) === undefined ? null : o.params, question: about(o || {}) })),
      web: async (o, work) => {
        if (typeof work !== 'function') throw new TypeError('prompt.web expects a function that watches the page');
        const question = about(o || {});
        const id = question.id = question.id || 'web:' + (question.title || '');
        const opened = await wait('prompt.web', of(task, { url: text(o && o.url), question }));
        if (!opened) return null;
        if (!opened.page) return opened.answer;
        // The user closing the page ends the wait, whatever the function still does.
        const closed = wait('prompt.closed', of(task, { id })).then(() => null);
        let answer = null;
        try {
          answer = await Promise.race([Promise.resolve(makePage(opened.page)).then(work), closed]);
          return answer === undefined ? (answer = null) : answer;
        } finally {
          await wait('prompt.end', of(task, { id, answer }));
        }
      },
    });
  };

  // Raw sockets (permissions.sockets), held to the firewall: `connect` is that of WinterTC's Sockets API. Large things go
  // between a socket and a file of the program's folder without coming here (`save`, `sendFile`).
  const bytesOf = (chunk) => {
    const data = typeof chunk === 'string' ? new TextEncoder().encode(chunk) : g.__dm_bytes.toBytes(chunk);
    if (!data) throw new TypeError('a socket takes bytes or a string');
    return g.__dm_bytes.toBase64(data);
  };
  const makeNet = (task) => {
    // Gives back [answer, base64 of what was read].
    const net = (method, params, data) => host.start('net', of(task, { method, params, data: data === undefined ? null : data })).promise;
    const addressOf = (value) => {
      if (value && typeof value === 'object') return { hostname: String(value.hostname), port: Number(value.port) };
      const u = new URL('tcp://' + String(value));
      return { hostname: u.hostname.replace(/^\[|\]$/g, ''), port: Number(u.port) };
    };
    const written = ({ address, port }) => (address.includes(':') ? `[${address}]:${port}` : `${address}:${port}`);
    const makeSocket = (opening, options, tls) => {
      const over = {};
      over.promise = new Promise((resolve, reject) => { Object.assign(over, { resolve, reject }); });
      over.promise.catch(() => {});
      let id = null, info = null, isOver = false, hasRead = false, hasWritten = false;
      const opened = opening.then((i) => {
        id = i.socket;
        info = i;
        return { remoteAddress: written(i.remote), localAddress: written(i.local) };
      });
      opened.catch((e) => { isOver = true; over.reject(e); });
      const finish = async (e) => {
        if (isOver) return;
        isOver = true;
        if (e === undefined) over.resolve(); else over.reject(e);
        await opened.then(() => net('close', { socket: id }), () => {});
      };
      const use = async (method, params, data) => {
        await opened;
        if (isOver) throw new DOMException('the socket is closed', 'InvalidStateError');
        try { return await net(method, Object.assign({ socket: id }, params || {}), data); } catch (e) {
          if (e.name !== 'InvalidStateError' && e.name !== 'NotAllowedError' && e.name !== 'TypeError') finish(e);
          throw e;
        }
      };
      const half = async (which) => {
        if (which === 'read') hasRead = true; else hasWritten = true;
        if ((hasRead && hasWritten) || (hasRead && !options.allowHalfOpen)) await finish();
      };
      // Nothing is read before somebody asks: until then it may still become TLS, or go to a file.
      const readable = new ReadableStream({
        pull: async (controller) => {
          const [answer, data] = await use('read', { length: 65536 });
          if (!answer.ended) return controller.enqueue(g.__dm_bytes.fromBase64(data));
          controller.close();
          return half('read');
        },
        cancel: () => half('read'),
      }, { highWaterMark: 0 });
      const writable = new WritableStream({
        write: (chunk) => use('write', {}, bytesOf(chunk)).then(() => {}),
        close: async () => { await use('end'); await half('write'); },
        abort: () => finish(),
      });
      // `offset`, `length`: of the file. Without a length: until the end.
      const between = (method) => async (path, opts) => {
        const o = opts || {};
        let bytes = 0;
        for (;;) {
          const left = o.length == null ? null : Number(o.length) - bytes;
          if (left !== null && left <= 0) return bytes;
          const [answer] = await use(method, { path: String(path), offset: Number(o.offset || 0) + bytes, length: left });
          bytes += answer.bytes;
          if (typeof o.onProgress === 'function') o.onProgress(bytes);
          if (answer.ended) {
            if (method === 'save') await half('read');
            return bytes;
          }
        }
      };
      return Object.freeze({
        readable, writable, opened, closed: over.promise,
        secureTransport: tls, upgraded: tls === 'on' && options.secureTransport === 'starttls',
        close: async () => { await finish(); },
        startTls: (opts) => {
          if (tls !== 'starttls') throw new TypeError("startTls needs secureTransport: 'starttls'");
          const { alpn, sni } = Object.assign({}, options, opts || {});
          const upgraded = opened.then(() => net('startTls', { socket: id, serverName: sni || options.hostname, alpn: alpn || null })).then(() => info);
          return makeSocket(upgraded, options, 'on');
        },
        save: between('save'),
        sendFile: between('sendFile'),
      });
    };
    const answerOf = (promise) => promise.then(([answer]) => answer);
    return Object.freeze({
      connect: (address, opts) => {
        const { hostname, port } = addressOf(address);
        const options = Object.assign({ secureTransport: 'off', allowHalfOpen: false }, opts || {}, { hostname });
        const tls = options.secureTransport === 'on' ? { serverName: options.sni || hostname, alpn: options.alpn || null } : null;
        return makeSocket(answerOf(net('connect', { hostname, port, tls })), options, options.secureTransport);
      },
      // For others to connect to ("listen" in permissions.sockets). accept: the next one.
      listen: async (opts) => {
        const o = opts || {};
        const { socket, local } = await answerOf(net('listen', { hostname: text(o.hostname), port: number(o.port) }));
        return Object.freeze({
          port: local.port,
          accept: async () => makeSocket(Promise.resolve(await answerOf(net('accept', { socket }))), Object.assign({ allowHalfOpen: false }, o), 'off'),
          close: async () => { await net('close', { socket }); },
        });
      },
      // UDP. send(data, "host:port"), receive() -> { data, address, port }.
      bind: async (opts) => {
        const o = opts || {};
        const { socket, local } = await answerOf(net('bind', { hostname: text(o.hostname), port: number(o.port) }));
        return Object.freeze({
          port: local.port,
          send: async (data, address) => { await net('send', Object.assign({ socket }, addressOf(address)), bytesOf(data)); },
          receive: async () => {
            const [from, data] = await net('receive', { socket });
            return Object.assign({ data: g.__dm_bytes.fromBase64(data) }, from);
          },
          close: async () => { await net('close', { socket }); },
        });
      },
    });
  };

  // ffmpeg and ffprobe (MediaCore).
  const makeMedia = (task) => {
    const words = (args, o) => of(task, { args: Array.from(args || []), credentials: text(o.credentials) });
    // `signal` lets go of it, which ends it.
    const run = (method, params, signal) => {
      const { id, promise } = start('app.wait')(method, params);
      if (!signal) return promise;
      return new Promise((resolve, reject) => {
        const stop = () => { host.cancel(id); reject(signal.reason); };
        if (signal.aborted) return stop();
        signal.addEventListener('abort', stop, { once: true });
        promise.then(resolve, reject).finally(() => signal.removeEventListener('abort', stop));
      });
    };
    return {
      ffmpeg: async (args, opts) => {
        const o = opts || {};
        if (typeof o.onProgress !== 'function') { await run('media.ffmpeg', words(args, o), o.signal); return; }
        const id = await run('media.start', words(args, o), o.signal);
        try {
          for (let report; (report = await run('media.next', { id }, o.signal));) o.onProgress(report);
        } catch (e) {
          ask('media.stop', { id }).catch(() => {});
          throw e;
        }
      },
      ffprobe: (what, opts) => run('media.ffprobe', words(
        Array.isArray(what) ? what : ['-show_format', '-show_streams', '-show_chapters', String(what)], opts || {}), opts && opts.signal),
    };
  };

  // What can be read of a file: so many bytes from its start, or [[from, to], ...].
  const ready = (file) => (typeof file.ready === 'number' ? Object.assign({}, file, { ready: file.ready > 0 ? [[0, file.ready]] : [] }) : file);
  const status = (s) => {
    if (!s || typeof s !== 'object' || s.needsLogin === undefined) return s;
    const { needsLogin, message } = s;
    return { needsLogin: { account: typeof needsLogin === 'string' ? needsLogin : null, message: text(message) } };
  };
  // What a program says of a task and has done for it.
  const makeTask = (task) => Object.assign({
    stages: (list) => { now('report.stages', of(task, { stages: Array.isArray(list) ? list : [] })); },
    progress: (p) => { now('report.progress', of(task, { progress: p || {} })); },
    fields: (changes) => { now('report.fields', of(task, { fields: changes || {} })); },
    files: (list) => { now('report.files', of(task, { files: Array.isArray(list) ? list.map(ready) : [] })); },
    state: (s) => { now('report.state', of(task, { state: status(s) })); },
    save: (value) => { now('report.save', of(task, { value: value === undefined ? null : value })); },
    setFileName: (name) => { now('report.setFileName', of(task, { name: String(name) })); },
    create: async (draft) => {
      const d = draft || {};
      return makeChild(task, await ask('subtasks.create', of(task, { order: {
        files: normalizeFiles(d.files || []), engine: text(d.engine), options: d.options || {}, firewall: d.firewall || null } })));
    },
    web: makeWeb(task),
    prompt: makePrompt(task),
    fs: makeFs(task),
    net: makeNet(task),
  }, makeMedia(task));

  const NEEDS = Symbol('indium.needs');
  const needs = (kind, account, message) => {
    const value = { needs: kind, account: text(account), message: text(message) };
    Object.defineProperty(value, NEEDS, { value: true });
    return Object.freeze(value);
  };
  const isNeeds = (v) => !!v && typeof v === 'object' && (v[NEEDS] === true || v.needs === 'login' || v.needs === 'settings');

  const indium = Object.assign({
    MessageError,
    apiVersion: now('context.apiVersion'),
    languages: Object.freeze(now('context.languages')),
    language: now('context.language'),
    texts: Object.freeze(now('context.texts')),
    needsLogin: (account, message) => needs('login', account, message),
    needsSettings: (message) => needs('settings', null, message),
    settings: now('context.settings'),
    storage,
    jar,
    log: (...args) => console.log(...args),
    operation: Object.freeze({ onRequest: on('request') }),
    on: (event, fn) => on('event:' + String(event))(fn),
    browser,
    tasks: Object.freeze({
      mine: () => ask('tasks.mine'),
      create: async (draft) => {
        const d = draft || {};
        return makeHandle(await ask('tasks.create', { draft: {
          files: normalizeFiles(d.files || []), name: d.name ? String(d.name) : null, folder: d.folder == null ? null : !!d.folder,
          engine: d.engine ? String(d.engine) : null, options: d.options || {}, origin: d.origin ? String(d.origin) : null,
          // The plugin's own name for this ask, handed back by onAnswer if the runtime ends first.
          request: text(d.request),
        } }));
      },
      onAnswer: on('answer'),
      handle: async (id) => makeHandle(await ask('tasks.handle', { id: String(id) })),
    }),
    engine: Object.freeze({
      onAdd: on('add'), onStart: on('start'), onUpdate: on('update'), onStop: on('stop'), onChild: on('child'), onPage: on('page'),
      onPriority: on('priority'),
    }),
    daemon: Object.freeze({ onTasks: on('tasks') }),
    task: (id) => {
      const task = String(id);
      return Object.freeze(Object.assign(makeTask(task), { id: task, fetch: (input, init) => g.fetch(input, Object.assign({}, init, { task })) }));
    },
  }, makeTask(null));
  Object.defineProperty(g, 'indium', { value: Object.freeze(indium), writable: false, configurable: false });

  // ---- What the app calls ----

  const handle = async (name, ...args) => {
    const fn = handlers[name];
    return typeof fn === 'function' ? fn(...args) : undefined;
  };
  // Whether an address, or a file, is for this engine, and what is there.
  const add = async ({ offer, options }) => {
    if (typeof handlers.add !== 'function') return 'asIs';
    if (offer.file) offer.file = makeFile(offer.file);
    let result;
    try {
      result = await handlers.add(Object.freeze(offer), options || {});
    } catch (e) {
      if (isNeeds(e)) result = e; else throw e;
    }
    if (result === true) return 'asIs';
    if (!result) return 'no';
    if (isNeeds(result)) {
      return result.needs === 'login' ? { needsLogin: { account: text(result.account), message: text(result.message) } } : { needsSettings: text(result.message) };
    }
    if (!Array.isArray(result.files)) throw new TypeError('onAdd answers null, true or { name, files }');
    return { files: { name: result.name ? String(result.name) : null, files: result.files.map((file) => normalizeTask(file, true)) } };
  };
  // What happened, under its name: { closed: "user" } is { type: "closed", by: "user" }.
  const happened = (page, detail) => {
    const [type, value] = Object.entries(detail)[0];
    return Object.assign({ type }, typeof value === 'string' ? { by: value } : value, { page: makePage(page) });
  };
  const methods = {
    'engine.starts': () => typeof handlers.start === 'function',
    'engine.add': add,
    'engine.start': ({ begin }) => handle('start', Object.assign({}, begin, {
      children: begin.children.map((c) => makeChild(begin.task, c)), pages: begin.pages.map(makePage), file: begin.file ? makeFile(begin.file) : null })),
    'engine.update': ({ task, change, files }) => handle('update', Object.assign({ task, files }, change)),
    'engine.child': ({ task, news, child }) => handle('child', { task, type: news, child: makeChild(task, child) }),
    // A page of no task is the interface's, or a daemon's own.
    'engine.page': ({ task, page, detail }) => {
      const event = happened(page, detail);
      return task == null && handlers['event:page'] ? handle('event:page', event) : handle('page', Object.assign({ task }, event));
    },
    'engine.priority': (event) => handle('priority', event),
    // { cancel: { deleteFiles, ... } } is { reason: 'cancel', deleteFiles, ... }.
    'engine.stop': ({ task, reason }) => handle('stop', typeof reason === 'string' ? { task, reason } : Object.assign({ task, reason: 'cancel' }, reason.cancel)),
    // The user saved the settings: new values first, then whoever asked (`indium.on('settings')`).
    'engine.settings': ({ settings, changed }) => {
      for (const key of Object.keys(indium.settings)) if (!(key in settings)) delete indium.settings[key];
      Object.assign(indium.settings, settings);
      return handle('event:settings', { settings: indium.settings, changed });
    },
    'daemon.tasks': ({ tasks }) => handle('tasks', tasks),
    'daemon.task': ({ task }) => handle('event:task', Object.freeze({ type: 'task', task })),
    // { tabCreated: {...} }, as `indium.on` has it. Whether a page may leave is for the handler to say.
    'daemon.browser': async ({ event }) => {
      const [name, payload] = Object.entries(event)[0];
      return name === 'openApp' ? (await g.__indium_event(name, payload)) === true : heard(name, payload);
    },
    'daemon.answer': ({ request, task }) => handle('answer', request, makeHandle(task)),
  };
  const define = (name, value) => Object.defineProperty(g, name, { value, writable: false, configurable: true });
  define('__indium_call', async (method, params) => {
    const value = await methods[method](params);
    return value === undefined ? null : value;
  });
  // An event for the interface: tab payloads become tab objects.
  define('__indium_event', async (name, payload) => {
    const fn = handlers['event:' + name];
    if (typeof fn !== 'function') return null;
    const e = Object.assign({ type: String(name) }, payload || {});
    for (const key of ['tab', 'opener']) if (e[key]) e[key] = makeTab(e[key]);
    const value = await fn(Object.freeze(e));
    return value === undefined ? null : value;
  });
  // For events where making no task is an answer, too: whether a handler heard it to its end.
  const heard = async (name, payload) => {
    if (typeof handlers['event:' + name] !== 'function') return false;
    await g.__indium_event(name, payload);
    return true;
  };
  define('__indium_heard', heard);
  // A page's /api/... request: always answers { status, headers, body | bodyBase64 }.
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
