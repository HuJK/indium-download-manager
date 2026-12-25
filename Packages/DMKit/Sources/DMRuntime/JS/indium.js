// The plugin API of Indium's own plugins (plugin format v2, docs/architecture-next.md sections 4-6),
// on top of the DMRuntime prelude. One script per area:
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
//     indium.engine.onStart(async (start) => ...)      start: { task, descriptor, saved, children, options, pages,
//                                                              files: [{ name, path, size }] (where each goes),
//                                                              kind: "file" | "folder" | "unknown", name, choose, file }
//       descriptor.requests: what the task is made of, in the order of files. file: the file the user picked, or null.
//       choose: the user wants to choose from the files and has not seen a list: indium.prompt.files(files) asks them.
//       kind: a file task keeps one of the files it reports; an unknown one becomes a file task when there is one in
//       the end, else a folder task. Only reported files are kept. A folder task keeps all in its folder.
//       name: what the user called it; null: indium.setFileName(name) may name it (a folder once), until the end.
//     indium.engine.onUpdate(async (update) => ...)    update: { options } or { descriptor }
//     indium.engine.onPriority(async (event) => ...)   event: { files: [{ path, rank, ranges, times }] }: what somebody plays. rank 1
//       plays now, 2 comes next, the others as usual. ranges: [[start, end], ...], the bytes that are needed soon, the most
//       urgent first. times: the same in seconds, on the film's own clock, where it is played by time (the size is not known);
//       one of the two is empty, or both. They only say what comes first: all of the file is still to be fetched, in the end
//       also what was left out. Each event is all there is: what an earlier one had and this one has not is not urgent any more; an
//       empty list: nothing plays. start.priority has it, too. An engine without it still works: the file only plays once it
//       is finished, or when it gets there.
//     indium.engine.onStop(async (stop) => ...)        stop: { reason: "pause" | "background" | "cancel" }
//     indium.engine.onChild(async (event) => ...)      event: { type: "progress" | "finished" | "failed" | "state", child }
//     indium.engine.onPage(async (event) => ...)       event: { type, page, ... }, of the task's web pages (below):
//       navigation { state: "committed" | "finished" | "failed", error }, message { data, url, mainFrame } (host.post),
//       download { ref, url, method, name, size, mime, content: "http" | "blob" | "data" | "other" }, mediaSource { ref, title, url },
//       closed { by }. indium.create({ files: [{ ref }] }) gives what was found to a subtask, on the engine it needs;
//       once, and before the handler is done. Nobody took it: the download is cancelled, the video just plays.
//     Reports: indium.progress({ received, expected, phase, info }), indium.files([{ path, size, received, ready, film }]),
//                ready: what of an unfinished file can be read already, so many bytes from its start or [[from, to], ...]:
//                then it plays while it downloads. Left out: once it is finished. film: { from, to, live, lost }, seconds on
//                its own clock: what can be had of a film that is played by time (live: how far one can look back), and
//                [[from, to], ...] that does not come any more.
//              indium.state("running" | "seeding" | "completed" | { failed: msg } | { needsUser: msg }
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
//              nobody sees it; await indium.web.pages(). A page: { id, url, title, loading, given, moved,
//              navigate(url, { until, timeout }), back(), forward(), reload(), stop(), state(), evaluate(fn | body, arg),
//              addScript(fn | source, { runAt }), record("mse", on), close() }. One the program opened closes when the
//              program ends (paused, in the background); a given one (a tab, in start.pages) when the task does.
//     A file the user picked: { name, size, type, read(offset, length) -> Uint8Array (at most 16 MB), save(path) }; save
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
//              h264_videotoolbox and hevc_videotoolbox encode; libvpx, libvpx-vp9, libopus, libmp3lame, aac too.
//            await indium.ffprobe("file") -> { streams, format, chapters }, or ([arguments]) -> its JSON.
//     Task folder: indium.fs.writeText(path, text), appendText, readText(path), writeBase64, appendBase64,
//                  readBase64(path, offset?, length?) (a piece: at most 16 MB), size(path), exists(path),
//                  move(from, to), remove(path), list()
//
//   Daemon (type "daemon", runtime.entry): one runtime for the whole plugin, ended when nothing needs it
//   (and at any time) and started again; the app keeps the task records:
//     indium.daemon.onTasks(async (tasks) => ...)   first thing after a start: [{ task, title, state, descriptor, saved }]
//     indium.engine.onAdd / onStart / onUpdate / onPriority / onStop / onChild / onPage as above, each payload but onAdd's with
//       its `task` id.
//       Return quickly: work started there keeps running in the runtime.
//     indium.operation.onRequest: its pages' /api/... requests (the pages are runtime.pages).
//     indium.task(id): { id, progress, files, state, save, setFileName, create, web, prompt, fetch, ffmpeg, ffprobe, fs } of one task. Use its fetch for
//       whatever is downloaded for the task: the app holds it to the task's own firewall (start.descriptor.firewall)
//       besides the plugin's.
//     indium.fs: the plugin's own data folder, shared by its tasks.
//
//   Both: indium.settings (values), indium.storage.get/set/remove/keys, indium.log(...)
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
    return { url: r.url, method: r.method, headers: r.headers, body: r.body, cookies: r.cookies, labels: r.labels,
      proxy: r.proxy, fingerprint: r.fingerprint, skipVerify: r.skipVerify };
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

  // A file as programs name it: an address, or { name, path, size, url | request | ref, labels }.
  const normalizeTask = (item, own) => {
    let t = typeof item === 'string' ? { request: item } : (item || {});
    // A request the app saw (a download event's `ref`): the app fills in the request itself.
    // One or the other: with it there is no address, header or cookie to give.
    // A tab of the plugin's own browser: it moves into the task (engine "self" with "webview" in its parameters).
    if (t.webview) t = Object.assign({}, t, { ref: 'tab:' + (t.webview.id || t.webview) });
    if (t.ref) {
      if (t.url || t.request) throw new TypeError('a file has either a ref or a url / request, not both');
      t = Object.assign({}, t, { request: { url: 'indium-ref:' + encodeURIComponent(String(t.ref)) } });
    }
    const file = { name: t.name ? String(t.name) : '', path: t.path ? String(t.path) : '', size: typeof t.size === 'number' ? t.size : null };
    if (t.labels) file.labels = t.labels;
    // In an engine's list: the request it was asked about.
    if (own !== true || t.request || t.url) file.request = normalizeRequest(t.request || t.url);
    return file;
  };
  const normalizeDraft = (draft) => ({
    name: draft.name ? String(draft.name) : null,
    engine: draft.engine ? String(draft.engine) : null,
    options: draft.options || {},
    origin: draft.origin ? String(draft.origin) : null,
    files: (draft.files || []).map((file) => normalizeTask(file)),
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
    // MSE recording, and the detection of videos that go full screen, on or off; without `on` they only tell which.
    record: (kind, on) => browserCall('record', { kind: String(kind), on: typeof on === 'boolean' ? on : null }),
    detect: (kind, on) => browserCall('detect', { kind: String(kind), on: typeof on === 'boolean' ? on : null }),
    // The next navigation goes to the background session (plan section 10): once, within `timeout` seconds.
    backgroundRoute: (opts) => browserCall('backgroundRoute', {
      on: !(opts === false || (opts && opts.on === false)),
      timeout: opts && typeof opts.timeout === 'number' ? opts.timeout : null,
    }),
  });

  // A subtask: a snapshot with methods.
  const makeChild = (task, info) => {
    const id = String(info.id);
    const act = (action) => () => host.start('indium.child', Object.assign({ id, action }, task == null ? {} : { task })).promise;
    return Object.freeze(Object.assign({}, info, { id, pause: act('pause'), resume: act('resume'), remove: act('remove') }));
  };

  // Pages of the program's own (`indium.web`), files it was given, and what it asks the user (`indium.prompt`). The app
  // has the pages and the files; the program has a code for each, and calls their methods with it.
  const of = (task, args) => (task == null ? args : Object.assign({ task }, args));
  const methodOf = (task, handle) => (method, extra) => host.start('indium.handle', of(task, Object.assign({}, extra || {}, { handle, method }))).promise;
  const makeFile = (task, info) => {
    const use = methodOf(task, String(info.handle));
    return Object.freeze({
      name: info.name, size: info.size, type: info.type,
      read: async (offset, length) => g.__dm_bytes.fromBase64(await use('read', { offset: Number(offset), length: Number(length) })),
      save: async (path) => { await use('save', { path: String(path) }); },
    });
  };
  const body = (script) => (typeof script === 'function' ? `return await (${script.toString()})(arg);` : String(script));
  const makePage = (task, info) => {
    if (!info || typeof info !== 'object') return null;
    const id = String(info.id);
    const pageCall = methodOf(task, id);
    return Object.freeze(Object.assign({}, info, {
      navigate: async (url, opts) => makePage(task, await pageCall('navigate', Object.assign({}, opts || {}, { url: String(url) }))),
      back: () => pageCall('back'),
      forward: () => pageCall('forward'),
      reload: () => pageCall('reload'),
      stop: () => pageCall('stop'),
      state: async () => makePage(task, await pageCall('state')),
      evaluate: (script, arg) => pageCall('evaluate', { body: body(script), arg: arg === undefined ? null : arg }),
      addScript: (script, opts) => pageCall('addScript', {
        source: typeof script === 'function' ? `(${script.toString()})();` : String(script), runAt: opts && opts.runAt ? String(opts.runAt) : 'start' }),
      record: (kind, on) => pageCall('record', { kind: String(kind), on: on !== false }),
      close: () => pageCall('close'),
    }));
  };
  const makeWeb = (task) => Object.freeze({
    open: async (opts) => {
      const o = typeof opts === 'string' ? { url: opts } : (opts || {});
      return makePage(task, await host.start('indium.web', of(task, { action: 'open', url: o.url == null ? null : String(o.url),
        userAgent: o.userAgent, record: o.record, timeout: o.timeout, until: o.until })).promise);
    },
    pages: async () => (await host.start('indium.web', of(task, { action: 'pages' })).promise).map((p) => makePage(task, p)),
  });
  const makePrompt = (task) => {
    const promptCall = (args) => host.start('indium.prompt', of(task, args)).promise;
    const ask = (kind, o) => promptCall(Object.assign({}, o || {}, { action: 'ask', kind }));
    const plain = (kind) => async (o) => {
      const answer = await ask(kind, o);
      return answer ? answer.value : null;
    };
    return Object.freeze({
      form: plain('form'),
      files: async (list) => {
        const files = Array.from(list || []);
        const answer = await ask('files', { files: files.map((f) => {
          const { name, path, size } = typeof f === 'string' ? { name: f } : f;
          return { name: String(name), path: path ? String(path) : '', size: typeof size === 'number' ? size : null };
        }) });
        return answer ? answer.value.map((i) => files[i]) : null;
      },
      page: plain('page'),
      web: async (o, work) => {
        if (typeof work !== 'function') throw new TypeError('prompt.web expects a function that watches the page');
        const opened = await ask('web', o);
        if (!opened) return null;
        if (!opened.page) return opened.value;
        const { id } = opened;
        // The user closing the page ends the wait, whatever the function still does.
        const closed = promptCall({ action: 'closed', id }).then(() => null);
        let value = null;
        try {
          value = await Promise.race([Promise.resolve(makePage(task, opened.page)).then(work), closed]);
          return value === undefined ? (value = null) : value;
        } finally {
          await promptCall({ action: 'end', id, value });
        }
      },
    });
  };

  // ffmpeg and ffprobe (MediaCore): `id` tells runs apart for their progress.
  const watchers = new Map();
  let runs = 0;
  const media = (tool, args, task, opts) => {
    const id = ++runs;
    const o = opts || {};
    if (typeof o.onProgress === 'function') watchers.set(id, o.onProgress);
    const { id: op, promise } = host.start('indium.media', Object.assign({
      id, tool, args: Array.from(args || []), credentials: o.credentials == null ? null : String(o.credentials) }, task == null ? {} : { task }));
    const signal = o.signal;
    const ended = promise.finally(() => watchers.delete(id));
    if (!signal) return ended;
    return new Promise((resolve, reject) => {
      const stop = () => { watchers.delete(id); host.cancel(op); reject(signal.reason); };
      if (signal.aborted) return stop();
      signal.addEventListener('abort', stop, { once: true });
      ended.then(resolve, reject).finally(() => signal.removeEventListener('abort', stop));
    });
  };

  // The engine reports; a daemon's name their task.
  function reports(task) {
    const with_ = (args) => (task == null ? args : Object.assign({ task }, args));
    const r = {
      id: task,
      progress: (p) => { call('progress', with_(Object.assign({}, p || {}))); },
      files: (list) => { call('files', with_({ files: Array.isArray(list) ? list : [] })); },
      state: (s) => { call('state', with_(typeof s === 'string' ? { state: s } : Object.assign({}, s || {}))); },
      save: (value) => { call('save', with_({ value: value === undefined ? null : value })); },
      create: async (draft) => {
        const d = draft || {};
        const { engine, files, options } = normalizeDraft(d);
        return makeChild(task, await host.start('indium.create', with_({ files, engine, options, firewall: d.firewall || null })).promise);
      },
      setFileName: (name) => { call('setFileName', with_({ name: String(name) })); },
      ffmpeg: async (args, opts) => { await media('ffmpeg', args, task, opts); },
      ffprobe: async (what, opts) => JSON.parse(await media('ffprobe', ['-of', 'json'].concat(
        Array.isArray(what) ? what : ['-show_format', '-show_streams', '-show_chapters', String(what)]), task, opts)),
      web: makeWeb(task),
      prompt: makePrompt(task),
    };
    if (task != null) {
      r.fs = makeFs((args) => call('fs', with_(args)));
      r.fetch = (input, init) => g.fetch(input, Object.assign({}, init, { task }));
    }
    return task == null ? r : Object.freeze(r);
  }

  const NEEDS = Symbol('indium.needs');
  const needs = (kind, account, message) => {
    const value = { needs: kind, account: account == null ? null : String(account), message: message == null ? null : String(message) };
    Object.defineProperty(value, NEEDS, { value: true });
    return Object.freeze(value);
  };
  const isNeeds = (v) => !!v && typeof v === 'object' && (v[NEEDS] === true || v.needs === 'login' || v.needs === 'settings');

  const reader = { languages: Object.freeze([]), language: null, texts: Object.freeze({}) };
  const indium = {
    MessageError,
    get languages() { return reader.languages; },
    get language() { return reader.language; },
    get texts() { return reader.texts; },
    needsLogin: (account, message) => needs('login', account, message),
    needsSettings: (message) => needs('settings', null, message),
    settings: {},
    storage,
    fs,
    jar,
    log: (...args) => console.log(...args),
    operation: Object.freeze({ onRequest: on('request') }),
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
      onAdd: on('add'), onStart: on('start'), onUpdate: on('update'), onStop: on('stop'), onChild: on('child'), onPage: on('page'),
      onPriority: on('priority'),
    }),
    daemon: Object.freeze({ onTasks: on('tasks') }),
    task: (id) => reports(String(id)),
  };
  Object.assign(indium, reports(null));
  delete indium.id;
  Object.defineProperty(g, 'indium', { value: Object.freeze(indium), writable: false, configurable: false });

  const define = (name, value) => Object.defineProperty(g, name, { value, writable: false, configurable: true });
  define('__indium_media', (id, report) => {
    const watch = watchers.get(id);
    if (watch) watch(report);
  });
  define('__indium_install', (config) => {
    Object.assign(indium.settings, (config && config.settings) || {});
    reader.languages = Object.freeze(((config && config.languages) || []).map(String));
    reader.language = (config && config.language) || null;
    reader.texts = Object.freeze({ ...((config && config.texts) || {}) });
  });
  // The user saved the settings: new values first, then whoever asked (`indium.on('settings')`).
  define('__indium_settings', async (change) => {
    const now = change.settings || {};
    for (const key of Object.keys(indium.settings)) if (!(key in now)) delete indium.settings[key];
    Object.assign(indium.settings, now);
    const fn = handlers['event:settings'];
    if (typeof fn === 'function') await fn({ settings: indium.settings, changed: change.changed || [] });
    return null;
  });
  define('__indium_has', (name) => typeof handlers[name] === 'function');
  define('__indium_dispatch', async (name, payload) => {
    const fn = handlers[name];
    if (typeof fn !== 'function') return null;
    if (payload && payload.child) payload.child = makeChild(payload.task, payload.child);
    if (payload && payload.file) payload.file = makeFile(payload.task, payload.file);
    if (payload && payload.page) payload.page = makePage(payload.task, payload.page);
    if (payload && payload.pages) payload.pages = payload.pages.map((p) => makePage(payload.task, p));
    if (payload && payload.children) payload.children = payload.children.map((c) => makeChild(payload.task, c));
    const value = await fn(payload);
    return value === undefined ? null : value;
  });
  // Whether an address, or a file, is for this engine, and what is there: null, true, { name, files } or { needs }.
  define('__indium_add', async (request, options) => {
    const fn = handlers.add;
    if (typeof fn !== 'function') return true;
    if (request.file) request.file = makeFile(null, request.file);
    let result;
    try {
      result = await fn(Object.freeze(request), options || {});
    } catch (e) {
      if (isNeeds(e)) result = e; else throw e;
    }
    if (result === true) return true;
    if (!result) return null;
    if (isNeeds(result)) return { needs: String(result.needs), account: result.account || null, message: result.message || null };
    const { files } = result;
    if (!Array.isArray(files)) throw new TypeError('onAdd answers null, true or { name, files }');
    return { name: result.name ? String(result.name) : null, files: files.map((file) => normalizeTask(file, true)) };
  });
  // An event from the app: tab payloads become tab objects.
  define('__indium_event', async (name, payload) => {
    const fn = handlers['event:' + name];
    if (typeof fn !== 'function') return null;
    const e = Object.assign({ type: String(name) }, payload || {});
    for (const key of ['tab', 'opener']) if (e[key]) e[key] = makeTab(e[key]);
    if (e.page && name === 'page') e.page = makePage(null, e.page);
    const value = await fn(Object.freeze(e));
    return value === undefined ? null : value;
  });
  // For events where making no task is an answer, too: whether a handler heard it to its end.
  define('__indium_heard', async (name, payload) => {
    if (typeof handlers['event:' + name] !== 'function') return false;
    await globalThis.__indium_event(name, payload);
    return true;
  });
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
