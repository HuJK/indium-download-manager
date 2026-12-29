// Gopeed extension API (`gopeed@2`) on top of the DMRuntime prelude.
// Written from Gopeed's public extension documentation; no Gopeed source code is used.
//
// Swift drives one event like this:
//   __gopeed_install(config)              once per runtime
//   __gopeed_task_ctx(event, task, error) onStart / onError / onDone only: builds ctx.task
//   __gopeed_reset(); <entry script>      per matching script: the entry registers its handlers
//   __gopeed_dispatch(event)              awaits the handler with the shared ctx
//   __gopeed_result()                     onResolve -> { req: ctx.req, res: ctx.res }
//   __gopeed_task_result()                task events -> { req: ctx.task.meta.req, continued }
//
// Blob URLs (gopeed.runtime.blob) outlive the event: Swift keeps this runtime alive while it owns
// some, and later calls __gopeed_blob_open(id, openID) to produce the file.
(() => {
  'use strict';
  const g = globalThis;
  const host = g.__dm_host;
  const bytes = g.__dm_bytes;
  const define = (obj, name, value) =>
    Object.defineProperty(obj, name, { value, writable: true, configurable: true, enumerable: false });
  const expose = (name, value) => define(g, name, value);

  class MessageError extends Error {
    constructor(message) {
      super(message);
      this.name = 'MessageError';
    }
  }
  expose('MessageError', MessageError);

  // From here on this runtime's requests look like that browser's ('none': like nobody's in particular).
  expose('__gopeed_setFingerprint', (name) => { host.call('fetch.fingerprint', { name: String(name ?? '') }); });

  const handlers = Object.create(null);
  let ctx = null;
  let taskControl = { continued: false };

  const register = (event) => (fn) => {
    if (typeof fn !== 'function') throw new TypeError(`gopeed.events.${event} expects a function`);
    handlers[event] = fn;
  };

  const log = (level) => (...args) => console[level](...args);

  const abortReason = (signal) =>
    signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');

  // An async host op that is cancelled when `signal` aborts.
  function hostTask(op, args, signal) {
    const { id, promise } = host.start(op, args);
    if (!signal) return promise;
    if (signal.aborted) {
      host.cancel(id);
      return Promise.reject(abortReason(signal));
    }
    return new Promise((resolve, reject) => {
      const onAbort = () => {
        host.cancel(id);
        reject(abortReason(signal));
      };
      signal.addEventListener('abort', onAbort, { once: true });
      promise.then(
        (v) => { signal.removeEventListener('abort', onAbort); resolve(v); },
        (e) => { signal.removeEventListener('abort', onAbort); reject(e); });
    });
  }

  // ------------------------------------------------------------ files on the host (media.*)

  const CHUNK = 1 << 20;

  function writeChunk(file, chunk, openID) {
    const view = typeof chunk === 'string' ? new TextEncoder().encode(chunk) : bytes.toBytes(chunk);
    if (!view) throw new TypeError('stream chunks must be Uint8Array, ArrayBuffer or string');
    for (let i = 0; i < view.length; i += CHUNK) {
      host.call('media.append', { file, open: openID, data: bytes.toBase64(view.subarray(i, i + CHUNK)) });
    }
  }

  // Drains a ReadableStream into a host file; returns its token.
  async function spoolStream(stream, openID, signal) {
    const file = host.call('media.create', { open: openID });
    const reader = stream.getReader();
    const onAbort = () => { reader.cancel(abortReason(signal)).catch(() => {}); };
    signal.addEventListener('abort', onAbort, { once: true });
    try {
      for (;;) {
        if (signal.aborted) throw abortReason(signal);
        const { value, done } = await reader.read();
        if (done) break;
        writeChunk(file, value, openID);
      }
      if (signal.aborted) throw abortReason(signal);
      return file;
    } catch (e) {
      host.call('media.release', { file });
      reader.cancel(e).catch(() => {});
      throw e;
    } finally {
      signal.removeEventListener('abort', onAbort);
    }
  }

  // ------------------------------------------------------------ gopeed.runtime.ffmpeg (the media core, MediaCore)

  // Streams returned by ffmpeg.merge carry this hook so the host can take the merged file directly
  // instead of reading it back through JS.
  const HOST_FILE = Symbol('hostFile');

  function headerObject(init) {
    const out = {};
    for (const [name, value] of new Headers(init ?? {})) out[name] = value;
    return out;
  }

  function checkDescriptor(input, what, name) {
    if (!input || typeof input !== 'object' || typeof input.url !== 'string' || input.url === '') {
      throw new TypeError(`ffmpeg.${what}: ${name} must be { url, headers? } or a ReadableStream`);
    }
  }

  function spoolInput(input, what, name, openID, signal) {
    if (input instanceof ReadableStream) return spoolStream(input, openID, signal);
    checkDescriptor(input, what, name);
    return hostTask('media.download', { url: input.url, headers: headerObject(input.headers), open: openID }, signal);
  }

  // A stream of what FFmpeg makes, once somebody reads it. `gather` gives the inputs, by name (a missing one is left
  // out); then the host makes a file of them with `op`.
  function produced(what, op, gather, options, external) {
    let started = null;
    // Runs once: gathers the inputs as host files, then makes the output. Resolves to a file token.
    const run = (openID, signal) => {
      if (started) return started;
      const controller = new AbortController();
      const follow = (s) => {
        if (!s) return;
        if (s.aborted) controller.abort(s.reason);
        else s.addEventListener('abort', () => controller.abort(s.reason), { once: true });
      };
      follow(signal);
      follow(external);
      const inner = controller.signal;
      started = (async () => {
        let inputs;
        try {
          inputs = await gather(inner);
          const names = Object.keys(inputs).filter((name) => inputs[name] !== undefined && inputs[name] !== null);
          const files = await Promise.all(names.map((name) => spoolInput(inputs[name], what, name, openID, inner)));
          return await hostTask(op, { ...options, ...Object.fromEntries(names.map((name, i) => [name, files[i]])), open: openID }, inner);
        } catch (e) {
          for (const s of Object.values(inputs ?? {})) if (s instanceof ReadableStream && !s.locked) s.cancel(e).catch(() => {});
          throw e;
        } finally {
          // Like Gopeed, the signal handed to inputs() also aborts on completion.
          if (!inner.aborted) controller.abort();
        }
      })();
      return started;
    };

    // Either the host takes the file (HOST_FILE) or JS reads it back, not both.
    let owner = null;
    const claim = (who) => {
      if (owner && owner !== who) throw new TypeError(`the ${what} output was already consumed`);
      owner = who;
    };
    let file = null;
    let offset = 0;
    // highWaterMark 0: nothing starts until someone reads.
    const stream = new ReadableStream({
      async pull(c) {
        claim('js');
        if (file === null) file = await run(null, undefined);
        const chunk = host.call('media.read', { file, offset, length: CHUNK });
        if (chunk.data) {
          const view = bytes.fromBase64(chunk.data);
          offset += view.length;
          c.enqueue(view);
        }
        if (chunk.eof) {
          host.call('media.release', { file });
          c.close();
        }
      },
      cancel() {
        if (file !== null) host.call('media.release', { file });
      },
    }, { highWaterMark: 0 });
    define(stream, HOST_FILE, (openID, signal) => {
      claim('host');
      return run(openID, signal);
    });
    return stream;
  }

  const oneOf = (what, name, value, list) => {
    if (!list.includes(value)) throw new TypeError(`ffmpeg.${what}: ${name} "${value}" is not supported (${list.join(', ')})`);
    return value;
  };
  const argList = (args) => (args === undefined || args === null ? [] : Array.from(args, String));

  function merge(options) {
    if (options === null || typeof options !== 'object') throw new TypeError('ffmpeg.merge expects an options object');
    const factory = options.inputs;
    if (factory !== undefined) {
      if (typeof factory !== 'function') throw new TypeError('ffmpeg.merge: inputs must be a function');
      if (options.video !== undefined || options.audio !== undefined) {
        throw new TypeError('ffmpeg.merge: inputs cannot be combined with video/audio');
      }
    } else {
      for (const name of ['video', 'audio']) if (!(options[name] instanceof ReadableStream)) checkDescriptor(options[name], 'merge', name);
    }
    const format = oneOf('merge', 'format', String(options.format ?? 'mp4').toLowerCase(), ['mp4', 'mkv', 'webm', 'mpegts']);
    return produced('merge', 'media.merge', async (signal) => {
      const inputs = factory ? await factory({ signal }) : options;
      if (!inputs || typeof inputs !== 'object') throw new TypeError('ffmpeg.merge: inputs() must return { video, audio }');
      return { video: inputs.video, audio: inputs.audio, subtitle: inputs.subtitle ?? options.subtitle };
    }, { format, args: argList(options.args) }, options.signal);
  }

  function convert(options) {
    if (options === null || typeof options !== 'object') throw new TypeError('ffmpeg.convert expects an options object');
    if (!(options.input instanceof ReadableStream)) checkDescriptor(options.input, 'convert', 'input');
    const output = options.output ?? {};
    const video = output.video === false || output.video === null ? {} : output.video ?? {};
    const audio = output.audio === false || output.audio === null ? {} : output.audio ?? {};
    const text = (v) => (v === undefined || v === null ? null : String(v));
    const wanted = {
      format: oneOf('convert', 'format', String(output.format ?? '').toLowerCase(), ['mp3', 'm4a', 'mp4', 'webm', 'mkv']),
      videoCodec: video.codec == null ? null : oneOf('convert', 'video codec', String(video.codec).toLowerCase(), ['h264', 'hevc', 'vp8', 'vp9', 'copy']),
      audioCodec: audio.codec == null ? null : oneOf('convert', 'audio codec', String(audio.codec).toLowerCase(), ['aac', 'mp3', 'opus', 'alac', 'flac', 'copy']),
      videoBitrate: text(video.bitrate), audioBitrate: text(audio.bitrate), args: argList(options.args ?? output.args),
    };
    return produced('convert', 'media.convert', async () => ({ input: options.input }), wanted, options.signal);
  }

  const ffmpeg = Object.freeze({
    merge, convert, supportsInputFactory: true, supportsProducerProgress: true, supportsSubtitleInput: true, supportsChapters: false,
  });

  // ------------------------------------------------------------ gopeed.runtime.blob

  const blobs = new Map(); // id -> { source, used }
  const opens = new Map(); // openID -> AbortController

  const blob = Object.freeze({
    async createObjectURL(source, options) {
      if (source === undefined || source === null) throw new TypeError('createObjectURL needs a source');
      const opts = options ?? {};
      const size = opts.size === undefined || opts.size === null ? null : Number(opts.size);
      const reg = host.call('gopeed.blob.register', {
        contentType: String(opts.contentType ?? opts.type ?? (source instanceof Blob ? source.type : '')),
        size: Number.isFinite(size) && size >= 0 ? size : null,
      });
      blobs.set(reg.id, { source, used: false });
      return reg.url;
    },
    async revokeObjectURL(url) {
      const r = host.call('gopeed.blob.revoke', { url: String(url) });
      if (r && r.id) blobs.delete(r.id);
    },
  });

  // Turns an opener result into a host file token.
  async function materialize(source, openID, signal) {
    if (source && typeof source[HOST_FILE] === 'function') return source[HOST_FILE](openID, signal);
    if (source instanceof ReadableStream) return spoolStream(source, openID, signal);
    let data = source;
    if (data instanceof Blob) data = await data.bytes();
    if (typeof data === 'string') data = new TextEncoder().encode(data);
    const view = bytes.toBytes(data);
    if (!view) throw new TypeError('a blob source must be a ReadableStream, Blob, ArrayBuffer, typed array or string');
    const file = host.call('media.create', { open: openID });
    writeChunk(file, view, openID);
    return file;
  }

  expose('__gopeed_blob_open', async (id, openID) => {
    const entry = blobs.get(id);
    if (!entry) throw new Error('this blob URL is no longer registered');
    const controller = new AbortController();
    opens.set(openID, controller);
    try {
      let source = entry.source;
      if (typeof source === 'function') {
        source = await source();
      } else {
        if (entry.used) throw new Error('this blob URL wraps a one-time stream that was already read');
        entry.used = true;
      }
      return { file: await materialize(source, openID, controller.signal) };
    } finally {
      opens.delete(openID);
    }
  });

  expose('__gopeed_blob_cancel', (openID) => {
    const controller = opens.get(openID);
    if (controller) controller.abort(new DOMException('Download cancelled', 'AbortError'));
  });

  // ------------------------------------------------------------ ctx.task for onStart / onError / onDone

  function method(obj, name, fn) {
    Object.defineProperty(obj, name, { value: fn, writable: true, configurable: true, enumerable: false });
  }

  function makeRequest(raw) {
    const extra = raw.extra ?? {};
    const req = {
      url: String(raw.url),
      rawUrl: String(raw.rawUrl ?? raw.url),
      extra: { method: String(extra.method ?? 'GET'), header: { ...(extra.header ?? {}) } },
      labels: { ...(raw.labels ?? {}) },
      proxy: { mode: 'follow', ...(raw.proxy ?? {}) },
      skipVerifyCert: raw.skipVerifyCert === true,
    };
    if (extra.body !== undefined && extra.body !== null) req.extra.body = String(extra.body);
    const ensureExtra = () => {
      if (!req.extra || typeof req.extra !== 'object') req.extra = {};
      if (!req.extra.header || typeof req.extra.header !== 'object') req.extra.header = {};
      return req.extra;
    };
    method(req, 'setUrl', (url) => { req.url = String(url); });
    method(req, 'setLabels', (labels) => {
      req.labels = {};
      for (const [k, v] of Object.entries(labels ?? {})) req.labels[k] = String(v);
    });
    method(req, 'putLabel', (key, value) => {
      if (!req.labels || typeof req.labels !== 'object') req.labels = {};
      req.labels[String(key)] = String(value);
    });
    method(req, 'delLabel', (key) => { if (req.labels) delete req.labels[String(key)]; });
    method(req, 'setMethod', (m) => { ensureExtra().method = String(m).toUpperCase(); });
    method(req, 'setBody', (body) => { ensureExtra().body = String(body); });
    method(req, 'setHeaders', (headers) => { ensureExtra().header = headerObject(headers); });
    method(req, 'putHeader', (name, value) => { ensureExtra().header[String(name)] = String(value); });
    method(req, 'delHeader', (name) => {
      const header = ensureExtra().header;
      const lower = String(name).toLowerCase();
      for (const k of Object.keys(header)) if (k.toLowerCase() === lower) delete header[k];
    });
    method(req, 'setTrackers', () => { throw new TypeError('setTrackers only applies to BitTorrent tasks'); });
    return req;
  }

  expose('__gopeed_task_ctx', (event, raw, errorMessage) => {
    const req = makeRequest(raw.meta.req);
    taskControl = { continued: false };
    const task = {
      id: raw.id,
      protocol: 'http',
      name: raw.name,
      status: raw.status,
      uploaded: 0,
      createdAt: raw.createdAt,
      updatedAt: raw.updatedAt,
      progress: raw.progress,
      meta: { req, opts: raw.meta.opts, res: raw.meta.res },
    };
    // Deprecated in Gopeed, still used by older extensions.
    method(task, 'setUrl', (url) => { task.meta.req.url = String(url); });
    if (event === 'onError') {
      method(task, 'continue', async () => { taskControl.continued = true; });
    }
    ctx = event === 'onError' ? { task, error: new Error(String(errorMessage ?? '')) } : { task };
  });

  expose('__gopeed_task_result', () => {
    const req = ctx && ctx.task && ctx.task.meta ? ctx.task.meta.req : null;
    return { req: req ? JSON.parse(JSON.stringify(req)) : null, continued: taskControl.continued };
  });

  // ------------------------------------------------------------ runtime.webview
  //
  // A page is a WKWebView in the app (Swift: PluginWebPage). Every call is async here; Gopeed answers some
  // synchronously, which `await` hides. Events reach JS by polling 'nextEvent' while anyone listens.

  const hostAsync = (op, args) => host.start(op, args).promise;
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

  // As in Gopeed, a function is sent as its source and a string as is; the page evaluates either and
  // calls the result with the arguments if it is a function.
  function executable(value) {
    if (typeof value === 'string') return value;
    if (typeof value === 'function') return `(${Function.prototype.toString.call(value)})`;
    throw new TypeError('execute expects a string or a function');
  }

  // Page-side helpers: written for this app, behaving like Gopeed's page methods.
  const PAGE = Object.freeze({
    focus: `(selector) => {
      const element = document.querySelector(selector);
      if (!element) throw new Error('no element matches ' + selector);
      element.focus();
      return true;
    }`,
    click: `async (selector, delay) => {
      const element = document.querySelector(selector);
      if (!element) throw new Error('no element matches ' + selector);
      if (element.scrollIntoView) element.scrollIntoView({ block: 'center', inline: 'center' });
      if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
      if (typeof element.click === 'function') element.click();
      else element.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
      return true;
    }`,
    type: `async (selector, text, delay) => {
      const element = document.querySelector(selector);
      if (!element) throw new Error('no element matches ' + selector);
      if (element.focus) element.focus();
      const editable = !('value' in element) && element.isContentEditable;
      if (!editable && !('value' in element)) throw new Error('cannot type into ' + selector);
      if (!editable && (element.disabled || element.readOnly)) throw new Error(selector + ' does not accept input');
      for (const ch of Array.from(String(text))) {
        if (editable) {
          element.textContent = (element.textContent || '') + ch;
        } else {
          const value = String(element.value ?? '');
          const start = typeof element.selectionStart === 'number' ? element.selectionStart : value.length;
          const end = typeof element.selectionEnd === 'number' ? element.selectionEnd : value.length;
          element.value = value.slice(0, start) + ch + value.slice(end);
          if (element.setSelectionRange) element.setSelectionRange(start + ch.length, start + ch.length);
        }
        element.dispatchEvent(new Event('input', { bubbles: true }));
        if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
      }
      return true;
    }`,
    selector: `(selector, visible, hidden) => {
      const element = document.querySelector(selector);
      const shown = (e) => {
        if (!e || e.hidden) return false;
        const style = getComputedStyle(e);
        const box = e.getBoundingClientRect();
        return style.display !== 'none' && style.visibility !== 'hidden' && box.width > 0 && box.height > 0;
      };
      if (hidden) return !shown(element);
      return visible ? shown(element) : element !== null;
    }`,
    condition: `async (expression, args) => {
      const target = (0, eval)(expression);
      const value = await (typeof target === 'function' ? target(...args) : target);
      return { matched: !!value, value: value === undefined ? null : value };
    }`,
  });

  const PAGE_EVENTS = ['url-changed', 'load', 'load-error', 'closed'];
  const delayOf = (opts) => Math.max(0, Number(opts && opts.delay) || 0);

  async function poll(opts, check) {
    const timeout = Number(opts && opts.timeoutMs) > 0 ? Number(opts.timeoutMs) : 10000;
    const interval = Number(opts && opts.pollIntervalMs) > 0 ? Number(opts.pollIntervalMs) : 100;
    const deadline = Date.now() + timeout;
    for (;;) {
      const result = await check();
      if (result.matched || Date.now() >= deadline) return result;
      await sleep(interval);
    }
  }

  function makePage(id) {
    const call = (method, args) => hostAsync('webview.page', Object.assign({}, args, { page: id, method }));
    const listeners = new Map();
    let listening = null;
    let ended = false;
    let closed = null; // what was said with 'closed'

    const tell = (handler, data) => {
      try {
        const result = handler(data);
        if (result && typeof result.then === 'function') {
          result.then(undefined, (e) => console.error('webview event handler failed:', e));
        }
      } catch (e) {
        console.error('webview event handler failed:', e);
      }
    };

    async function pump() {
      for (;;) {
        let event = null;
        try { event = await call('nextEvent'); } catch (_) { /* runtime closing */ }
        if (!event) break;
        if (event.event === 'closed') closed = event;
        for (const handler of (listeners.get(event.event) || []).slice()) tell(handler, event.data);
        if (closed) break;
      }
      ended = true;
      listeners.clear();
    }

    const execute = async (target, ...args) =>
      JSON.parse(await call('execute', { expression: executable(target), args: JSON.stringify(args) }));

    return Object.freeze({
      on: async (event, handler) => {
        const name = String(event);
        if (!PAGE_EVENTS.includes(name)) throw new TypeError(`unknown webview event: ${name}`);
        if (typeof handler !== 'function') throw new TypeError('handler must be a function');
        if (ended) {
          if (name === 'closed' && closed) tell(handler, closed.data);
          return () => {};
        }
        if (!listeners.has(name)) listeners.set(name, []);
        listeners.get(name).push(handler);
        if (!listening) listening = call('listen').then(() => { pump(); });
        await listening;
        let active = true;
        return () => {
          if (!active) return;
          active = false;
          const list = listeners.get(name) || [];
          const index = list.indexOf(handler);
          if (index >= 0) list.splice(index, 1);
        };
      },
      addInitScript: async (script) => {
        if (typeof script !== 'string') throw new TypeError('script must be a string');
        await call('addInitScript', { script });
      },
      goto: async (url, opts) => {
        const o = opts || {};
        const waitUntil = o.waitUntil == null || o.waitUntil === '' ? 'load' : String(o.waitUntil).trim().toLowerCase();
        if (waitUntil !== 'load' && waitUntil !== 'domcontentloaded') throw new Error(`invalid waitUntil: ${o.waitUntil}`);
        await call('goto', { url: String(url), timeoutMs: Number(o.timeoutMs) || 0, waitUntil });
      },
      execute,
      focus: async (selector) => { await execute(PAGE.focus, String(selector)); },
      click: async (selector, opts) => { await execute(PAGE.click, String(selector), delayOf(opts)); },
      type: async (selector, text, opts) => { await execute(PAGE.type, String(selector), String(text), delayOf(opts)); },
      waitForSelector: async (selector, opts) => {
        const o = opts || {};
        const result = await poll(o, async () => ({
          matched: !!(await execute(PAGE.selector, String(selector), !!o.visible, !!o.hidden)),
        }));
        return result.matched;
      },
      waitForFunction: async (target, ...args) => {
        let opts = {};
        if (args.length && args[0] && typeof args[0] === 'object' && !Array.isArray(args[0])) opts = args.shift();
        const expression = executable(target);
        const result = await poll(opts, () => execute(PAGE.condition, expression, args));
        return result.matched ? result.value : null;
      },
      getCookies: () => call('getCookies'),
      setCookie: async (cookie) => { await call('setCookie', { cookie: cookie || {} }); },
      deleteCookie: async (cookie) => { await call('deleteCookie', { cookie: cookie || {} }); },
      clearCookies: async () => { await call('clearCookies'); },
      url: () => execute('() => location.href'),
      content: () => execute('() => document.documentElement ? document.documentElement.outerHTML : ""'),
      close: async () => { await call('close'); },
    });
  }

  function makeWebView(available) {
    return Object.freeze({
      isAvailable: () => available,
      open: async (options) => {
        if (!available) throw new Error('gopeed.runtime.webview is not available on this platform');
        const o = options || {};
        const { page } = await hostAsync('webview.open', {
          headless: !!o.headless,
          debug: !!o.debug,
          title: o.title == null ? '' : String(o.title),
          width: Math.max(0, Math.floor(Number(o.width) || 0)),
          height: Math.max(0, Math.floor(Number(o.height) || 0)),
          userAgent: o.userAgent == null ? '' : String(o.userAgent),
        });
        return makePage(page);
      },
    });
  }

  // ------------------------------------------------------------ the gopeed global

  expose('__gopeed_install', (config) => {
    const storage = Object.freeze({
      get: (key) => host.call('gopeed.storage', { action: 'get', key: String(key) }),
      set: (key, value) => { host.call('gopeed.storage', { action: 'set', key: String(key), value: String(value) }); },
      remove: (key) => { host.call('gopeed.storage', { action: 'remove', key: String(key) }); },
      keys: () => host.call('gopeed.storage', { action: 'keys' }),
      clear: () => { host.call('gopeed.storage', { action: 'clear' }); },
    });
    const webview = makeWebView(!!config.webview);
    // blob and ffmpeg exist only when the app can keep this runtime alive for blob URLs;
    // otherwise they stay undefined so extensions can tell.
    const runtime = config.media ? { webview, blob, ffmpeg } : { webview };
    g.gopeed = {
      events: Object.freeze({
        onResolve: register('onResolve'),
        onStart: register('onStart'),
        onError: register('onError'),
        onDone: register('onDone'),
      }),
      info: Object.freeze(config.info),
      host: Object.freeze({ env: Object.freeze(config.env) }),
      logger: Object.freeze({ debug: log('debug'), info: log('info'), warn: log('warn'), error: log('error') }),
      settings: config.settings,
      storage,
      runtime: Object.freeze(runtime),
    };
    ctx = { req: config.req, res: undefined };
  });

  expose('__gopeed_reset', () => {
    for (const k of Object.keys(handlers)) delete handlers[k];
  });

  expose('__gopeed_dispatch', async (event) => {
    const fn = handlers[event];
    if (!fn) return false;
    await fn(ctx);
    return true;
  });

  expose('__gopeed_registered', () => Object.keys(handlers));

  expose('__gopeed_result', () => ({ req: ctx.req, res: ctx.res === undefined ? null : ctx.res }));
})();
