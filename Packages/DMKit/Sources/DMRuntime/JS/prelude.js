// DMRuntime Web API prelude. Evaluated once per runtime, before any plugin code.
//
// Everything here is built on three native functions installed by JSEngine.swift:
//   __host_call(op, json)        -> '{"v": value}' or '{"e": {"name", "message"}}'
//   __host_bytes(op, json, bytes) -> an ArrayBuffer, or the '{"e"}' of above
//   __host_async_start(op, json) -> id; Swift later calls settle(id, envelope)
// The completion value of this script is { settle, track }, used by the Swift side.
(() => {
  'use strict';
  const g = globalThis;
  const nativeCall = g.__host_call;
  const nativeAsyncStart = g.__host_async_start;
  const nativeBytes = g.__host_bytes;
  delete g.__host_async_start;
  delete g.__host_bytes;

  const define = (obj, name, value) =>
    Object.defineProperty(obj, name, { value, writable: true, configurable: true, enumerable: false });
  const expose = (name, value) => define(g, name, value);

  // ---------------------------------------------------------------- errors

  const DOM_EXCEPTION_CODES = {
    IndexSizeError: 1, HierarchyRequestError: 3, WrongDocumentError: 4, InvalidCharacterError: 5,
    NoModificationAllowedError: 7, NotFoundError: 8, NotSupportedError: 9, InvalidStateError: 11,
    SyntaxError: 12, InvalidModificationError: 13, NamespaceError: 14, InvalidAccessError: 15,
    TypeMismatchError: 17, SecurityError: 18, NetworkError: 19, AbortError: 20, URLMismatchError: 21,
    QuotaExceededError: 22, TimeoutError: 23, InvalidNodeTypeError: 24, DataCloneError: 25,
    OperationError: 0, DataError: 0,
  };

  class DOMException extends Error {
    constructor(message = '', name = 'Error') {
      super(String(message));
      define(this, 'name', String(name));
    }
    get code() { return DOM_EXCEPTION_CODES[this.name] || 0; }
  }

  const ERROR_TYPES = { Error, TypeError, RangeError, SyntaxError, ReferenceError, EvalError, URIError };

  function makeError(e) {
    const Type = ERROR_TYPES[e.name];
    if (Type) return new Type(e.message);
    if (e.name in DOM_EXCEPTION_CODES) return new DOMException(e.message, e.name);
    const err = new Error(e.message);
    err.name = e.name;
    return err;
  }

  function describeError(e) {
    if (e !== null && typeof e === 'object' && 'message' in e) {
      try {
        return { name: String(e.name ?? 'Error'), message: String(e.message), stack: String(e.stack ?? '') };
      } catch (_) { /* fall through */ }
    }
    return { name: 'Error', message: formatValue(e), stack: '' };
  }

  // ---------------------------------------------------------------- host bridge

  function hostCall(op, args) {
    const r = JSON.parse(nativeCall(op, args === undefined ? '' : JSON.stringify(args)));
    if (r.e) throw makeError(r.e);
    return r.v;
  }

  // A host op that takes a Uint8Array (or nothing) and gives an ArrayBuffer.
  function hostBytes(op, args, bytes) {
    const r = nativeBytes(op, JSON.stringify(args), bytes && bytes.length ? bytes : undefined);
    if (typeof r === 'string') throw makeError(JSON.parse(r).e);
    return r;
  }

  const pending = new Map();

  // Starts an async host op; returns its id (for cancelAsync) and a promise of its result.
  function hostAsync(op, args) {
    let resolve, reject;
    const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
    const id = nativeAsyncStart(op, args === undefined ? '' : JSON.stringify(args));
    pending.set(id, { resolve, reject });
    return { id, promise };
  }

  function cancelAsync(id) {
    if (pending.delete(id)) nativeCall('__cancel', JSON.stringify({ id }));
  }

  function settle(id, envelope) {
    const p = pending.get(id);
    if (!p) return;
    pending.delete(id);
    const r = JSON.parse(envelope);
    if (r.e) p.reject(makeError(r.e));
    else p.resolve(r.v);
  }

  // Reports the (awaited) value of an evaluation back to Swift.
  function track(value, token) {
    Promise.resolve(value).then((v) => {
      let json;
      try {
        json = JSON.stringify({ t: token, v: v === undefined ? null : v });
      } catch (e) {
        json = JSON.stringify({ t: token, e: describeError(e) });
      }
      nativeCall('__done', json);
    }, (e) => nativeCall('__done', JSON.stringify({ t: token, e: describeError(e) })));
  }

  expose('__host_async', (op, json) => {
    let resolve, reject;
    const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
    pending.set(nativeAsyncStart(String(op), json === undefined ? '' : String(json)), {
      resolve: (v) => resolve(JSON.stringify(v)), reject,
    });
    return promise;
  });

  // ---------------------------------------------------------------- console

  function formatValue(v) {
    if (typeof v === 'string') return v;
    if (v instanceof Error) return v.stack ? `${v.name}: ${v.message}\n${v.stack}` : `${v.name}: ${v.message}`;
    if (typeof v === 'function') return `[Function: ${v.name || 'anonymous'}]`;
    if (v === null || typeof v !== 'object') return String(v);
    try {
      const seen = new WeakSet();
      return JSON.stringify(v, (k, x) => {
        if (typeof x === 'bigint') return `${x}n`;
        if (typeof x === 'function') return `[Function: ${x.name || 'anonymous'}]`;
        if (x !== null && typeof x === 'object') {
          if (seen.has(x)) return '[Circular]';
          seen.add(x);
        }
        return x;
      }) ?? String(v);
    } catch (_) {
      return Object.prototype.toString.call(v);
    }
  }

  function formatArgs(args) {
    if (typeof args[0] === 'string' && args.length > 1 && /%[sdifoOjc%]/.test(args[0])) {
      let i = 1;
      const head = args[0].replace(/%([sdifoOjc%])/g, (m, c) => {
        if (c === '%') return '%';
        if (i >= args.length) return m;
        const a = args[i++];
        switch (c) {
          case 's': return typeof a === 'string' ? a : formatValue(a);
          case 'd': case 'i': return String(typeof a === 'bigint' ? a : parseInt(a, 10));
          case 'f': return String(Number(a));
          case 'c': return '';
          default: return formatValue(a);
        }
      });
      return [head, ...args.slice(i).map(formatValue)].join(' ');
    }
    return args.map(formatValue).join(' ');
  }

  function log(level, args) {
    try { hostCall('log', { level, message: formatArgs(args) }); } catch (_) { /* never throw from console */ }
  }

  const counts = new Map();
  const timings = new Map();
  const console = {
    log: (...a) => log('info', a),
    info: (...a) => log('info', a),
    debug: (...a) => log('debug', a),
    trace: (...a) => log('debug', a),
    warn: (...a) => log('warn', a),
    error: (...a) => log('error', a),
    dir: (v) => log('info', [v]),
    table: (v) => log('info', [v]),
    assert: (ok, ...a) => { if (!ok) log('error', ['Assertion failed', ...a]); },
    group: (...a) => { if (a.length) log('info', a); },
    groupCollapsed: (...a) => { if (a.length) log('info', a); },
    groupEnd: () => {},
    count: (label = 'default') => {
      const n = (counts.get(label) || 0) + 1;
      counts.set(label, n);
      log('info', [`${label}: ${n}`]);
    },
    countReset: (label = 'default') => counts.delete(label),
    time: (label = 'default') => timings.set(label, Date.now()),
    timeLog: (label = 'default', ...a) => log('info', [`${label}: ${Date.now() - (timings.get(label) ?? Date.now())}ms`, ...a]),
    timeEnd: (label = 'default') => {
      log('info', [`${label}: ${Date.now() - (timings.get(label) ?? Date.now())}ms`]);
      timings.delete(label);
    },
  };
  expose('console', console);

  function reportError(e) {
    log('error', ['Uncaught', e]);
  }
  expose('reportError', reportError);

  // ---------------------------------------------------------------- timers

  let nextTimerId = 0;
  const activeTimers = new Map(); // timer id -> async op id

  function armTimer(id, fn, ms, args, repeat) {
    const { id: opId, promise } = hostAsync('sleep', { ms });
    activeTimers.set(id, opId);
    promise.then(() => {
      if (activeTimers.get(id) !== opId) return;
      if (repeat) armTimer(id, fn, ms, args, true);
      else activeTimers.delete(id);
      try { fn.apply(g, args); } catch (e) { reportError(e); }
    });
  }

  function toCallback(fn) {
    if (typeof fn === 'function') return fn;
    const code = String(fn);
    return () => (0, eval)(code);
  }

  const toDelay = (ms) => {
    const n = Number(ms);
    return n > 0 ? Math.min(n, 2147483647) : 0;
  };

  function clearTimer(id) {
    const opId = activeTimers.get(id);
    if (opId === undefined) return;
    activeTimers.delete(id);
    cancelAsync(opId);
  }

  expose('setTimeout', (fn, ms, ...args) => {
    const id = ++nextTimerId;
    armTimer(id, toCallback(fn), toDelay(ms), args, false);
    return id;
  });
  expose('setInterval', (fn, ms, ...args) => {
    const id = ++nextTimerId;
    armTimer(id, toCallback(fn), Math.max(1, toDelay(ms)), args, true);
    return id;
  });
  expose('clearTimeout', clearTimer);
  expose('clearInterval', clearTimer);
  expose('queueMicrotask', (fn) => {
    if (typeof fn !== 'function') throw new TypeError('queueMicrotask expects a function');
    Promise.resolve().then(() => { try { fn(); } catch (e) { reportError(e); } });
  });

  const timeOrigin = Date.now();
  expose('performance', { timeOrigin, now: () => Date.now() - timeOrigin });

  // ---------------------------------------------------------------- bytes, UTF-8, base64

  function toBytes(source) {
    if (source instanceof Uint8Array) return source;
    if (source instanceof ArrayBuffer) return new Uint8Array(source);
    if (ArrayBuffer.isView(source)) return new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    return null;
  }

  function utf8Encode(str) {
    str = String(str);
    const out = new Uint8Array(str.length * 3);
    let p = 0;
    for (let i = 0; i < str.length; i++) {
      let c = str.charCodeAt(i);
      if (c < 0x80) { out[p++] = c; continue; }
      if (c < 0x800) { out[p++] = 0xc0 | (c >> 6); out[p++] = 0x80 | (c & 63); continue; }
      if (c >= 0xd800 && c <= 0xdfff) {
        const d = i + 1 < str.length ? str.charCodeAt(i + 1) : 0;
        if (c <= 0xdbff && d >= 0xdc00 && d <= 0xdfff) {
          i++;
          const cp = 0x10000 + ((c - 0xd800) << 10) + (d - 0xdc00);
          out[p++] = 0xf0 | (cp >> 18);
          out[p++] = 0x80 | ((cp >> 12) & 63);
          out[p++] = 0x80 | ((cp >> 6) & 63);
          out[p++] = 0x80 | (cp & 63);
          continue;
        }
        c = 0xfffd; // lone surrogate
      }
      out[p++] = 0xe0 | (c >> 12);
      out[p++] = 0x80 | ((c >> 6) & 63);
      out[p++] = 0x80 | (c & 63);
    }
    return out.slice(0, p);
  }

  function codeUnitsToString(units) {
    let s = '';
    for (let i = 0; i < units.length; i += 8192) s += String.fromCharCode.apply(null, units.slice(i, i + 8192));
    return s;
  }

  // WHATWG UTF-8 decode: invalid sequences become U+FFFD (or throw when fatal).
  // Returns [text, number of trailing bytes left over] when `stream` is set.
  function utf8DecodeRaw(bytes, fatal, stream) {
    const units = [];
    let i = 0;
    const n = bytes.length;
    while (i < n) {
      const b = bytes[i];
      if (b < 0x80) { units.push(b); i++; continue; }
      let need, cp, lower = 0x80, upper = 0xbf;
      if (b >= 0xc2 && b <= 0xdf) { need = 1; cp = b & 0x1f; }
      else if (b >= 0xe0 && b <= 0xef) { need = 2; cp = b & 0x0f; if (b === 0xe0) lower = 0xa0; if (b === 0xed) upper = 0x9f; }
      else if (b >= 0xf0 && b <= 0xf4) { need = 3; cp = b & 0x07; if (b === 0xf0) lower = 0x90; if (b === 0xf4) upper = 0x8f; }
      else {
        if (fatal) throw new TypeError('The encoded data was not valid UTF-8');
        units.push(0xfffd); i++; continue;
      }
      let j = 1;
      for (; j <= need; j++) {
        if (i + j >= n) break;
        const c = bytes[i + j];
        if (c < lower || c > upper) break;
        cp = (cp << 6) | (c & 0x3f);
        lower = 0x80; upper = 0xbf;
      }
      if (j <= need) {
        if (stream && i + j >= n) return [codeUnitsToString(units), n - i];
        if (fatal) throw new TypeError('The encoded data was not valid UTF-8');
        units.push(0xfffd);
        i += j;
        continue;
      }
      i += need + 1;
      if (cp >= 0x10000) { cp -= 0x10000; units.push(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff)); }
      else units.push(cp);
    }
    return [codeUnitsToString(units), 0];
  }

  const utf8Decode = (bytes) => utf8DecodeRaw(bytes, false, false)[0];

  // The engine's own, as they are before a plug-in can touch them.
  const toBase64 = Function.prototype.call.bind(Uint8Array.prototype.toBase64);
  const fromBase64 = Uint8Array.fromBase64.bind(Uint8Array);

  function bytesToBase64(bytes) {
    return toBase64(bytes);
  }

  // Padding may be missing.
  function base64ToBytes(str) {
    return fromBase64(str);
  }

  expose('btoa', (data) => {
    data = String(data);
    const bytes = new Uint8Array(data.length);
    for (let i = 0; i < data.length; i++) {
      const c = data.charCodeAt(i);
      if (c > 255) throw new DOMException('The string to be encoded contains characters outside of the Latin1 range.', 'InvalidCharacterError');
      bytes[i] = c;
    }
    return bytesToBase64(bytes);
  });

  expose('atob', (data) => {
    let s = String(data).replace(/[\t\n\f\r ]/g, '');
    if (s.length % 4 === 0) s = s.replace(/={1,2}$/, '');
    if (s.length % 4 === 1 || /[^A-Za-z0-9+/]/.test(s)) {
      throw new DOMException('The string to be decoded is not correctly encoded.', 'InvalidCharacterError');
    }
    return codeUnitsToString(Array.from(base64ToBytes(s)));
  });

  // ---------------------------------------------------------------- TextEncoder / TextDecoder

  class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(input = '') { return utf8Encode(input); }
    encodeInto(input, dest) {
      const bytes = utf8Encode(input);
      let written = Math.min(bytes.length, dest.length);
      // Do not split a multi-byte sequence.
      while (written > 0 && written < bytes.length && (bytes[written] & 0xc0) === 0x80) written--;
      dest.set(bytes.subarray(0, written));
      const read = utf8Decode(bytes.subarray(0, written)).length;
      return { read, written };
    }
  }

  const WINDOWS_1252_HIGH = [
    0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
    0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178,
  ];
  const ENCODING_LABELS = {
    'utf-8': 'utf-8', utf8: 'utf-8', 'unicode-1-1-utf-8': 'utf-8',
    'utf-16le': 'utf-16le', 'utf-16': 'utf-16le',
    latin1: 'windows-1252', 'iso-8859-1': 'windows-1252', 'windows-1252': 'windows-1252',
    ascii: 'windows-1252', 'us-ascii': 'windows-1252', 'iso8859-1': 'windows-1252',
  };

  class TextDecoder {
    #encoding; #fatal; #ignoreBOM; #pending = new Uint8Array(0); #bomSeen = false;
    constructor(label = 'utf-8', options = {}) {
      const encoding = ENCODING_LABELS[String(label).trim().toLowerCase()];
      if (!encoding) throw new RangeError(`The encoding label provided ('${label}') is invalid.`);
      this.#encoding = encoding;
      this.#fatal = !!(options && options.fatal);
      this.#ignoreBOM = !!(options && options.ignoreBOM);
    }
    get encoding() { return this.#encoding; }
    get fatal() { return this.#fatal; }
    get ignoreBOM() { return this.#ignoreBOM; }
    decode(input, options = {}) {
      let bytes = input === undefined || input === null ? new Uint8Array(0) : toBytes(input);
      if (!bytes) throw new TypeError('The provided value is not of type (ArrayBuffer or ArrayBufferView)');
      const stream = !!(options && options.stream);
      if (this.#pending.length) {
        const joined = new Uint8Array(this.#pending.length + bytes.length);
        joined.set(this.#pending);
        joined.set(bytes, this.#pending.length);
        bytes = joined;
        this.#pending = new Uint8Array(0);
      }
      let text;
      if (this.#encoding === 'utf-8') {
        const [decoded, leftover] = utf8DecodeRaw(bytes, this.#fatal, stream);
        if (leftover) this.#pending = bytes.slice(bytes.length - leftover);
        text = decoded;
      } else if (this.#encoding === 'utf-16le') {
        const even = stream ? bytes.length & ~1 : bytes.length;
        if (even < bytes.length) this.#pending = bytes.slice(even);
        const units = [];
        for (let i = 0; i + 1 < even; i += 2) units.push(bytes[i] | (bytes[i + 1] << 8));
        if (even % 2) units.push(0xfffd);
        text = codeUnitsToString(units);
      } else {
        const units = new Array(bytes.length);
        for (let i = 0; i < bytes.length; i++) {
          const b = bytes[i];
          units[i] = b >= 0x80 && b < 0xa0 ? WINDOWS_1252_HIGH[b - 0x80] : b;
        }
        text = codeUnitsToString(units);
      }
      if (!this.#ignoreBOM && !this.#bomSeen && text.length) {
        if (text.charCodeAt(0) === 0xfeff && this.#encoding !== 'windows-1252') text = text.slice(1);
        this.#bomSeen = true;
      }
      if (!stream) this.#bomSeen = false;
      return text;
    }
  }
  expose('TextEncoder', TextEncoder);
  expose('TextDecoder', TextDecoder);

  // ---------------------------------------------------------------- crypto

  const crypto = {
    getRandomValues(array) {
      if (!ArrayBuffer.isView(array) || array instanceof DataView || array instanceof Float32Array ||
          array instanceof Float64Array || (typeof Float16Array === 'function' && array instanceof Float16Array)) {
        throw new DOMException('The provided ArrayBufferView is not an integer array', 'TypeMismatchError');
      }
      if (array.byteLength > 65536) {
        throw new DOMException(`The ArrayBufferView's byte length (${array.byteLength}) exceeds 65536.`, 'QuotaExceededError');
      }
      const bytes = new Uint8Array(hostBytes('crypto.getRandomValues', { length: array.byteLength }));
      new Uint8Array(array.buffer, array.byteOffset, array.byteLength).set(bytes);
      return array;
    },
    randomUUID() {
      const b = crypto.getRandomValues(new Uint8Array(16));
      b[6] = (b[6] & 0x0f) | 0x40;
      b[8] = (b[8] & 0x3f) | 0x80;
      const h = Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
      return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
    },
    subtle: null,
  };

  // crypto.subtle: hashes, HMAC and AES. The keys' bytes stay in here.
  const HASH_BLOCKS = { 'SHA-1': 64, 'SHA-256': 64, 'SHA-384': 128, 'SHA-512': 128 };
  const CIPHERS = { 'AES-CBC': 'CBC', 'AES-CTR': 'CTR', 'AES-GCM': 'GCM' };
  const KEY_USAGES = ['encrypt', 'decrypt', 'sign', 'verify', 'deriveKey', 'deriveBits', 'wrapKey', 'unwrapKey'];
  const keyBytes = new WeakMap();

  class CryptoKey {
    constructor() { throw new TypeError('Illegal constructor'); }
    get [Symbol.toStringTag]() { return 'CryptoKey'; }
  }

  const refuse = (name, message) => { throw new DOMException(message, name); };

  // An algorithm's name as the standard writes it: one of `known`.
  function algorithmName(algorithm, ...known) {
    const name = String(typeof algorithm === 'string' ? algorithm : (algorithm && algorithm.name) || '').toUpperCase();
    for (const names of known) if (Object.hasOwn(names, name)) return name;
    return refuse('NotSupportedError', 'Unrecognized algorithm name');
  }

  function bufferSource(value, what) {
    return toBytes(value) || (() => { throw new TypeError(`${what} is not a BufferSource`); })();
  }

  function makeKey(algorithm, bytes, extractable, usages) {
    const isCipher = algorithm.name !== 'HMAC';
    const allowed = isCipher ? ['encrypt', 'decrypt', 'wrapKey', 'unwrapKey'] : ['sign', 'verify'];
    usages = Array.from(usages, String);
    if (usages.some((u) => !KEY_USAGES.includes(u))) throw new TypeError('Unknown key usage');
    if (!usages.length || usages.some((u) => !allowed.includes(u))) refuse('SyntaxError', 'Cannot create a key using the specified key usages');
    const key = Object.create(CryptoKey.prototype);
    const own = { type: 'secret', extractable: !!extractable, algorithm: Object.freeze(algorithm), usages: Object.freeze(KEY_USAGES.filter((u) => usages.includes(u))) };
    for (const name of Object.keys(own)) Object.defineProperty(key, name, { value: own[name], enumerable: true });
    keyBytes.set(key, bytes);
    return key;
  }

  // The bytes of a key that may do this with that algorithm.
  function useKey(key, name, usage) {
    const bytes = keyBytes.get(key);
    if (!bytes) throw new TypeError('This is not a CryptoKey');
    if (key.algorithm.name !== name) refuse('InvalidAccessError', 'key.algorithm does not match that of operation');
    if (!key.usages.includes(usage)) refuse('InvalidAccessError', `key.usages does not permit this operation (${usage})`);
    return bytes;
  }

  function jwkName(algorithm) {
    return algorithm.name === 'HMAC' ? `HS${algorithm.hash.name.slice(4)}` : `A${algorithm.length}${CIPHERS[algorithm.name]}`;
  }

  // Bytes for a cipher, and which.
  function runCipher(usage, algorithm, key, data) {
    const name = algorithmName(algorithm, CIPHERS), bytes = bufferSource(data, 'data');
    const cipher = { name, key: bytesToBase64(useKey(key, name, usage)) };
    if (name === 'AES-CTR') {
      cipher.iv = bytesToBase64(bufferSource(algorithm.counter, 'counter'));
      cipher.counterLength = Number(algorithm.length);
      if (!(cipher.counterLength >= 1 && cipher.counterLength <= 128)) refuse('OperationError', 'length is 1 to 128 bits');
    } else {
      cipher.iv = bytesToBase64(bufferSource(algorithm.iv, 'iv'));
    }
    if (name === 'AES-GCM') {
      if (algorithm.additionalData !== undefined) cipher.additionalData = bytesToBase64(bufferSource(algorithm.additionalData, 'additionalData'));
      if (algorithm.tagLength !== undefined && Number(algorithm.tagLength) !== 128) refuse('NotSupportedError', 'tagLength is 128');
    }
    return hostBytes(`crypto.${usage}`, { cipher }, bytes);
  }

  function hmac(usage, algorithm, key, data) {
    const name = algorithmName(algorithm, { HMAC: 1 }), bytes = useKey(key, name, usage);
    return hostBytes('crypto.hmac', { hash: key.algorithm.hash.name, key: bytesToBase64(bytes) }, bufferSource(data, 'data'));
  }

  crypto.subtle = Object.freeze({
    async digest(algorithm, data) {
      return hostBytes('crypto.digest', { hash: algorithmName(algorithm, HASH_BLOCKS) }, bufferSource(data, 'data'));
    },
    async encrypt(algorithm, key, data) { return runCipher('encrypt', algorithm, key, data); },
    async decrypt(algorithm, key, data) { return runCipher('decrypt', algorithm, key, data); },
    async sign(algorithm, key, data) { return hmac('sign', algorithm, key, data); },
    async verify(algorithm, key, signature, data) {
      const given = bufferSource(signature, 'signature'), made = new Uint8Array(hmac('verify', algorithm, key, data));
      let differs = given.length ^ made.length;
      for (let i = 0; i < made.length; i++) differs |= made[i] ^ given[i];
      return differs === 0;
    },
    async generateKey(algorithm, extractable, usages) {
      const name = algorithmName(algorithm, CIPHERS, { HMAC: 1 });
      if (name === 'HMAC') {
        const hash = algorithmName(algorithm.hash, HASH_BLOCKS), length = algorithm.length === undefined ? HASH_BLOCKS[hash] * 8 : Number(algorithm.length);
        if (!(length > 0 && length % 8 === 0)) refuse('OperationError', 'length is a number of whole bytes');
        return makeKey({ name, length, hash: Object.freeze({ name: hash }) }, crypto.getRandomValues(new Uint8Array(length / 8)), extractable, usages);
      }
      const length = Number(algorithm.length);
      if (![128, 192, 256].includes(length)) refuse('OperationError', 'length is 128, 192 or 256');
      return makeKey({ name, length }, crypto.getRandomValues(new Uint8Array(length / 8)), extractable, usages);
    },
    async importKey(format, keyData, algorithm, extractable, usages) {
      const name = algorithmName(algorithm, CIPHERS, { HMAC: 1 });
      const made = { name, length: 0 };
      if (name === 'HMAC') made.hash = Object.freeze({ name: algorithmName(algorithm.hash, HASH_BLOCKS) });
      let bytes;
      if (format === 'raw') {
        bytes = bufferSource(keyData, 'keyData').slice();
      } else if (format === 'jwk') {
        if (keyData === null || typeof keyData !== 'object' || keyData.kty !== 'oct' || typeof keyData.k !== 'string') refuse('DataError', 'This is not a JWK with a secret key');
        try { bytes = fromBase64(keyData.k, { alphabet: 'base64url' }); } catch (_) { refuse('DataError', 'k is not base64url'); }
        if (keyData.ext === false && extractable) refuse('DataError', 'The key may not be extracted');
      } else {
        refuse('NotSupportedError', 'format is "raw" or "jwk"');
      }
      made.length = bytes.length * 8;
      if (name === 'HMAC' ? !bytes.length : ![128, 192, 256].includes(made.length)) refuse('DataError', `A key of ${made.length} bits`);
      if (format === 'jwk' && keyData.alg !== undefined && keyData.alg !== jwkName(made)) refuse('DataError', 'alg is another algorithm');
      return makeKey(made, bytes, extractable, usages);
    },
    async exportKey(format, key) {
      const bytes = keyBytes.get(key);
      if (!bytes) throw new TypeError('This is not a CryptoKey');
      if (!key.extractable) refuse('InvalidAccessError', 'key is not extractable');
      if (format === 'raw') return bytes.slice().buffer;
      if (format !== 'jwk') refuse('NotSupportedError', 'format is "raw" or "jwk"');
      return { kty: 'oct', k: toBase64(bytes, { alphabet: 'base64url', omitPadding: true }), alg: jwkName(key.algorithm), key_ops: [...key.usages], ext: true };
    },
  });
  expose('CryptoKey', CryptoKey);
  expose('crypto', crypto);

  // ---------------------------------------------------------------- structuredClone

  expose('structuredClone', (value) => {
    const seen = new Map();
    const fail = (v) => { throw new DOMException(`${formatValue(v)} could not be cloned.`, 'DataCloneError'); };
    const clone = (v) => {
      if (typeof v === 'function' || typeof v === 'symbol') fail(v);
      if (v === null || typeof v !== 'object') return v;
      if (seen.has(v)) return seen.get(v);
      if (v instanceof Promise || v instanceof WeakMap || v instanceof WeakSet ||
          (typeof WeakRef === 'function' && v instanceof WeakRef)) fail(v);
      let out;
      if (v instanceof Date) out = new Date(v.getTime());
      else if (v instanceof RegExp) out = new RegExp(v.source, v.flags);
      else if (v instanceof ArrayBuffer) out = v.slice(0);
      else if (ArrayBuffer.isView(v)) {
        const buffer = clone(v.buffer);
        out = v instanceof DataView ? new DataView(buffer, v.byteOffset, v.byteLength)
          : new v.constructor(buffer, v.byteOffset, v.length);
      } else if (v instanceof Blob) out = v;
      else if (v instanceof Boolean || v instanceof Number || v instanceof String) out = Object(v.valueOf());
      else if (v instanceof Map) {
        out = new Map();
        seen.set(v, out);
        for (const [k, x] of v) out.set(clone(k), clone(x));
        return out;
      } else if (v instanceof Set) {
        out = new Set();
        seen.set(v, out);
        for (const x of v) out.add(clone(x));
        return out;
      } else if (v instanceof Error) {
        out = new (ERROR_TYPES[v.name] || Error)(v.message);
        seen.set(v, out);
        if ('cause' in v) out.cause = clone(v.cause);
        if (v.stack !== undefined) out.stack = v.stack;
        return out;
      } else {
        out = Array.isArray(v) ? new Array(v.length) : {};
        seen.set(v, out);
        for (const k of Object.keys(v)) out[k] = clone(v[k]);
        return out;
      }
      seen.set(v, out);
      return out;
    };
    return clone(value);
  });

  // ---------------------------------------------------------------- Event / EventTarget

  const EVENT = Symbol('event');
  const LISTENERS = Symbol('listeners');

  class Event {
    constructor(type, init = {}) {
      if (arguments.length === 0) throw new TypeError("Failed to construct 'Event': 1 argument required");
      define(this, EVENT, {
        type: String(type), bubbles: !!init.bubbles, cancelable: !!init.cancelable, composed: !!init.composed,
        defaultPrevented: false, target: null, currentTarget: null, stop: false, stopImmediate: false,
        phase: 0, timeStamp: Date.now() - timeOrigin,
      });
    }
    get type() { return this[EVENT].type; }
    get bubbles() { return this[EVENT].bubbles; }
    get cancelable() { return this[EVENT].cancelable; }
    get composed() { return this[EVENT].composed; }
    get defaultPrevented() { return this[EVENT].defaultPrevented; }
    get target() { return this[EVENT].target; }
    get currentTarget() { return this[EVENT].currentTarget; }
    get srcElement() { return this[EVENT].target; }
    get eventPhase() { return this[EVENT].phase; }
    get timeStamp() { return this[EVENT].timeStamp; }
    get isTrusted() { return false; }
    get returnValue() { return !this[EVENT].defaultPrevented; }
    set returnValue(v) { if (!v) this.preventDefault(); }
    get cancelBubble() { return this[EVENT].stop; }
    set cancelBubble(v) { if (v) this[EVENT].stop = true; }
    preventDefault() { if (this[EVENT].cancelable) this[EVENT].defaultPrevented = true; }
    stopPropagation() { this[EVENT].stop = true; }
    stopImmediatePropagation() { this[EVENT].stop = true; this[EVENT].stopImmediate = true; }
    composedPath() { return this[EVENT].target ? [this[EVENT].target] : []; }
  }
  Object.assign(Event, { NONE: 0, CAPTURING_PHASE: 1, AT_TARGET: 2, BUBBLING_PHASE: 3 });

  class CustomEvent extends Event {
    constructor(type, init = {}) {
      super(type, init);
      this[EVENT].detail = init.detail ?? null;
    }
    get detail() { return this[EVENT].detail; }
  }

  class ProgressEvent extends Event {
    constructor(type, init = {}) {
      super(type, init);
      Object.assign(this[EVENT], {
        lengthComputable: !!init.lengthComputable, loaded: Number(init.loaded) || 0, total: Number(init.total) || 0,
      });
    }
    get lengthComputable() { return this[EVENT].lengthComputable; }
    get loaded() { return this[EVENT].loaded; }
    get total() { return this[EVENT].total; }
  }

  const listenersOf = (target) => {
    if (!Object.prototype.hasOwnProperty.call(target, LISTENERS)) define(target, LISTENERS, new Map());
    return target[LISTENERS];
  };

  class EventTarget {
    addEventListener(type, listener, options) {
      if (listener === null || listener === undefined) return;
      const capture = typeof options === 'boolean' ? options : !!(options && options.capture);
      const once = !!(options && typeof options === 'object' && options.once);
      const signal = options && typeof options === 'object' ? options.signal : undefined;
      if (signal && signal.aborted) return;
      type = String(type);
      const map = listenersOf(this);
      if (!map.has(type)) map.set(type, []);
      const list = map.get(type);
      if (list.some((l) => l.listener === listener && l.capture === capture)) return;
      const entry = { listener, capture, once, removed: false };
      list.push(entry);
      if (signal) signal.addEventListener('abort', () => this.removeEventListener(type, listener, { capture }), { once: true });
    }
    removeEventListener(type, listener, options) {
      const capture = typeof options === 'boolean' ? options : !!(options && options.capture);
      const list = listenersOf(this).get(String(type));
      if (!list) return;
      const i = list.findIndex((l) => l.listener === listener && l.capture === capture);
      if (i >= 0) { list[i].removed = true; list.splice(i, 1); }
    }
    dispatchEvent(event) {
      if (!(event instanceof Event)) throw new TypeError("Failed to execute 'dispatchEvent': parameter 1 is not of type 'Event'");
      const state = event[EVENT];
      state.target = this;
      state.currentTarget = this;
      state.phase = 2;
      const list = listenersOf(this).get(state.type);
      for (const entry of list ? list.slice() : []) {
        if (entry.removed) continue;
        if (entry.once) this.removeEventListener(state.type, entry.listener, { capture: entry.capture });
        try {
          if (typeof entry.listener === 'function') entry.listener.call(this, event);
          else if (entry.listener && typeof entry.listener.handleEvent === 'function') entry.listener.handleEvent(event);
        } catch (e) {
          reportError(e);
        }
        if (state.stopImmediate) break;
      }
      state.currentTarget = null;
      state.phase = 0;
      return !state.defaultPrevented;
    }
  }

  // Calls the `on<type>` handler property, then the listeners.
  function fire(target, event) {
    const handler = target['on' + event.type];
    if (typeof handler === 'function') {
      event[EVENT].target = target;
      event[EVENT].currentTarget = target;
      try { handler.call(target, event); } catch (e) { reportError(e); }
    }
    target.dispatchEvent(event);
  }

  expose('Event', Event);
  expose('CustomEvent', CustomEvent);
  expose('ProgressEvent', ProgressEvent);
  expose('EventTarget', EventTarget);
  expose('DOMException', DOMException);

  // ---------------------------------------------------------------- AbortController / AbortSignal

  const SIGNAL = Symbol('signal');
  const CONSTRUCT_SIGNAL = Symbol('construct');

  class AbortSignal extends EventTarget {
    constructor(key) {
      if (key !== CONSTRUCT_SIGNAL) throw new TypeError('Illegal constructor');
      super();
      define(this, SIGNAL, { aborted: false, reason: undefined });
      this.onabort = null;
    }
    get aborted() { return this[SIGNAL].aborted; }
    get reason() { return this[SIGNAL].reason; }
    throwIfAborted() { if (this[SIGNAL].aborted) throw this[SIGNAL].reason; }
    static abort(reason) {
      const signal = new AbortSignal(CONSTRUCT_SIGNAL);
      abortSignal(signal, reason);
      return signal;
    }
    static timeout(ms) {
      const signal = new AbortSignal(CONSTRUCT_SIGNAL);
      g.setTimeout(() => abortSignal(signal, new DOMException('The operation timed out.', 'TimeoutError')), ms);
      return signal;
    }
    static any(signals) {
      const signal = new AbortSignal(CONSTRUCT_SIGNAL);
      for (const s of signals) {
        if (s.aborted) { abortSignal(signal, s.reason); return signal; }
      }
      for (const s of signals) s.addEventListener('abort', () => abortSignal(signal, s.reason), { once: true });
      return signal;
    }
  }

  function abortSignal(signal, reason) {
    const state = signal[SIGNAL];
    if (state.aborted) return;
    state.aborted = true;
    state.reason = reason === undefined ? new DOMException('This operation was aborted', 'AbortError') : reason;
    fire(signal, new Event('abort'));
  }

  class AbortController {
    constructor() { define(this, SIGNAL, new AbortSignal(CONSTRUCT_SIGNAL)); }
    get signal() { return this[SIGNAL]; }
    abort(reason) { abortSignal(this[SIGNAL], reason); }
  }
  expose('AbortSignal', AbortSignal);
  expose('AbortController', AbortController);

  // ---------------------------------------------------------------- URL

  const SPECIAL_PORTS = { ftp: '21', file: '', http: '80', https: '443', ws: '80', wss: '443' };
  const isSpecial = (scheme) => Object.prototype.hasOwnProperty.call(SPECIAL_PORTS, scheme);
  const HEX = Array.from({ length: 256 }, (_, i) => '%' + i.toString(16).toUpperCase().padStart(2, '0'));

  const C0_SET = (c) => c < 0x20 || c === 0x7f;
  const FRAGMENT_SET = (c) => C0_SET(c) || c === 0x20 || c === 0x22 || c === 0x3c || c === 0x3e || c === 0x60;
  const QUERY_SET = (c) => C0_SET(c) || c === 0x20 || c === 0x22 || c === 0x23 || c === 0x3c || c === 0x3e;
  const SPECIAL_QUERY_SET = (c) => QUERY_SET(c) || c === 0x27;
  const PATH_SET = (c) => QUERY_SET(c) || c === 0x3f || c === 0x5e || c === 0x60 || c === 0x7b || c === 0x7d;
  const USERINFO_SET = (c) => PATH_SET(c) || c === 0x2f || c === 0x3a || c === 0x3b || c === 0x3d || c === 0x40 ||
    (c >= 0x5b && c <= 0x5d) || c === 0x7c;

  function percentEncode(str, set) {
    let out = '';
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c < 0x80) {
        out += set(c) ? HEX[c] : str[i];
        continue;
      }
      let end = i + 1;
      if (c >= 0xd800 && c <= 0xdbff && end < str.length) {
        const d = str.charCodeAt(end);
        if (d >= 0xdc00 && d <= 0xdfff) end++;
      }
      for (const b of utf8Encode(str.slice(i, end))) out += HEX[b];
      i = end - 1;
    }
    return out;
  }

  const isHexDigit = (b) => (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66);

  function percentDecodeBytes(str) {
    const bytes = utf8Encode(str);
    if (!str.includes('%')) return bytes;
    const out = new Uint8Array(bytes.length);
    let p = 0;
    for (let i = 0; i < bytes.length; i++) {
      if (bytes[i] === 0x25 && i + 2 < bytes.length && isHexDigit(bytes[i + 1]) && isHexDigit(bytes[i + 2])) {
        out[p++] = parseInt(String.fromCharCode(bytes[i + 1], bytes[i + 2]), 16);
        i += 2;
      } else {
        out[p++] = bytes[i];
      }
    }
    return out.subarray(0, p);
  }

  const invalidURL = (input) => new TypeError(`Invalid URL: ${input}`);

  function punycode(label) {
    const input = Array.from(label, (ch) => ch.codePointAt(0));
    const base = 36, tMin = 1, tMax = 26;
    let n = 128, delta = 0, bias = 72;
    let output = input.filter((c) => c < 128).map((c) => String.fromCharCode(c)).join('');
    const basicLength = output.length;
    let handled = basicLength;
    if (basicLength > 0) output += '-';
    const digit = (d) => String.fromCharCode(d + 22 + 75 * (d < 26));
    const adapt = (d, points, first) => {
      d = first ? Math.floor(d / 700) : d >> 1;
      d += Math.floor(d / points);
      let k = 0;
      while (d > ((base - tMin) * tMax) >> 1) { d = Math.floor(d / (base - tMin)); k += base; }
      return k + Math.floor(((base - tMin + 1) * d) / (d + 38));
    };
    while (handled < input.length) {
      let m = Infinity;
      for (const c of input) if (c >= n && c < m) m = c;
      delta += (m - n) * (handled + 1);
      n = m;
      for (const c of input) {
        if (c < n) delta++;
        if (c !== n) continue;
        let q = delta;
        for (let k = base; ; k += base) {
          const t = k <= bias ? tMin : k >= bias + tMax ? tMax : k - bias;
          if (q < t) break;
          output += digit(t + ((q - t) % (base - t)));
          q = Math.floor((q - t) / (base - t));
        }
        output += digit(q);
        bias = adapt(delta, handled + 1, handled === basicLength);
        delta = 0;
        handled++;
      }
      delta++;
      n++;
    }
    return output;
  }

  function parseIPv4(host, input) {
    const parts = host.split('.');
    if (parts.length > 1 && parts[parts.length - 1] === '') parts.pop();
    if (!/^(0x[0-9a-f]*|[0-9]+)$/i.test(parts[parts.length - 1])) return null;
    if (parts.length > 4) throw invalidURL(input);
    const nums = parts.map((p) => {
      let v;
      if (/^0x[0-9a-f]*$/i.test(p)) v = p.length === 2 ? 0 : parseInt(p.slice(2), 16);
      else if (/^0[0-7]+$/.test(p)) v = parseInt(p, 8);
      else if (/^(0|[1-9][0-9]*)$/.test(p)) v = parseInt(p, 10);
      else throw invalidURL(input);
      return v;
    });
    for (let i = 0; i < nums.length - 1; i++) if (nums[i] > 255) throw invalidURL(input);
    if (nums[nums.length - 1] >= 256 ** (5 - nums.length)) throw invalidURL(input);
    let value = nums[nums.length - 1];
    for (let i = 0; i < nums.length - 1; i++) value += nums[i] * 256 ** (3 - i);
    return [value >>> 24, (value >>> 16) & 255, (value >>> 8) & 255, value & 255].join('.');
  }

  function parseHost(input, special) {
    if (input.startsWith('[')) {
      if (!input.endsWith(']') || !/^[0-9a-f:.]+$/i.test(input.slice(1, -1))) throw invalidURL(input);
      return input.toLowerCase(); // TODO: IPv6 serialization (zero compression) is not normalized.
    }
    if (!special) {
      if (/[\u0000\t\n\r #/<>?@[\\\]^|]/.test(input)) throw invalidURL(input);
      return percentEncode(input, C0_SET);
    }
    let domain = utf8Decode(percentDecodeBytes(input)).toLowerCase();
    if (domain === '' || /[\u0000- #%/:<>?@[\\\]^|\u007f]/.test(domain)) throw invalidURL(input);
    if (/[^\u0000-\u007f]/.test(domain)) {
      domain = domain.normalize('NFC').split('.')
        .map((label) => (/[^\u0000-\u007f]/.test(label) ? 'xn--' + punycode(label) : label)).join('.');
    }
    return parseIPv4(domain, input) ?? domain;
  }

  function parsePath(path, special, basePath) {
    if (special) path = path.replace(/\\/g, '/');
    if (path === '') return special ? [''] : [];
    const absolute = path.startsWith('/');
    const segments = path.split('/');
    if (absolute) segments.shift();
    const out = absolute ? [] : basePath.slice();
    segments.forEach((seg, i) => {
      const last = i === segments.length - 1;
      const lower = seg.toLowerCase();
      if (seg === '..' || lower === '.%2e' || lower === '%2e.' || lower === '%2e%2e') {
        out.pop();
        if (last) out.push('');
      } else if (seg === '.' || lower === '%2e') {
        if (last) out.push('');
      } else {
        out.push(percentEncode(seg, PATH_SET));
      }
    });
    if (special && out.length === 0) out.push('');
    return out;
  }

  // Splits "path?query#fragment" into the record. `basePath` is used for path-relative input.
  function parsePathQueryFragment(r, rest, basePath, keepPath) {
    const special = isSpecial(r.scheme);
    const hash = rest.indexOf('#');
    r.fragment = hash === -1 ? null : percentEncode(rest.slice(hash + 1), FRAGMENT_SET);
    if (hash !== -1) rest = rest.slice(0, hash);
    const q = rest.indexOf('?');
    r.query = q === -1 ? null : percentEncode(rest.slice(q + 1), special ? SPECIAL_QUERY_SET : QUERY_SET);
    if (q !== -1) rest = rest.slice(0, q);
    if (!keepPath) r.path = parsePath(rest, special, basePath);
    return r;
  }

  function splitHostPort(hostPort) {
    const m = /:([^:\]]*)$/.exec(hostPort);
    return m ? [hostPort.slice(0, m.index), m[1]] : [hostPort, null];
  }

  function normalizePort(port, scheme, input) {
    if (port === null || port === '') return '';
    if (!/^[0-9]+$/.test(port)) throw invalidURL(input);
    const n = parseInt(port, 10);
    if (n > 65535) throw invalidURL(input);
    return SPECIAL_PORTS[scheme] === String(n) ? '' : String(n);
  }

  function parseAuthority(r, rest, input) {
    const special = isSpecial(r.scheme);
    const end = rest.search(special ? /[/\\?#]/ : /[/?#]/);
    const authority = end === -1 ? rest : rest.slice(0, end);
    rest = end === -1 ? '' : rest.slice(end);
    let hostPort = authority;
    const at = authority.lastIndexOf('@');
    r.username = '';
    r.password = '';
    if (at !== -1) {
      const info = authority.slice(0, at);
      hostPort = authority.slice(at + 1);
      const colon = info.indexOf(':');
      r.username = percentEncode(colon === -1 ? info : info.slice(0, colon), USERINFO_SET);
      r.password = colon === -1 ? '' : percentEncode(info.slice(colon + 1), USERINFO_SET);
    }
    const [host, port] = splitHostPort(hostPort);
    if (host === '') {
      if (special && r.scheme !== 'file') throw invalidURL(input);
      if (r.username || r.password || port) throw invalidURL(input);
    }
    r.host = host === '' ? '' : parseHost(host, special);
    if (r.scheme === 'file' && r.host === 'localhost') r.host = '';
    r.port = normalizePort(port, r.scheme, input);
    return parsePathQueryFragment(r, rest, [], false);
  }

  function emptyRecord(scheme) {
    return { scheme, username: '', password: '', host: null, port: '', path: [], opaque: null, query: null, fragment: null };
  }

  function parseRelative(rest, base, input) {
    const special = isSpecial(base.scheme);
    const r = { ...base, path: base.path.slice(), fragment: null };
    const slash = special ? /^[/\\]/ : /^\//;
    if (special ? /^[/\\]{2}/.test(rest) : rest.startsWith('//')) {
      return parseAuthority(r, special ? rest.replace(/^[/\\]+/, '') : rest.slice(2), input);
    }
    if (slash.test(rest)) return parsePathQueryFragment(r, rest, [], false);
    if (rest === '') return r;
    if (rest[0] === '?') return parsePathQueryFragment(r, rest, null, true);
    if (rest[0] === '#') {
      r.fragment = percentEncode(rest.slice(1), FRAGMENT_SET);
      return r;
    }
    return parsePathQueryFragment(r, rest, base.path.slice(0, -1), false);
  }

  function parseURL(input, base) {
    input = String(input).replace(/^[\u0000- ]+|[\u0000- ]+$/g, '').replace(/[\t\n\r]/g, '');
    const m = /^([A-Za-z][A-Za-z0-9+.-]*):/.exec(input);
    if (!m) {
      if (!base) throw invalidURL(input);
      if (base.opaque !== null) {
        if (!input.startsWith('#')) throw invalidURL(input);
        return { ...base, fragment: percentEncode(input.slice(1), FRAGMENT_SET) };
      }
      return parseRelative(input, base, input);
    }
    const scheme = m[1].toLowerCase();
    let rest = input.slice(m[0].length);
    const r = emptyRecord(scheme);
    if (scheme === 'file') {
      rest = rest.replace(/\\/g, '/');
      if (rest.startsWith('//')) return parseAuthority(r, rest.slice(2), input);
      if (!rest.startsWith('/') && base && base.scheme === 'file') return parseRelative(rest, base, input);
      r.host = '';
      return parsePathQueryFragment(r, rest, [], false);
    }
    if (isSpecial(scheme)) {
      if (base && base.scheme === scheme && !/^[/\\]/.test(rest)) return parseRelative(rest, base, input);
      return parseAuthority(r, rest.replace(/^[/\\]+/, ''), input);
    }
    if (rest.startsWith('//')) return parseAuthority(r, rest.slice(2), input);
    if (rest.startsWith('/')) return parsePathQueryFragment(r, rest, [], false);
    // Opaque path (mailto:, data:, javascript:, ...).
    const end = rest.search(/[?#]/);
    r.opaque = percentEncode(end === -1 ? rest : rest.slice(0, end), C0_SET);
    return parsePathQueryFragment(r, end === -1 ? '' : rest.slice(end), null, true);
  }

  const pathString = (r) => (r.opaque !== null ? r.opaque : r.path.length ? '/' + r.path.join('/') : '');

  function serializeURL(r) {
    let s = r.scheme + ':';
    if (r.host !== null) {
      s += '//';
      if (r.username || r.password) s += r.username + (r.password ? ':' + r.password : '') + '@';
      s += r.host + (r.port ? ':' + r.port : '');
    } else if (r.opaque === null && r.path.length > 1 && r.path[0] === '') {
      s += '/.';
    }
    s += pathString(r);
    if (r.query !== null) s += '?' + r.query;
    if (r.fragment !== null) s += '#' + r.fragment;
    return s;
  }

  const RECORD = Symbol('record');
  const PARAMS = Symbol('params');
  const PARAMS_LIST = Symbol('list');
  const PARAMS_URL = Symbol('url');

  function encodeForm(s) {
    let out = '';
    for (const b of utf8Encode(s)) {
      if ((b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5a) || (b >= 0x61 && b <= 0x7a) ||
          b === 0x2a || b === 0x2d || b === 0x2e || b === 0x5f) out += String.fromCharCode(b);
      else if (b === 0x20) out += '+';
      else out += HEX[b];
    }
    return out;
  }

  const decodeForm = (s) => utf8Decode(percentDecodeBytes(s.replace(/\+/g, ' ')));

  function parseForm(s) {
    const out = [];
    for (const part of s.split('&')) {
      if (part === '') continue;
      const eq = part.indexOf('=');
      out.push(eq === -1 ? [decodeForm(part), ''] : [decodeForm(part.slice(0, eq)), decodeForm(part.slice(eq + 1))]);
    }
    return out;
  }

  const serializeForm = (list) => list.map(([k, v]) => `${encodeForm(k)}=${encodeForm(v)}`).join('&');

  class URL {
    constructor(url, base) {
      if (arguments.length === 0) throw new TypeError("Failed to construct 'URL': 1 argument required");
      const baseRecord = base === undefined ? null : parseURL(String(base), null);
      define(this, RECORD, parseURL(String(url), baseRecord));
      define(this, PARAMS, null);
    }
    static canParse(url, base) {
      try { new URL(url, base); return true; } catch (_) { return false; }
    }
    static parse(url, base) {
      try { return new URL(url, base); } catch (_) { return null; }
    }
    #syncParams() {
      if (this[PARAMS]) this[PARAMS][PARAMS_LIST] = parseForm(this[RECORD].query ?? '');
    }
    get href() { return serializeURL(this[RECORD]); }
    set href(v) {
      this[RECORD] = parseURL(String(v), null);
      this.#syncParams();
    }
    get origin() {
      const r = this[RECORD];
      if (r.scheme === 'blob') {
        try { return new URL(pathString(r)).origin; } catch (_) { return 'null'; }
      }
      if (!isSpecial(r.scheme) || r.scheme === 'file') return 'null';
      return `${r.scheme}://${r.host}${r.port ? ':' + r.port : ''}`;
    }
    get protocol() { return this[RECORD].scheme + ':'; }
    set protocol(v) {
      const scheme = String(v).replace(/:.*$/s, '').toLowerCase();
      const r = this[RECORD];
      if (!/^[a-z][a-z0-9+.-]*$/.test(scheme) || isSpecial(scheme) !== isSpecial(r.scheme)) return;
      if (scheme === 'file' && (r.username || r.password || r.port)) return;
      r.scheme = scheme;
      if (r.port === SPECIAL_PORTS[scheme]) r.port = '';
    }
    get username() { return this[RECORD].username; }
    set username(v) {
      const r = this[RECORD];
      if (r.host === null || r.host === '' || r.scheme === 'file') return;
      r.username = percentEncode(String(v), USERINFO_SET);
    }
    get password() { return this[RECORD].password; }
    set password(v) {
      const r = this[RECORD];
      if (r.host === null || r.host === '' || r.scheme === 'file') return;
      r.password = percentEncode(String(v), USERINFO_SET);
    }
    get host() {
      const r = this[RECORD];
      if (r.host === null) return '';
      return r.host + (r.port ? ':' + r.port : '');
    }
    set host(v) {
      const r = this[RECORD];
      if (r.opaque !== null) return;
      const value = String(v).split(/[/?#\\]/)[0];
      const [host, port] = splitHostPort(value);
      try {
        const parsedHost = parseHost(host, isSpecial(r.scheme));
        const parsedPort = port === null ? r.port : normalizePort(port, r.scheme, value);
        r.host = parsedHost;
        r.port = parsedPort;
      } catch (_) { /* invalid hosts are ignored, like browsers do */ }
    }
    get hostname() { return this[RECORD].host ?? ''; }
    set hostname(v) {
      const r = this[RECORD];
      if (r.opaque !== null) return;
      try { r.host = parseHost(splitHostPort(String(v).split(/[/?#\\]/)[0])[0], isSpecial(r.scheme)); } catch (_) { /* ignored */ }
    }
    get port() { return this[RECORD].port; }
    set port(v) {
      const r = this[RECORD];
      if (r.host === null || r.host === '' || r.scheme === 'file') return;
      const digits = /^[0-9]*/.exec(String(v))[0];
      if (String(v) === '') { r.port = ''; return; }
      if (digits === '') return;
      try { r.port = normalizePort(digits, r.scheme, String(v)); } catch (_) { /* ignored */ }
    }
    get pathname() { return pathString(this[RECORD]); }
    set pathname(v) {
      const r = this[RECORD];
      if (r.opaque !== null) return;
      const special = isSpecial(r.scheme);
      let path = String(v);
      if (special && !/^[/\\]/.test(path)) path = '/' + path;
      r.path = parsePath(path, special, []);
    }
    get search() {
      const q = this[RECORD].query;
      return q ? '?' + q : '';
    }
    set search(v) {
      const r = this[RECORD];
      let s = String(v);
      if (s.startsWith('?')) s = s.slice(1);
      r.query = s === '' && String(v) === '' ? null : percentEncode(s, isSpecial(r.scheme) ? SPECIAL_QUERY_SET : QUERY_SET);
      this.#syncParams();
    }
    get searchParams() {
      if (!this[PARAMS]) {
        const params = new URLSearchParams(this[RECORD].query ?? '');
        params[PARAMS_URL] = this;
        this[PARAMS] = params;
      }
      return this[PARAMS];
    }
    get hash() {
      const f = this[RECORD].fragment;
      return f ? '#' + f : '';
    }
    set hash(v) {
      let s = String(v);
      if (s === '') { this[RECORD].fragment = null; return; }
      if (s.startsWith('#')) s = s.slice(1);
      this[RECORD].fragment = percentEncode(s, FRAGMENT_SET);
    }
    toString() { return this.href; }
    toJSON() { return this.href; }
    get [Symbol.toStringTag]() { return 'URL'; }
    static createObjectURL() { throw new DOMException('URL.createObjectURL is not supported', 'NotSupportedError'); }
    static revokeObjectURL() {}
  }

  class URLSearchParams {
    constructor(init = '') {
      define(this, PARAMS_LIST, []);
      define(this, PARAMS_URL, null);
      if (init instanceof URLSearchParams) {
        this[PARAMS_LIST] = init[PARAMS_LIST].map((pair) => pair.slice());
      } else if (init !== null && (typeof init === 'object' || typeof init === 'function')) {
        if (typeof init[Symbol.iterator] === 'function') {
          for (const pair of init) {
            const p = [...pair];
            if (p.length !== 2) throw new TypeError('Each query pair must be an iterable [name, value] tuple');
            this[PARAMS_LIST].push([String(p[0]), String(p[1])]);
          }
        } else {
          for (const k of Object.keys(init)) this[PARAMS_LIST].push([k, String(init[k])]);
        }
      } else {
        const s = String(init);
        this[PARAMS_LIST] = parseForm(s.startsWith('?') ? s.slice(1) : s);
      }
    }
    #update() {
      const url = this[PARAMS_URL];
      if (url) {
        const s = serializeForm(this[PARAMS_LIST]);
        url[RECORD].query = s === '' ? null : s;
      }
    }
    get size() { return this[PARAMS_LIST].length; }
    append(name, value) {
      this[PARAMS_LIST].push([String(name), String(value)]);
      this.#update();
    }
    delete(name, value) {
      name = String(name);
      this[PARAMS_LIST] = this[PARAMS_LIST].filter(([k, v]) => k !== name || (value !== undefined && v !== String(value)));
      this.#update();
    }
    get(name) {
      const pair = this[PARAMS_LIST].find(([k]) => k === String(name));
      return pair ? pair[1] : null;
    }
    getAll(name) { return this[PARAMS_LIST].filter(([k]) => k === String(name)).map(([, v]) => v); }
    has(name, value) {
      return this[PARAMS_LIST].some(([k, v]) => k === String(name) && (value === undefined || v === String(value)));
    }
    set(name, value) {
      name = String(name);
      const list = this[PARAMS_LIST];
      const i = list.findIndex(([k]) => k === name);
      if (i === -1) list.push([name, String(value)]);
      else {
        list[i] = [name, String(value)];
        this[PARAMS_LIST] = list.filter(([k], j) => j <= i || k !== name);
      }
      this.#update();
    }
    sort() {
      this[PARAMS_LIST].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
      this.#update();
    }
    forEach(callback, thisArg) {
      for (const [k, v] of this[PARAMS_LIST].slice()) callback.call(thisArg, v, k, this);
    }
    *keys() { for (const [k] of this[PARAMS_LIST].slice()) yield k; }
    *values() { for (const [, v] of this[PARAMS_LIST].slice()) yield v; }
    *entries() { for (const [k, v] of this[PARAMS_LIST].slice()) yield [k, v]; }
    [Symbol.iterator]() { return this.entries(); }
    toString() { return serializeForm(this[PARAMS_LIST]); }
    get [Symbol.toStringTag]() { return 'URLSearchParams'; }
  }

  expose('URL', URL);
  expose('URLSearchParams', URLSearchParams);

  // ---------------------------------------------------------------- Blob / File / FormData

  const BYTES = Symbol('bytes');
  const BLOB_TYPE = Symbol('type');
  const FILE_INFO = Symbol('file');
  // Bytes that are somewhere else until they are needed: { at, size, read(offset, length) }.
  const SOURCE = Symbol('source');

  function readSource({ at, size, read }, from = 0, to = size) {
    const out = new Uint8Array(to - from);
    for (let done = 0; done < out.length;) {
      const piece = read(at + from + done, Math.min(out.length - done, 8 << 20));
      if (!piece.length) throw new DOMException('The file is shorter than it was', 'NotReadableError');
      out.set(piece, done);
      done += piece.length;
    }
    return out;
  }
  // To read, not to keep or change.
  const bytesOf = (blob) => (blob[SOURCE] ? readSource(blob[SOURCE]) : blob[BYTES]);

  function partBytes(part) {
    if (part instanceof Blob) return bytesOf(part);
    const view = toBytes(part);
    return view ? view : utf8Encode(String(part));
  }

  function concatBytes(list) {
    const total = list.reduce((n, b) => n + b.length, 0);
    const out = new Uint8Array(total);
    let offset = 0;
    for (const b of list) { out.set(b, offset); offset += b.length; }
    return out;
  }

  const arrayBufferOf = (bytes) =>
    bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength ? bytes.buffer : bytes.slice().buffer;

  class Blob {
    constructor(parts = [], options = {}) {
      if (parts === null || typeof parts !== 'object' || typeof parts[Symbol.iterator] !== 'function') {
        throw new TypeError("Failed to construct 'Blob': The provided value cannot be converted to a sequence.");
      }
      define(this, BYTES, concatBytes(Array.from(parts, (p) => partBytes(p).slice())));
      const type = String((options && options.type) ?? '');
      define(this, BLOB_TYPE, /[^ -~]/.test(type) ? '' : type.toLowerCase());
    }
    get size() { return this[SOURCE] ? this[SOURCE].size : this[BYTES].length; }
    get type() { return this[BLOB_TYPE]; }
    slice(start = 0, end = this.size, contentType = '') {
      const size = this.size;
      const clamp = (n) => (n < 0 ? Math.max(size + n, 0) : Math.min(n, size));
      const from = clamp(Math.trunc(Number(start)) || 0);
      const to = clamp(end === undefined ? size : Math.trunc(Number(end)) || 0);
      const blob = new Blob([], { type: contentType });
      const source = this[SOURCE];
      if (source) define(blob, SOURCE, { at: source.at + from, size: Math.max(0, to - from), read: source.read });
      else blob[BYTES] = this[BYTES].slice(from, Math.max(from, to));
      return blob;
    }
    async text() { return utf8Decode(bytesOf(this)); }
    async arrayBuffer() { return partBytes(this).slice().buffer; }
    async bytes() { return partBytes(this).slice(); }
    stream() {
      const source = this[SOURCE], bytes = this[BYTES], size = this.size, step = source ? 1 << 20 : 65536;
      let offset = 0;
      return new ReadableStream({
        pull(controller) {
          if (offset >= size) return controller.close();
          const end = Math.min(offset + step, size);
          controller.enqueue(source ? readSource(source, offset, end) : bytes.slice(offset, end));
          offset = end;
        },
      });
    }
    get [Symbol.toStringTag]() { return 'Blob'; }
  }

  class File extends Blob {
    constructor(bits, name, options = {}) {
      if (arguments.length < 2) throw new TypeError("Failed to construct 'File': 2 arguments required");
      super(bits, options);
      define(this, FILE_INFO, {
        name: String(name),
        lastModified: options.lastModified === undefined ? Date.now() : Number(options.lastModified),
      });
    }
    get name() { return this[FILE_INFO].name; }
    get lastModified() { return this[FILE_INFO].lastModified; }
    get [Symbol.toStringTag]() { return 'File'; }
  }

  const ENTRIES = Symbol('entries');

  function formEntry(name, value, filename) {
    name = String(name);
    if (value instanceof Blob) {
      const fileName = filename !== undefined ? String(filename) : value instanceof File ? value.name : 'blob';
      if (!(value instanceof File) || filename !== undefined) value = new File([value], fileName, { type: value.type });
      return [name, value];
    }
    return [name, String(value)];
  }

  class FormData {
    constructor(form) {
      if (form !== undefined) throw new TypeError('FormData(form) is not supported');
      define(this, ENTRIES, []);
    }
    append(name, value, filename) { this[ENTRIES].push(formEntry(name, value, filename)); }
    delete(name) { this[ENTRIES] = this[ENTRIES].filter(([k]) => k !== String(name)); }
    get(name) {
      const e = this[ENTRIES].find(([k]) => k === String(name));
      return e ? e[1] : null;
    }
    getAll(name) { return this[ENTRIES].filter(([k]) => k === String(name)).map(([, v]) => v); }
    has(name) { return this[ENTRIES].some(([k]) => k === String(name)); }
    set(name, value, filename) {
      const entry = formEntry(name, value, filename);
      const i = this[ENTRIES].findIndex(([k]) => k === entry[0]);
      if (i === -1) this[ENTRIES].push(entry);
      else this[ENTRIES] = this[ENTRIES].filter(([k], j) => j < i || k !== entry[0]).map((e, j) => (j === i ? entry : e));
    }
    forEach(callback, thisArg) {
      for (const [k, v] of this[ENTRIES].slice()) callback.call(thisArg, v, k, this);
    }
    *keys() { for (const [k] of this[ENTRIES].slice()) yield k; }
    *values() { for (const [, v] of this[ENTRIES].slice()) yield v; }
    *entries() { for (const e of this[ENTRIES].slice()) yield [e[0], e[1]]; }
    [Symbol.iterator]() { return this.entries(); }
    get [Symbol.toStringTag]() { return 'FormData'; }
  }

  function encodeMultipart(form) {
    const boundary = '----DMFormBoundary' + crypto.randomUUID().replace(/-/g, '');
    const escape = (s) => s.replace(/\r/g, '%0D').replace(/\n/g, '%0A').replace(/"/g, '%22');
    const parts = [];
    for (const [name, value] of form[ENTRIES]) {
      let head = `--${boundary}\r\nContent-Disposition: form-data; name="${escape(name)}"`;
      if (value instanceof File) {
        head += `; filename="${escape(value.name)}"\r\nContent-Type: ${value.type || 'application/octet-stream'}\r\n\r\n`;
        parts.push(utf8Encode(head), bytesOf(value), utf8Encode('\r\n'));
      } else {
        parts.push(utf8Encode(`${head}\r\n\r\n${value.replace(/\r(?!\n)|(?<!\r)\n/g, '\r\n')}\r\n`));
      }
    }
    parts.push(utf8Encode(`--${boundary}--\r\n`));
    return { bytes: concatBytes(parts), contentType: `multipart/form-data; boundary=${boundary}` };
  }

  // A File whose bytes stay where they are: `read(offset, length)` gives them at once.
  function fileOf({ name, size, type, lastModified }, read) {
    const file = new File([], name, { type: type || '', lastModified });
    define(file, SOURCE, { at: 0, size, read });
    return file;
  }

  expose('Blob', Blob);
  expose('File', File);
  expose('FormData', FormData);

  // ---------------------------------------------------------------- Headers

  const HEADERS = Symbol('headers');

  function headerName(name) {
    name = String(name);
    if (!/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(name)) throw new TypeError(`Invalid header name: ${name}`);
    return name.toLowerCase();
  }

  function headerValue(value) {
    value = String(value).replace(/^[\t\n\r ]+|[\t\n\r ]+$/g, '');
    if (/[\0\r\n]/.test(value)) throw new TypeError('Invalid header value');
    return value;
  }

  class Headers {
    constructor(init) {
      define(this, HEADERS, new Map());
      if (init === undefined || init === null) return;
      if (init instanceof Headers) {
        for (const [k, values] of init[HEADERS]) this[HEADERS].set(k, values.slice());
      } else if (typeof init === 'object' && typeof init[Symbol.iterator] === 'function') {
        for (const pair of init) {
          const p = [...pair];
          if (p.length !== 2) throw new TypeError('Header pairs must contain exactly two items');
          this.append(p[0], p[1]);
        }
      } else if (typeof init === 'object') {
        for (const k of Object.keys(init)) {
          const v = init[k];
          if (Array.isArray(v)) v.forEach((x) => this.append(k, x));
          else if (v !== undefined) this.append(k, v);
        }
      } else {
        throw new TypeError('Invalid headers init');
      }
    }
    append(name, value) {
      const k = headerName(name);
      const v = headerValue(value);
      const map = this[HEADERS];
      if (map.has(k)) map.get(k).push(v);
      else map.set(k, [v]);
    }
    delete(name) { this[HEADERS].delete(headerName(name)); }
    get(name) {
      const values = this[HEADERS].get(headerName(name));
      return values ? values.join(', ') : null;
    }
    getSetCookie() { return (this[HEADERS].get('set-cookie') || []).slice(); }
    has(name) { return this[HEADERS].has(headerName(name)); }
    set(name, value) { this[HEADERS].set(headerName(name), [headerValue(value)]); }
    forEach(callback, thisArg) {
      for (const [k, v] of this.entries()) callback.call(thisArg, v, k, this);
    }
    *entries() {
      const names = [...this[HEADERS].keys()].sort();
      for (const k of names) {
        const values = this[HEADERS].get(k);
        if (!values) continue;
        if (k === 'set-cookie') for (const v of values) yield [k, v];
        else yield [k, values.join(', ')];
      }
    }
    *keys() { for (const [k] of this.entries()) yield k; }
    *values() { for (const [, v] of this.entries()) yield v; }
    [Symbol.iterator]() { return this.entries(); }
    get [Symbol.toStringTag]() { return 'Headers'; }
  }
  expose('Headers', Headers);

  // ---------------------------------------------------------------- Body, Request, Response

  // A body is null, { text }, { bytes } or { hostId } (a fetch response body still held by Swift).
  const BODY = Symbol('body');
  const USED = Symbol('used');
  const META = Symbol('meta');

  function extractBody(init) {
    if (init === null || init === undefined) return { body: null, type: null };
    if (typeof init === 'string') return { body: { text: init }, type: 'text/plain;charset=UTF-8' };
    if (init instanceof URLSearchParams) {
      return { body: { text: init.toString() }, type: 'application/x-www-form-urlencoded;charset=UTF-8' };
    }
    if (init instanceof FormData) {
      const { bytes, contentType } = encodeMultipart(init);
      return { body: { bytes }, type: contentType };
    }
    if (init instanceof Blob) return { body: { bytes: bytesOf(init) }, type: init.type || null };
    const view = toBytes(init);
    if (view) return { body: { bytes: view.slice() }, type: null };
    return { body: { text: String(init) }, type: 'text/plain;charset=UTF-8' };
  }

  function readBody(owner, as) {
    if (owner[USED]) return Promise.reject(new TypeError('Body has already been consumed.'));
    const body = owner[BODY];
    if (body) owner[USED] = true;
    try {
      if (!body) return Promise.resolve(as === 'text' ? '' : new Uint8Array(0));
      if (body.hostId !== undefined) {
        const data = hostCall('body.read', { id: body.hostId, as: as === 'text' ? 'text' : 'base64' });
        return Promise.resolve(as === 'text' ? data : base64ToBytes(data));
      }
      if (body.text !== undefined) return Promise.resolve(as === 'text' ? body.text : utf8Encode(body.text));
      return Promise.resolve(as === 'text' ? utf8DecodeRaw(stripBOM(body.bytes), false, false)[0] : body.bytes.slice());
    } catch (e) {
      return Promise.reject(e);
    }
  }

  const stripBOM = (b) => (b.length >= 3 && b[0] === 0xef && b[1] === 0xbb && b[2] === 0xbf ? b.subarray(3) : b);

  function cloneBody(body) {
    if (!body || body.hostId === undefined) return body;
    return { hostId: hostCall('body.clone', { id: body.hostId }) };
  }

  const BODY_STREAM = Symbol('bodyStream');

  class BodyMixin {
    // A ReadableStream over the body. The host has the whole body already (fetch buffers it), so the
    // stream hands it over as one chunk; reading it uses the body up like text() does.
    get body() {
      if (this[BODY_STREAM] !== undefined) return this[BODY_STREAM];
      let stream = null;
      if (this[BODY]) {
        const owner = this;
        let done = false;
        stream = new ReadableStream({
          pull(controller) {
            if (done) return controller.close();
            done = true;
            return readBody(owner, 'bytes').then((bytes) => {
              if (bytes.length) controller.enqueue(bytes);
              controller.close();
            });
          },
          cancel() { owner[USED] = true; },
        });
      }
      define(this, BODY_STREAM, stream);
      return stream;
    }
    get bodyUsed() { return !!this[USED]; }
    text() { return readBody(this, 'text'); }
    json() { return readBody(this, 'text').then((t) => JSON.parse(t)); }
    arrayBuffer() { return readBody(this, 'bytes').then(arrayBufferOf); }
    bytes() { return readBody(this, 'bytes'); }
    blob() {
      return readBody(this, 'bytes').then((b) => new Blob([b], { type: this.headers.get('content-type') || '' }));
    }
    formData() {
      const type = this.headers.get('content-type') || '';
      if (!/^application\/x-www-form-urlencoded/i.test(type)) {
        return Promise.reject(new TypeError('formData() only supports application/x-www-form-urlencoded bodies'));
      }
      return readBody(this, 'text').then((t) => {
        const form = new FormData();
        for (const [k, v] of parseForm(t)) form.append(k, v);
        return form;
      });
    }
  }

  const METHODS = ['DELETE', 'GET', 'HEAD', 'OPTIONS', 'POST', 'PUT', 'PATCH'];
  const neverAborted = () => new AbortController().signal;

  class Request extends BodyMixin {
    constructor(input, init = {}) {
      super();
      init = init || {};
      const source = input instanceof Request ? input : null;
      const url = source ? source.url : new URL(String(input), g.location.href).href;
      let method = String(init.method ?? (source ? source.method : 'GET'));
      if (METHODS.includes(method.toUpperCase())) method = method.toUpperCase();
      const headers = new Headers(init.headers ?? (source ? source.headers : undefined));
      let body = null;
      if (init.body !== undefined && init.body !== null) {
        if (method === 'GET' || method === 'HEAD') throw new TypeError('Request with GET/HEAD method cannot have body.');
        const extracted = extractBody(init.body);
        body = extracted.body;
        if (extracted.type && !headers.has('content-type')) headers.set('content-type', extracted.type);
      } else if (source && init.body === undefined) {
        body = source[BODY];
        if (body) source[USED] = true;
      }
      define(this, BODY, body);
      define(this, USED, false);
      Object.defineProperties(this, {
        url: { value: url, enumerable: true },
        method: { value: method, enumerable: true },
        headers: { value: headers, enumerable: true },
        signal: { value: init.signal ?? (source ? source.signal : neverAborted()), enumerable: true },
        redirect: { value: String(init.redirect ?? (source ? source.redirect : 'follow')), enumerable: true },
        credentials: { value: String(init.credentials ?? (source ? source.credentials : 'same-origin')), enumerable: true },
        mode: { value: String(init.mode ?? (source ? source.mode : 'cors')), enumerable: true },
        cache: { value: String(init.cache ?? (source ? source.cache : 'default')), enumerable: true },
        referrer: { value: String(init.referrer ?? (source ? source.referrer : 'about:client')), enumerable: true },
        keepalive: { value: !!(init.keepalive ?? (source ? source.keepalive : false)), enumerable: true },
      });
    }
    clone() {
      if (this.bodyUsed) throw new TypeError('Request body has already been used');
      const copy = new Request(this.url, this);
      copy[BODY] = cloneBody(this[BODY]);
      return copy;
    }
    get [Symbol.toStringTag]() { return 'Request'; }
  }

  class Response extends BodyMixin {
    constructor(body = null, init = {}) {
      super();
      init = init || {};
      const status = init.status === undefined ? 200 : Number(init.status);
      if (!Number.isInteger(status) || status < 200 || status > 599) {
        throw new RangeError(`Failed to construct 'Response': The status provided (${init.status}) is outside the range [200, 599].`);
      }
      const headers = new Headers(init.headers);
      const extracted = extractBody(body);
      if (extracted.type && !headers.has('content-type')) headers.set('content-type', extracted.type);
      define(this, BODY, extracted.body);
      define(this, USED, false);
      define(this, META, {
        status, statusText: String(init.statusText ?? ''), headers, type: 'default', url: '', redirected: false,
      });
    }
    get status() { return this[META].status; }
    get statusText() { return this[META].statusText; }
    get ok() { return this[META].status >= 200 && this[META].status < 300; }
    get headers() { return this[META].headers; }
    get type() { return this[META].type; }
    get url() { return this[META].url; }
    get redirected() { return this[META].redirected; }
    clone() {
      if (this.bodyUsed) throw new TypeError('Response body has already been used');
      const copy = new Response(null);
      copy[BODY] = cloneBody(this[BODY]);
      copy[META] = { ...this[META], headers: new Headers(this[META].headers) };
      return copy;
    }
    static error() {
      const r = new Response(null);
      r[META] = { ...r[META], status: 0, type: 'error' };
      return r;
    }
    static redirect(url, status = 302) {
      if (![301, 302, 303, 307, 308].includes(status)) throw new RangeError('Invalid status code');
      return new Response(null, { status, headers: { location: new URL(url, g.location.href).href } });
    }
    static json(data, init = {}) {
      const headers = new Headers(init.headers);
      if (!headers.has('content-type')) headers.set('content-type', 'application/json');
      return new Response(JSON.stringify(data), { ...init, headers });
    }
    get [Symbol.toStringTag]() { return 'Response'; }
  }

  function responseFromHost(meta) {
    const headers = new Headers();
    for (const [k, v] of meta.headers) {
      try { headers.append(k, v); } catch (_) { /* skip headers that are not valid in the Fetch API */ }
    }
    const r = new Response(null, { headers });
    r[BODY] = { hostId: meta.bodyId };
    r[META] = {
      ...r[META], status: meta.status, statusText: meta.statusText, type: 'basic', url: meta.url, redirected: meta.redirected,
    };
    return r;
  }

  function fetch(input, init) {
    return new Promise((resolve, reject) => {
      const request = new Request(input, init);
      const signal = request.signal;
      if (signal && signal.aborted) return reject(signal.reason);
      const args = {
        url: request.url, method: request.method, headers: [...request.headers], redirect: request.redirect,
        credentials: request.credentials,
      };
      // Whose rules apply besides the program's own (indium.task(id).fetch).
      if (init && init.task != null) args.task = String(init.task);
      // How to connect (ConnectionOptions): through libcurl, with a proxy, a browser's fingerprint or any certificate.
      for (const name of ['proxy', 'fingerprint', 'skipVerify']) if (init && init[name] != null) args[name] = init[name];
      const body = request[BODY];
      if (body) {
        request[USED] = true;
        if (body.text !== undefined) args.bodyText = body.text;
        else if (body.bytes !== undefined) args.bodyBase64 = bytesToBase64(body.bytes);
        else args.bodyBase64 = hostCall('body.read', { id: body.hostId, as: 'base64' });
      }
      const { id, promise } = hostAsync('fetch', args);
      const onAbort = () => {
        cancelAsync(id);
        reject(signal.reason);
      };
      const listen = signal && typeof signal.addEventListener === 'function';
      if (listen) signal.addEventListener('abort', onAbort, { once: true });
      const cleanup = () => { if (listen) signal.removeEventListener('abort', onAbort); };
      promise.then((meta) => { cleanup(); resolve(responseFromHost(meta)); }, (e) => { cleanup(); reject(e); });
    });
  }

  expose('Request', Request);
  expose('Response', Response);
  expose('fetch', fetch);

  // ---------------------------------------------------------------- XMLHttpRequest (async only, built on fetch)

  const XHR = Symbol('xhr');
  const XHR_EVENTS = ['loadstart', 'progress', 'abort', 'error', 'load', 'timeout', 'loadend'];
  const XHR_STATES = { UNSENT: 0, OPENED: 1, HEADERS_RECEIVED: 2, LOADING: 3, DONE: 4 };

  class XMLHttpRequestEventTarget extends EventTarget {
    constructor() {
      super();
      for (const type of XHR_EVENTS) this['on' + type] = null;
    }
  }

  class XMLHttpRequestUpload extends XMLHttpRequestEventTarget {}

  class XMLHttpRequest extends XMLHttpRequestEventTarget {
    constructor() {
      super();
      this.onreadystatechange = null;
      this.timeout = 0;
      this.withCredentials = false;
      this.responseType = '';
      define(this, 'upload', new XMLHttpRequestUpload());
      define(this, XHR, {
        state: 0, method: 'GET', url: '', headers: new Headers(), send: false, generation: 0, controller: null,
        timer: 0, timedOut: false, status: 0, statusText: '', responseURL: '', responseHeaders: new Headers(),
        response: null, text: '',
      });
    }
    get readyState() { return this[XHR].state; }
    get status() { return this[XHR].status; }
    get statusText() { return this[XHR].statusText; }
    get responseURL() { return this[XHR].responseURL; }
    get response() {
      const x = this[XHR];
      if (this.responseType === '' || this.responseType === 'text') return x.state >= 3 ? x.text : '';
      return x.state === 4 ? x.response : null;
    }
    get responseText() {
      if (this.responseType !== '' && this.responseType !== 'text') {
        throw new DOMException("responseText is only available if responseType is '' or 'text'", 'InvalidStateError');
      }
      return this[XHR].state >= 3 ? this[XHR].text : '';
    }
    get responseXML() { return null; }

    #setState(state) {
      this[XHR].state = state;
      fire(this, new Event('readystatechange'));
    }

    #progress(type, loaded = 0, total = 0) {
      fire(this, new ProgressEvent(type, { lengthComputable: total > 0, loaded, total }));
    }

    open(method, url, async = true, user = null, password = null) {
      if (async === false) {
        throw new DOMException('Synchronous XMLHttpRequest is not supported', 'InvalidAccessError');
      }
      const x = this[XHR];
      this.#terminate();
      const parsed = new URL(String(url), g.location.href);
      if (user !== null && user !== undefined) parsed.username = String(user);
      if (password !== null && password !== undefined) parsed.password = String(password);
      const upper = String(method).toUpperCase();
      Object.assign(x, {
        method: METHODS.includes(upper) ? upper : String(method), url: parsed.href, headers: new Headers(),
        send: false, status: 0, statusText: '', responseURL: '', responseHeaders: new Headers(), response: null,
        text: '', timedOut: false,
      });
      this.#setState(1);
    }

    setRequestHeader(name, value) {
      const x = this[XHR];
      if (x.state !== 1 || x.send) throw new DOMException('The object state must be OPENED.', 'InvalidStateError');
      x.headers.append(name, value);
    }

    overrideMimeType() {}

    getResponseHeader(name) {
      return this[XHR].state < 2 ? null : this[XHR].responseHeaders.get(name);
    }

    getAllResponseHeaders() {
      if (this[XHR].state < 2) return '';
      let out = '';
      for (const [k, v] of this[XHR].responseHeaders) out += `${k}: ${v}\r\n`;
      return out;
    }

    send(body = null) {
      const x = this[XHR];
      if (x.state !== 1 || x.send) throw new DOMException('The object state must be OPENED.', 'InvalidStateError');
      if (x.method === 'GET' || x.method === 'HEAD') body = null;
      x.send = true;
      const generation = ++x.generation;
      const controller = new AbortController();
      x.controller = controller;
      this.#progress('loadstart');
      if (this.timeout > 0) {
        x.timer = g.setTimeout(() => {
          if (generation !== x.generation) return;
          x.timedOut = true;
          controller.abort();
        }, this.timeout);
      }
      const responseType = this.responseType;
      fetch(x.url, { method: x.method, headers: x.headers, body, signal: controller.signal })
        .then(async (res) => {
          if (generation !== x.generation) return;
          Object.assign(x, {
            status: res.status, statusText: res.statusText, responseURL: res.url, responseHeaders: res.headers,
          });
          this.#setState(2);
          let loaded;
          if (responseType === '' || responseType === 'text' || responseType === 'json' || responseType === 'document') {
            x.text = await res.text();
            loaded = x.text.length;
            if (responseType === 'json') {
              try { x.response = JSON.parse(x.text); } catch (_) { x.response = null; }
            } else {
              x.response = responseType === 'document' ? null : x.text;
            }
          } else {
            const bytes = await res.bytes();
            loaded = bytes.length;
            x.response = responseType === 'blob'
              ? new Blob([bytes], { type: res.headers.get('content-type') || '' }) : arrayBufferOf(bytes);
          }
          if (generation !== x.generation) return;
          g.clearTimeout(x.timer);
          this.#setState(3);
          this.#progress('progress', loaded, loaded);
          x.send = false;
          this.#setState(4);
          this.#progress('load', loaded, loaded);
          this.#progress('loadend', loaded, loaded);
        })
        .catch((err) => {
          if (generation !== x.generation) return;
          g.clearTimeout(x.timer);
          Object.assign(x, { send: false, status: 0, statusText: '', response: null, text: '' });
          if (!x.timedOut) console.debug('XMLHttpRequest failed:', err);
          this.#setState(4);
          this.#progress(x.timedOut ? 'timeout' : 'error');
          this.#progress('loadend');
        });
    }

    #terminate() {
      const x = this[XHR];
      x.generation++;
      g.clearTimeout(x.timer);
      if (x.controller) x.controller.abort();
      x.controller = null;
    }

    abort() {
      const x = this[XHR];
      const active = x.send && x.state >= 1 && x.state < 4;
      this.#terminate();
      if (active) {
        Object.assign(x, { send: false, status: 0, statusText: '', response: null, text: '' });
        this.#setState(4);
        this.#progress('abort');
        this.#progress('loadend');
      }
      if (x.state === 4) x.state = 0;
    }
  }
  Object.assign(XMLHttpRequest, XHR_STATES);
  Object.assign(XMLHttpRequest.prototype, XHR_STATES);

  expose('XMLHttpRequestEventTarget', XMLHttpRequestEventTarget);
  expose('XMLHttpRequestUpload', XMLHttpRequestUpload);
  expose('XMLHttpRequest', XMLHttpRequest);

  // ---------------------------------------------------------------- ReadableStream (default readers only)

  const STREAM = Symbol('stream');

  function streamState(stream) {
    const s = stream && stream[STREAM];
    if (!s) throw new TypeError('not a stream');
    return s;
  }

  function closeStream(s) {
    s.state = 'closed';
    for (const r of s.reads.splice(0)) r.resolve({ value: undefined, done: true });
    s.closed.resolve();
  }

  function errorStream(s, e) {
    if (s.state !== 'readable') return;
    s.state = 'errored';
    s.error = e;
    s.queue.length = 0;
    for (const r of s.reads.splice(0)) r.reject(e);
    s.closed.reject(e);
  }

  function pullIfNeeded(s) {
    if (!s.started || s.state !== 'readable' || s.closeRequested || !s.source.pull) return;
    if (s.reads.length === 0 && s.queue.length >= s.highWaterMark) return;
    if (s.pulling) { s.pullAgain = true; return; }
    s.pulling = true;
    Promise.resolve()
      .then(() => s.source.pull.call(s.source, s.controller))
      .then(() => {
        s.pulling = false;
        if (s.pullAgain) { s.pullAgain = false; pullIfNeeded(s); }
      }, (e) => errorStream(s, e));
  }

  function cancelStream(s, reason) {
    if (s.state === 'closed') return Promise.resolve();
    if (s.state === 'errored') return Promise.reject(s.error);
    s.queue.length = 0;
    closeStream(s);
    const cancel = s.source.cancel;
    return Promise.resolve()
      .then(() => (cancel ? cancel.call(s.source, reason) : undefined))
      .then(() => undefined);
  }

  class ReadableStreamDefaultController {
    constructor(s) { define(this, STREAM, s); }
    get desiredSize() {
      const s = this[STREAM];
      if (s.state === 'errored') return null;
      if (s.state === 'closed') return 0;
      return s.highWaterMark - s.queue.length;
    }
    enqueue(chunk) {
      const s = this[STREAM];
      if (s.closeRequested || s.state !== 'readable') throw new TypeError('ReadableStream is not readable');
      const read = s.reads.shift();
      if (read) read.resolve({ value: chunk, done: false });
      else s.queue.push(chunk);
      pullIfNeeded(s);
    }
    close() {
      const s = this[STREAM];
      if (s.closeRequested || s.state !== 'readable') throw new TypeError('ReadableStream is not readable');
      s.closeRequested = true;
      if (s.queue.length === 0) closeStream(s);
    }
    error(e) { errorStream(this[STREAM], e); }
  }

  class ReadableStreamDefaultReader {
    constructor(stream) {
      const s = streamState(stream);
      if (s.reader) throw new TypeError('ReadableStream is locked');
      s.reader = this;
      define(this, STREAM, s);
    }
    get closed() {
      const s = this[STREAM];
      return s ? s.closed.promise : Promise.reject(new TypeError('reader was released'));
    }
    read() {
      const s = this[STREAM];
      if (!s) return Promise.reject(new TypeError('reader was released'));
      if (s.queue.length) {
        const value = s.queue.shift();
        if (s.closeRequested && s.queue.length === 0) closeStream(s);
        else pullIfNeeded(s);
        return Promise.resolve({ value, done: false });
      }
      if (s.state === 'closed') return Promise.resolve({ value: undefined, done: true });
      if (s.state === 'errored') return Promise.reject(s.error);
      return new Promise((resolve, reject) => {
        s.reads.push({ resolve, reject });
        pullIfNeeded(s);
      });
    }
    releaseLock() {
      const s = this[STREAM];
      if (!s) return;
      for (const r of s.reads.splice(0)) r.reject(new TypeError('reader was released'));
      s.reader = null;
      this[STREAM] = null;
    }
    cancel(reason) {
      const s = this[STREAM];
      return s ? cancelStream(s, reason) : Promise.reject(new TypeError('reader was released'));
    }
  }

  class ReadableStream {
    constructor(source = {}, strategy = {}) {
      if (source === null || typeof source !== 'object') throw new TypeError('underlying source must be an object');
      if (source.type === 'bytes') throw new TypeError('byte streams are not supported');
      const hwm = strategy && strategy.highWaterMark !== undefined ? Number(strategy.highWaterMark) : 1;
      const s = {
        state: 'readable', queue: [], reads: [], reader: null, source, highWaterMark: hwm >= 0 ? hwm : 1,
        started: false, pulling: false, pullAgain: false, closeRequested: false, error: undefined,
      };
      s.closed = {};
      s.closed.promise = new Promise((resolve, reject) => { s.closed.resolve = resolve; s.closed.reject = reject; });
      s.closed.promise.catch(() => {});
      s.controller = new ReadableStreamDefaultController(s);
      define(this, STREAM, s);
      const started = source.start ? source.start.call(source, s.controller) : undefined;
      Promise.resolve(started).then(() => { s.started = true; pullIfNeeded(s); }, (e) => errorStream(s, e));
    }
    get locked() { return streamState(this).reader !== null; }
    getReader(options) {
      if (options && options.mode !== undefined) throw new TypeError('only default readers are supported');
      return new ReadableStreamDefaultReader(this);
    }
    cancel(reason) {
      if (this.locked) return Promise.reject(new TypeError('ReadableStream is locked'));
      return cancelStream(streamState(this), reason);
    }
    async pipeTo(destination, options) {
      const o = options || {}, reader = this.getReader(), writer = destination.getWriter();
      try {
        for (;;) {
          if (o.signal && o.signal.aborted) throw o.signal.reason;
          const { value, done } = await reader.read();
          if (done) break;
          await writer.write(value);
        }
        if (!o.preventClose) await writer.close();
      } catch (e) {
        if (!o.preventCancel) await reader.cancel(e).catch(() => {});
        if (!o.preventAbort) await writer.abort(e).catch(() => {});
        throw e;
      } finally {
        reader.releaseLock();
        writer.releaseLock();
      }
    }
    async *values(options) {
      const reader = this.getReader();
      try {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) return;
          yield value;
        }
      } finally {
        if (!(options && options.preventCancel)) await reader.cancel().catch(() => {});
        reader.releaseLock();
      }
    }
    [Symbol.asyncIterator](options) { return this.values(options); }
    static from(iterable) {
      const it = iterable[Symbol.asyncIterator] ? iterable[Symbol.asyncIterator]() : iterable[Symbol.iterator]();
      return new ReadableStream({
        async pull(controller) {
          const { value, done } = await it.next();
          if (done) controller.close(); else controller.enqueue(value);
        },
        async cancel(reason) { if (it.return) await it.return(reason); },
      });
    }
    get [Symbol.toStringTag]() { return 'ReadableStream'; }
  }

  // ---------------------------------------------------------------- WritableStream: chunks go to the sink one after another

  class WritableStreamDefaultWriter {
    constructor(stream) {
      const s = streamState(stream);
      if (s.writer) throw new TypeError('WritableStream is locked');
      s.writer = this;
      define(this, STREAM, s);
    }
    get closed() { return this[STREAM] ? this[STREAM].closed.promise : Promise.reject(new TypeError('writer was released')); }
    get ready() { return this[STREAM] ? this[STREAM].tail.catch(() => {}) : Promise.reject(new TypeError('writer was released')); }
    get desiredSize() { const s = this[STREAM]; return s.state === 'writable' ? 1 - s.waiting : s.state === 'closed' ? 0 : null; }
    write(chunk) { return sinkCall(this[STREAM], (s) => s.sink.write && s.sink.write(chunk, s.controller)); }
    close() {
      const s = this[STREAM];
      const done = sinkCall(s, () => s.sink.close && s.sink.close());
      if (s && s.state === 'writable') s.state = 'closing';
      done.then(() => { s.state = 'closed'; s.closed.resolve(); }, () => {});
      return done;
    }
    abort(reason) { return this[STREAM] ? abortSink(this[STREAM], reason) : Promise.reject(new TypeError('writer was released')); }
    releaseLock() {
      if (this[STREAM]) this[STREAM].writer = null;
      this[STREAM] = null;
    }
  }

  function sinkCall(s, work) {
    if (!s) return Promise.reject(new TypeError('writer was released'));
    if (s.state === 'errored') return Promise.reject(s.error);
    if (s.state !== 'writable') return Promise.reject(new TypeError('WritableStream is closed'));
    s.waiting += 1;
    const done = s.tail.then(() => work(s)).then(() => { s.waiting -= 1; });
    done.catch((e) => failSink(s, e));
    s.tail = done;
    return done;
  }

  function failSink(s, e) {
    if (s.state === 'errored' || s.state === 'closed') return;
    s.state = 'errored';
    s.error = e;
    s.closed.reject(e);
  }

  async function abortSink(s, reason) {
    if (s.state === 'closed' || s.state === 'errored') return;
    failSink(s, reason === undefined ? new TypeError('WritableStream was aborted') : reason);
    if (s.sink.abort) await s.sink.abort(reason);
  }

  class WritableStream {
    constructor(sink = {}) {
      const s = { state: 'writable', sink, writer: null, waiting: 0, error: undefined, closed: {} };
      s.closed.promise = new Promise((resolve, reject) => { s.closed.resolve = resolve; s.closed.reject = reject; });
      s.closed.promise.catch(() => {});
      s.controller = { error: (e) => failSink(s, e) };
      s.tail = Promise.resolve().then(() => sink.start && sink.start(s.controller)).then(() => {});
      s.tail.catch((e) => failSink(s, e));
      define(this, STREAM, s);
    }
    get locked() { return streamState(this).writer !== null; }
    getWriter() { return new WritableStreamDefaultWriter(this); }
    abort(reason) { return this.locked ? Promise.reject(new TypeError('WritableStream is locked')) : abortSink(streamState(this), reason); }
    close() {
      if (this.locked) return Promise.reject(new TypeError('WritableStream is locked'));
      const writer = this.getWriter(), done = writer.close();
      writer.releaseLock();
      return done;
    }
    get [Symbol.toStringTag]() { return 'WritableStream'; }
  }

  expose('WritableStream', WritableStream);
  expose('WritableStreamDefaultWriter', WritableStreamDefaultWriter);
  expose('ReadableStream', ReadableStream);
  expose('ReadableStreamDefaultReader', ReadableStreamDefaultReader);
  expose('ReadableStreamDefaultController', ReadableStreamDefaultController);

  // Byte helpers for the Gopeed layer (gopeed.js); not part of any Web API.
  expose('__dm_bytes', Object.freeze({ toBytes, toBase64: bytesToBase64, fromBase64: base64ToBytes }));
  // Host op access with cancellation, for the same layer.
  expose('__dm_host', Object.freeze({ call: hostCall, start: hostAsync, cancel: cancelAsync, bytes: hostBytes, fileOf }));

  // ---------------------------------------------------------------- global aliases

  expose('global', g);
  expose('window', g);
  expose('self', g);
  expose('location', new URL('http://localhost'));

  return { settle, track };
})();
