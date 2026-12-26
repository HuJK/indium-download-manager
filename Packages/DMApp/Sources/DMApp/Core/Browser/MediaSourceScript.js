// MSE recording, the page's half. Runs in the page's own world before the page's scripts, only while the
// user has it on. The page gets media sources of ours. Until the user answered they do not open, so
// nothing plays. "Cancel": each stands in front of a real one and the page plays as it always did.
// A task: the media never reaches a real media source or the screen. Ours take it, tell the app, and
// the video element pretends to play it, as fast as the page brings more; so the page downloads all
// of it, and WebKit has no video to pause behind other apps. What somebody watches in the app comes first: the
// element jumps there, and back for what was left out. When the page stops, it goes on after a second. It is over when
// nothing is missing.
(() => {
  // ASKS: about every media source, before it plays. KEEPS: what the page plays is kept meanwhile, for a video that goes
  // full screen (FullscreenScript.js).
  const NAME = '__NAME__', ASKS = __ASKS__, KEEPS = __KEEPS__;
  const port = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[NAME];
  const Real = window.ManagedMediaSource || window.MediaSource;
  if (!port || !Real || Object.prototype.hasOwnProperty.call(window, NAME)) return;
  const managed = !!window.ManagedMediaSource && Real === window.ManagedMediaSource;
  const send = (m) => { port.postMessage(m); };
  const frame = Math.random().toString(36).slice(2) + Date.now().toString(36);
  const media = HTMLMediaElement.prototype;
  const own = (o, key) => Object.getOwnPropertyDescriptor(o, key);
  let count = 0, taken = false, refused = null, range = null;
  const LONG = 7200, BACK = 600; // s: of a video longer than that, from so long before where it is
  const PACE = 20000; // ms: media that comes only as fast as time goes by for so long is a broadcast's

  // Without a timer: those are slowed down out of sight.
  const channel = new MessageChannel(), jobs = [];
  channel.port1.onmessage = () => { const job = jobs.shift(); if (job) job(); };
  const soon = (job) => { jobs.push(job); channel.port2.postMessage(0); };
  const fail = (name, text) => { throw new DOMException(text || name, name); };

  // `onupdateend` and the like, besides addEventListener.
  const handlers = (proto, names) => {
    for (const name of names) {
      const key = Symbol(name);
      Object.defineProperty(proto, 'on' + name, { configurable: true, enumerable: true,
        get() { return this[key] ? this[key].f : null; },
        set(f) {
          if (this[key]) this.removeEventListener(name, this[key].g);
          this[key] = typeof f === 'function' ? { f, g: (e) => f.call(this, e) } : null;
          if (this[key]) this.addEventListener(name, this[key].g);
        } });
    }
  };

  // MARK: Time ranges

  const ranges = (list) => {
    const at = (i, n) => { if (!(i >= 0 && i < list.length)) fail('IndexSizeError'); return list[i][n]; };
    return { get length() { return list.length; }, start: (i) => at(i, 0), end: (i) => at(i, 1) };
  };
  const JOIN = 0.12; // what a real one closes over: a frame or two
  const PATIENCE = 10000; // ms: so long the page may take to bring something
  const add = (list, from, to) => {
    const out = [];
    for (const r of list) { if (r[1] < from - JOIN || r[0] > to + JOIN) out.push(r); else { from = Math.min(from, r[0]); to = Math.max(to, r[1]); } }
    out.push([from, to]);
    return out.sort((a, b) => a[0] - b[0]);
  };
  const cut = (list, from, to) => list.flatMap(([a, b]) => [[a, Math.min(b, from)], [Math.max(a, to), b]].filter(([x, y]) => y - x > 0.001));
  const both = (a, b) => a.flatMap(([x, y]) => b.map(([u, v]) => [Math.max(x, u), Math.min(y, v)]).filter(([p, q]) => q > p));

  // MARK: Reading segments: only their times

  class Reader {
    constructor() { this.tracks = new Map(); this.reset(); }
    reset() { this.rest = new Uint8Array(0); this.skip = 0; }
    // What this append completed: {init}, or {track, from, to} in seconds.
    read(u) {
      const found = [];
      if (this.skip >= u.length) { this.skip -= u.length; return found; }
      u = u.subarray(this.skip); this.skip = 0;
      if (this.rest.length) { const j = new Uint8Array(this.rest.length + u.length); j.set(this.rest); j.set(u, this.rest.length); u = j; }
      let at = 0;
      while (at + 8 <= u.length) {
        const v = new DataView(u.buffer, u.byteOffset + at, u.length - at);
        let size = v.getUint32(0), head = 8;
        const name = this.name(v, 4);
        if (size === 1) { if (v.byteLength < 16) break; size = v.getUint32(8) * 4294967296 + v.getUint32(12); head = 16; }
        if (size < head) fail('InvalidAccessError', 'not a media segment');
        if (name === 'moov' || name === 'moof') {
          if (v.byteLength < size) break;
          const box = new DataView(v.buffer, v.byteOffset, size);
          if (name === 'moov') { this.moov(box, head); found.push({ init: true }); } else this.moof(box, head, found);
        } else if (v.byteLength < size) { this.skip = size - v.byteLength; at = u.length; break; }
        at += size;
      }
      this.rest = u.slice(at);
      return found;
    }
    name(v, at) { return String.fromCharCode(v.getUint8(at), v.getUint8(at + 1), v.getUint8(at + 2), v.getUint8(at + 3)); }
    * boxes(v, from, to) {
      while (from + 8 <= to) {
        let size = v.getUint32(from), head = 8;
        if (size === 1) { size = v.getUint32(from + 8) * 4294967296 + v.getUint32(from + 12); head = 16; }
        if (size === 0) size = to - from;
        if (size < head || from + size > to) return;
        yield { name: this.name(v, from + 4), at: from + head, end: from + size };
        from += size;
      }
    }
    find(v, from, to, ...path) {
      let box = { at: from, end: to };
      for (const name of path) { box = [...this.boxes(v, box.at, box.end)].find((b) => b.name === name); if (!box) return null; }
      return box;
    }
    moov(v, head) {
      this.tracks.clear();
      for (const trak of this.boxes(v, head, v.byteLength)) {
        if (trak.name !== 'trak') continue;
        const tkhd = this.find(v, trak.at, trak.end, 'tkhd'), mdhd = this.find(v, trak.at, trak.end, 'mdia', 'mdhd');
        const hdlr = this.find(v, trak.at, trak.end, 'mdia', 'hdlr'), stsd = this.find(v, trak.at, trak.end, 'mdia', 'minf', 'stbl', 'stsd');
        if (!tkhd || !mdhd || !hdlr) continue;
        const kind = this.name(v, hdlr.at + 8);
        if (kind !== 'vide' && kind !== 'soun') continue;
        if (stsd) for (const e of this.boxes(v, stsd.at + 8, stsd.end)) if (e.name === 'encv' || e.name === 'enca') this.locked = true;
        const wide = v.getUint8(tkhd.at) === 1;
        this.tracks.set(v.getUint32(tkhd.at + (wide ? 20 : 12)), { kind, scale: v.getUint32(mdhd.at + (v.getUint8(mdhd.at) === 1 ? 20 : 12)) || 1, duration: 0,
          width: v.getUint32(tkhd.end - 8) / 65536, height: v.getUint32(tkhd.end - 4) / 65536 });
      }
      const mvex = this.find(v, head, v.byteLength, 'mvex');
      if (mvex) for (const t of this.boxes(v, mvex.at, mvex.end)) {
        const track = t.name === 'trex' && this.tracks.get(v.getUint32(t.at + 4));
        if (track) track.duration = v.getUint32(t.at + 12);
      }
    }
    moof(v, head, found) {
      if (!this.tracks.size) fail('InvalidStateError', 'media before its initialization segment');
      for (const traf of this.boxes(v, head, v.byteLength)) {
        if (traf.name !== 'traf') continue;
        const tfhd = this.find(v, traf.at, traf.end, 'tfhd'), tfdt = this.find(v, traf.at, traf.end, 'tfdt');
        const track = tfhd && (this.tracks.get(v.getUint32(tfhd.at + 4)) || (this.tracks.size === 1 && [...this.tracks.values()][0]));
        if (!track) continue;
        const flags = v.getUint32(tfhd.at) & 0xffffff;
        const usual = flags & 8 ? v.getUint32(tfhd.at + 8 + (flags & 1 ? 8 : 0) + (flags & 2 ? 4 : 0)) : track.duration;
        let time = 0, from = Infinity, to = -Infinity;
        if (tfdt) time = v.getUint8(tfdt.at) === 1 ? v.getUint32(tfdt.at + 4) * 4294967296 + v.getUint32(tfdt.at + 8) : v.getUint32(tfdt.at + 4);
        for (const trun of this.boxes(v, traf.at, traf.end)) {
          if (trun.name !== 'trun') continue;
          const f = v.getUint32(trun.at) & 0xffffff, n = v.getUint32(trun.at + 4);
          let at = trun.at + 8 + (f & 1 ? 4 : 0) + (f & 4 ? 4 : 0);
          for (let i = 0; i < n && at <= trun.end; i++) {
            let length = usual, late = 0;
            if (f & 0x100) { length = v.getUint32(at); at += 4; }
            if (f & 0x200) at += 4;
            if (f & 0x400) at += 4;
            if (f & 0x800) { late = v.getUint8(trun.at) ? v.getInt32(at) : v.getUint32(at); at += 4; }
            from = Math.min(from, time + late);
            to = Math.max(to, time + late + length);
            time += length;
          }
        }
        if (to > from) found.push({ track, from: from / track.scale, to: to / track.scale });
      }
    }
  }

  // MARK: Source buffers

  const encode = (u) => {
    if (u.toBase64) return u.toBase64();
    let s = '';
    for (let i = 0; i < u.length; i += 32768) s += String.fromCharCode.apply(null, u.subarray(i, i + 32768));
    return btoa(s);
  };

  class Buffer extends EventTarget {
    #s; #id = ++count; #reader = new Reader(); #ranges = {}; #had = {}; #end = null;
    #busy = false; #start = 0; #stop = Infinity;
    #mode = 'segments'; #offset = 0;
    // While the page is only watched: the real one, which gets everything too.
    #real = null;
    constructor(source, type, real = null) {
      super();
      this.#s = source; this.#real = real;
      if (real) for (const n of ['updatestart', 'update', 'updateend', 'error', 'abort', 'bufferedchange']) real.addEventListener(n, () => { if (this.#real) this.dispatchEvent(new Event(n)); });
      send({ k: 'open', s: source.id, b: frame + '.' + this.#id, type: String(type) });
    }
    get real() { return this.#real; }
    // From here on it is ours alone, with what the real one still has.
    detach() {
      const left = this.#real.buffered, list = [...Array(left.length).keys()].map((i) => [left.start(i), left.end(i)]);
      for (const kind of Object.keys(this.#ranges)) this.#ranges[kind] = both(this.#ranges[kind], list);
      this.#real = null;
    }
    get updating() { return this.#real ? this.#real.updating : this.#busy; }
    get appendWindowStart() { return this.#start; }
    set appendWindowStart(t) { if (this.#real) this.#real.appendWindowStart = t; this.#start = +t; }
    get appendWindowEnd() { return this.#stop; }
    set appendWindowEnd(t) { if (this.#real) this.#real.appendWindowEnd = t; this.#stop = +t; }
    get audioTracks() { return []; }
    get videoTracks() { return []; }
    get textTracks() { return []; }
    #usable() {
      if (!this.#s.buffers.includes(this)) fail('InvalidStateError', 'the source buffer was removed');
      if (this.updating) fail('InvalidStateError', 'the source buffer is updating');
    }
    get mode() { return this.#mode; }
    set mode(m) { this.#usable(); if (this.#real) this.#real.mode = m; this.#mode = m; this.#end = null; }
    get timestampOffset() { return this.#offset; }
    set timestampOffset(o) { this.#usable(); if (this.#real) this.#real.timestampOffset = o; this.#offset = +o; this.#end = null; }
    get spans() { return Object.values(this.#ranges).reduce((a, b) => (a ? both(a, b) : b), null) || []; }
    get buffered() { return this.#real ? this.#real.buffered : ranges(this.spans); }
    // All it ever got, also what the page removed since.
    get had() { return Object.values(this.#had).reduce((a, b) => (a ? both(a, b) : b), null) || []; }
    // One of its tracks has this part.
    covers(from, to) { return Object.values(this.#had).some((list) => list.some(([a, b]) => a <= from + JOIN && b >= to - JOIN)); }
    #work(job) {
      this.#busy = true;
      soon(() => {
        this.dispatchEvent(new Event('updatestart'));
        let ok = true;
        try { job(); } catch (e) { ok = false; }
        if (!this.#busy) return; // abort() ended it
        this.#busy = false;
        if (!ok) this.dispatchEvent(new Event('error')); else this.dispatchEvent(new Event('update'));
        this.dispatchEvent(new Event('updateend'));
        this.#s.step();
      });
    }
    appendBuffer(data) {
      this.#usable();
      if (!ArrayBuffer.isView(data) && !(data instanceof ArrayBuffer)) throw new TypeError('not an ArrayBuffer');
      const u = ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : new Uint8Array(data);
      if (this.#real) { this.#real.appendBuffer(data); if (this.#s.deaf) return; } else this.#s.reopen();
      const at = { o: this.#offset, from: this.appendWindowStart, seq: this.#mode === 'sequence' };
      if (Number.isFinite(this.appendWindowEnd)) at.to = this.appendWindowEnd;
      for (let i = 0; i < u.length; i += 4194304) send({ k: 'data', s: this.#s.id, b: frame + '.' + this.#id, d: encode(u.subarray(i, i + 4194304)), ...at });
      const copy = u.slice();
      if (this.#real) { try { this.#take(copy); } catch (_) {} } else this.#work(() => this.#take(copy));
    }
    #take(u) {
        for (const f of this.#reader.read(u)) {
          if (f.init) {
            for (const t of this.#reader.tracks.values()) { this.#ranges[t.kind] = this.#ranges[t.kind] || []; if (t.kind === 'vide') this.#s.size = [t.width, t.height]; }
            if (this.#reader.locked) send({ k: 'locked', s: this.#s.id });
            this.#s.described(this);
            continue;
          }
          if (this.#mode === 'sequence') { if (this.#end === null) this.#end = this.#offset; this.#offset = this.#end - f.from; }
          const from = Math.max(f.from + this.#offset, this.appendWindowStart), to = Math.min(f.to + this.#offset, this.appendWindowEnd);
          if (this.#mode === 'sequence') this.#end = to;
          if (to > from) {
            this.#ranges[f.track.kind] = add(this.#ranges[f.track.kind], from, to);
            this.#had[f.track.kind] = add(this.#had[f.track.kind] || [], from, to);
          }
          this.#s.feed();
          this.#s.reaches(to);
          this.#s.came(from, to);
        }
    }
    abort() {
      if (this.#s.readyState !== 'open') fail('InvalidStateError');
      if (this.#real) this.#real.abort();
      const was = this.#busy;
      this.#busy = false;
      this.#reader.reset();
      this.#start = 0; this.#stop = Infinity;
      send({ k: 'reset', s: this.#s.id, b: frame + '.' + this.#id });
      if (was) { this.dispatchEvent(new Event('abort')); this.dispatchEvent(new Event('updateend')); }
    }
    remove(from, to) {
      this.#usable();
      const drop = () => { for (const kind of Object.keys(this.#ranges)) this.#ranges[kind] = cut(this.#ranges[kind], from, to); };
      if (this.#real) { this.#real.remove(from, to); return drop(); }
      this.#s.reopen();
      this.#work(drop);
    }
    changeType(type) { this.#usable(); if (!supported(type)) fail('NotSupportedError'); if (this.#real) this.#real.changeType(type); this.#reader.reset(); send({ k: 'reset', s: this.#s.id, b: frame + '.' + this.#id }); }
  }
  handlers(Buffer.prototype, ['updatestart', 'update', 'updateend', 'error', 'abort', 'bufferedchange']);

  class List extends EventTarget {}
  handlers(List.prototype, ['addsourcebuffer', 'removesourcebuffer']);
  const listOf = (buffers) => {
    const list = new List();
    buffers.forEach((b, i) => { list[i] = b; });
    Object.defineProperty(list, 'length', { value: buffers.length });
    list[Symbol.iterator] = () => buffers[Symbol.iterator]();
    return list;
  };

  // MARK: Media sources

  // Only MP4 segments can be put together again: the page is told so and picks them.
  const real = { supported: Real.isTypeSupported };
  const supported = (type) => /^\s*(audio|video)\/mp4\b/i.test(String(type)) && real.supported.call(Real, type);
  const sources = new Map();

  class Source extends EventTarget {
    // mode: null until the user answered, 'task', 'page' (a real one behind it), or 'watch' (the same, and what the page
    // gives it is kept, for a task to take over from the middle).
    id = frame + ':' + (++count);
    mode = taken ? 'task' : ASKS && refused !== location.href ? null : KEEPS ? 'watch' : 'page';
    deaf = false; // nobody will ask for it any more
    buffers = []; element = null; size = [0, 0];
    fed = 0; apart = 300; // when media came last, and how far apart it usually comes (ms)
    #state = 'closed'; #duration = NaN; #real = null; #live = null;
    isLive = false; first = null; end = null; own = []; #grew = 0; // see `missing`
    lo = 0; hi = Infinity; #ranged = false; #pace = null;
    // Which part of it is wanted, once its length is known. What the user wrote is for the video, not for an ad before it.
    settle(at) {
      const d = this.#duration, again = range && range.used;
      if (this.#ranged || Number.isNaN(d)) return;
      this.#ranged = true;
      let from = null, to = null;
      if (range && !range.used && d >= 60) { ({ from = null, to = null } = range); range.used = true; }
      // Without an end, and nobody says how far back it goes: from here on.
      const rolls = d === Infinity && !this.#live;
      // Not the first long one here: the page's player began anew, and what was before is there.
      this.lo = from !== null ? from : rolls || (again && d > LONG) ? at : d > LONG ? Math.max(0, at - BACK) : 0;
      if (to !== null && to > this.lo) this.hi = to;
      if (this.#live && d === Infinity) this.lo = Math.max(this.lo, this.#live[0]);
      if (d > 86400 && Number.isFinite(d)) this.isLive = true; // no video is that long (YouTube's broadcasts say so)
      if (this.isLive || d === Infinity) { if (this.first === null || this.lo < this.first) this.first = this.lo; }
    }
    // Some sites give a broadcast an end that never comes (YouTube: an hour from now).
    #paced(from, to) {
      const now = performance.now(), p = this.#pace;
      if (this.isLive || !Number.isFinite(this.#duration) || this.#duration - to < 60) { this.#pace = null; return; }
      if (!p || from > p.last + 1 || to < p.last - 30) { this.#pace = { now, to, last: to }; return; }
      p.last = Math.max(p.last, to);
      if (now - p.now < PACE) return;
      const speed = (p.last - p.to) / ((now - p.now) / 1000);
      if (speed > 0.6 && speed < 1.5) { this.isLive = true; this.first = this.lo; }
      this.#pace = null;
    }

    static isTypeSupported(type) { return supported(type); }
    static get canConstructInDedicatedWorker() { return false; } // a worker's could not be seen from here

    get behind() {
      if (this.#real) return this.#real;
      this.#real = new Real();
      for (const name of ['sourceopen', 'sourceended', 'sourceclose', 'startstreaming', 'endstreaming']) this.#real.addEventListener(name, () => { if (this.through) this.dispatchEvent(new Event(name)); });
      return this.#real;
    }
    get through() { return this.mode === 'page' || this.mode === 'watch'; }
    get readyState() { return this.through ? this.behind.readyState : this.#state; }
    get streaming() { return this.through ? this.behind.streaming : this.#state === 'open'; }
    get sourceBuffers() { return this.mode === 'page' ? this.behind.sourceBuffers : listOf(this.buffers); }
    get activeSourceBuffers() { return this.mode === 'page' ? this.behind.activeSourceBuffers : listOf(this.buffers); }
    get duration() { return this.through ? this.behind.duration : this.#duration; }
    set duration(d) {
      if (this.through) { this.behind.duration = d; return; }
      if (this.#state !== 'open' || this.buffers.some((b) => b.updating)) fail('InvalidStateError');
      // Some players give a live one a length that grows with it.
      if (Number.isFinite(this.#duration) && +d > this.#duration + 0.5 && Number.isFinite(+d) && ++this.#grew > 2) { this.isLive = true; if (this.#ranged) this.first = this.lo; }
      this.#length(+d);
    }
    #length(d) {
      if (d === this.#duration) return;
      this.#duration = d;
      if (this.element && !this.through) this.element.fire('durationchange');
    }
    // What it ever got, of all tracks.
    get got() { return this.buffers.length ? this.buffers.map((x) => x.had).reduce(both) : []; }
    // How far one can look back in a live one; null: not worth it.
    get window() { const w = this.isLive && this.#live; return w && w[1] - w[0] >= 30 ? w : null; }
    // The parts it still needs: of a video from its beginning to its end, of a live one from where the recording began.
    // `gone`: those that do not come any more.
    parts() {
      const got = this.got, d = this.#duration, none = { missing: [], gone: this.own };
      if (!got.length || (!this.isLive && !Number.isFinite(d))) return none;
      const last = got[got.length - 1][1];
      const whole = this.isLive ? [this.first, Math.max(last, this.window && this.end === null ? this.window[1] : 0)] : [this.lo, this.end === null ? d : Math.min(d, this.end)];
      whole[1] = Math.min(whole[1], this.hi);
      if (!(whole[1] > whole[0])) return none;
      const open = [...got, ...this.own].reduce((list, [a, b]) => cut(list, a, b), [whole]).filter(([a, b]) => b - a > 0.5);
      if (!this.isLive) return { missing: open, gone: this.own };
      // Nobody says how far back it goes, only that it has a length: worth a try.
      const back = this.window ? this.window[0] : Number.isFinite(d) ? -Infinity : last;
      return { missing: cut(open, -Infinity, back).filter(([a, b]) => b - a > 0.5), gone: [...this.own, ...cut(open, back, Infinity)] };
    }
    came(from, to) {
      if (this.first === null) this.first = from;
      if (this.end !== null && to > this.end + JOIN) this.end = null;
      if (this.#duration === Infinity && (this.#live || to - this.first > 30)) this.isLive = true;
      if (this.mode === 'task') { this.settle(this.element ? this.element.time : from); this.#paced(from, to); }
      if (this.element) this.element.came(from, to);
    }
    get spans() {
      const all = this.buffers.map((b) => b.spans);
      if (!all.length) return [];
      // At the end the shorter track counts as long as the longer one.
      if (this.#state === 'ended') { const end = Math.max(...all.flat().map((r) => r[1]), 0); for (const s of all) if (s.length) s[s.length - 1] = [s[s.length - 1][0], end]; }
      return all.reduce(both);
    }
    addSourceBuffer(type) {
      if (this.mode === 'page') return this.behind.addSourceBuffer(type);
      if (!supported(type)) fail('NotSupportedError');
      if (this.mode === 'watch') {
        const b = new Buffer(this, type, this.behind.addSourceBuffer(type));
        this.buffers.push(b);
        return b;
      }
      if (this.#state !== 'open') fail('InvalidStateError');
      const b = new Buffer(this, type);
      this.buffers.push(b);
      return b;
    }
    removeSourceBuffer(b) {
      if (this.mode === 'page') return this.behind.removeSourceBuffer(b);
      if (!this.buffers.includes(b)) fail('NotFoundError');
      if (b.real) this.behind.removeSourceBuffer(b.real);
      this.buffers = this.buffers.filter((x) => x !== b);
    }
    endOfStream(error) {
      if (this.through) return error === undefined ? this.behind.endOfStream() : this.behind.endOfStream(error);
      if (this.#state !== 'open' || this.buffers.some((b) => b.updating)) fail('InvalidStateError');
      this.#state = 'ended';
      soon(() => this.dispatchEvent(new Event('sourceended')));
      const end = Math.max(0, ...this.buffers.flatMap((b) => b.spans.map((r) => r[1])));
      if (!error && end > 0) {
        this.#length(end);
        this.end = end;
        // One track is a little longer than the other.
        const last = Math.max(0, ...this.got.map((r) => r[1]));
        if (end - last < 10) this.own.push([last, end]);
      }
      this.step();
    }
    setLiveSeekableRange(a, b) { if (this.through) this.behind.setLiveSeekableRange(a, b); this.#live = [a, b]; }
    clearLiveSeekableRange() { if (this.through) this.behind.clearLiveSeekableRange(); this.#live = null; }
    // Some players name a live range for any video: only one without an end is live.
    get live() { return this.#duration === Infinity ? this.#live || [0, 0] : null; }

    // The user said yes while it plays: the real one goes, with what it had; the page notices nothing.
    takeOver(e, shadow) {
      const busy = this.buffers.find((b) => b.updating);
      if (busy) { busy.addEventListener('updateend', () => soon(() => this.takeOver(e, shadow)), { once: true }); return; }
      const real = this.behind, state = real.readyState, isNew = state === 'closed' && !this.buffers.length, time = e.currentTime, ready = e.readyState;
      this.buffers.forEach((b) => b.detach());
      this.#duration = real.duration;
      this.#state = state === 'closed' && !isNew ? 'open' : state;
      this.mode = 'task';
      this.settle(time);
      shadow.resume(e, time, ready);
      if (isNew) this.open();
    }
    reopen() { if (this.#state === 'ended') { this.#state = 'open'; soon(() => this.dispatchEvent(new Event('sourceopen'))); } }
    feed() {
      const now = performance.now(), gap = now - this.fed;
      if (gap < 10000 && gap > 20) this.apart += (gap - this.apart) * 0.2;
      this.fed = now;
    }
    reaches(t) { if (!this.through && (Number.isNaN(this.#duration) || t > this.#duration)) this.#length(t); }
    described(b) { b.ready = true; if (!this.through && Number.isNaN(this.#duration)) this.#length(Infinity); this.step(); }
    get complete() { return this.buffers.length > 0 && this.buffers.every((b) => b.ready); }
    step() { if (this.element) this.element.step(); }
    open() {
      if (this.mode !== 'task' || this.#state !== 'closed') return;
      this.#state = 'open';
      soon(() => { this.dispatchEvent(new Event('sourceopen')); if (managed) this.dispatchEvent(new Event('startstreaming')); });
    }
    close() {
      if (this.through || this.#state === 'closed') return;
      this.#state = 'closed';
      this.buffers = [];
      soon(() => this.dispatchEvent(new Event('sourceclose')));
    }
  }
  handlers(Source.prototype, ['sourceopen', 'sourceended', 'sourceclose', 'startstreaming', 'endstreaming']);
  Object.defineProperty(Source, 'name', { value: Real.name });
  for (const name of ['ManagedMediaSource', 'MediaSource', 'WebKitMediaSource']) {
    if (window[name]) Object.defineProperty(window, name, { value: Source, configurable: true, writable: true });
  }
  if (window.MediaCapabilities && MediaCapabilities.prototype.decodingInfo) {
    const info = MediaCapabilities.prototype.decodingInfo;
    MediaCapabilities.prototype.decodingInfo = async function (c) {
      const result = await info.apply(this, arguments);
      const fits = !c || c.type !== 'media-source' || [c.video, c.audio].every((t) => !t || supported(t.contentType));
      return fits ? result : { ...result, supported: false, smooth: false, powerEfficient: false };
    };
  }

  // MARK: The video element that plays one of ours

  const shadows = new WeakMap(); // element -> Shadow
  const byURL = new Map();
  const src = own(media, 'src'), srcObject = own(media, 'srcObject');
  const play = media.play, pause = media.pause, load = media.load;
  const setAttribute = Element.prototype.setAttribute, removeAttribute = Element.prototype.removeAttribute;

  // What the page lets the system's controls do: its player goes where it is told there even when it puts the element back
  // by itself. By how much, not where to: its own clock may be another one.
  // A task's page makes no sound, so it is not among what the system's controls are for: as soon as something else is heard,
  // the app's own player for one, WebKit would have the page pause itself.
  const acts = {}, session = window.MediaSession && MediaSession.prototype, said = session && own(session, 'playbackState');
  let silence = () => {};
  if (session && said && said.set) {
    const act = session.setActionHandler;
    let state = 'none';
    session.setActionHandler = function (name, f) { act.call(this, name, taken ? null : f); acts[name] = f; };
    Object.defineProperty(session, 'playbackState', { ...said,
      get() { return taken ? state : said.get.call(this); },
      set(v) { if (!taken) said.set.call(this, v); else if (['none', 'paused', 'playing'].includes(String(v))) state = String(v); } });
    silence = () => {
      const system = navigator.mediaSession;
      state = said.get.call(system);
      for (const name of Object.keys(acts)) act.call(system, name, null);
      said.set.call(system, 'none');
    };
  }

  // What stops goes on (`wake`), whoever stopped it: the one that played last, unless the task itself is paused.
  let latest = null, halted = false;

  class Shadow {
    time = 0; paused = true; ended = false; seeking = false; rate = 1; state = 0; waits = []; most = 0; last = 0; told = 0;
    // What the app needs first, [from, to] each; where the page was sent, until something came there; how often it brought
    // nothing for a place; and whether it was sent anywhere yet. `lacks`: it was asked for all, and parts are still missing.
    wants = []; early = 0; refused = 0; aim = null; tries = new Map(); went = false; hungry = 0; lacks = null;
    since = 0; woken = 0;
    constructor(e, source, url) {
      this.e = new WeakRef(e); this.source = source; this.url = url;
      source.element = this;
      sources.set(source.id, source);
      this.paused = !e.autoplay;
    }
    // Never within the page's own call, as in a browser: it may listen only after it.
    fire(name) { soon(() => { const e = this.e.deref(); if (e && shadows.get(e) === this) e.dispatchEvent(new Event(name)); }); }
    get spans() { return this.source.spans; }
    ahead() { const r = this.spans.find(([a, b]) => a <= this.time + JOIN && b > this.time); return r ? r[1] - this.time : 0; }
    settle() { this.waits.splice(0).forEach((w) => w.ok()); }

    play() {
      return new Promise((ok, no) => {
        this.waits.push({ ok, no });
        if (this.source.mode !== 'task') { this.paused = false; return; }
        latest = this;
        if (this.ended) this.seek(0);
        if (this.paused) { this.paused = false; this.fire('play'); }
        if (this.state >= 3) { this.fire('playing'); this.settle(); } else this.fire('waiting');
        this.run();
      });
    }
    pause() {
      if (this.paused) return;
      this.paused = true;
      this.waits.splice(0).forEach((w) => w.no(new DOMException('paused', 'AbortError')));
      if (this.source.mode !== 'task') return;
      this.since = performance.now();
      this.fire('timeupdate'); this.fire('pause'); this.tell('pause');
    }
    // It goes on after a second; when it is stopped again before anything came, after two, and so on. Not while the page
    // plays something else, an ad for one.
    wake(now) {
      if (halted || this.ended || latest !== this || now - this.since < Math.min(1000 * 2 ** this.woken, 30000)) return;
      if (shown().some((s) => !s.paused) || [...document.querySelectorAll('video')].some((e) => !faked(e) && !e.paused && !e.muted)) return;
      this.since = now; this.woken++;
      this.start();
    }
    // The page has to know that it goes on, not only the element.
    start() {
      this.play().catch(() => {});
      try { if (acts.play) acts.play({ action: 'play' }); } catch (_) {}
    }
    seek(t) {
      const d = this.source.duration;
      this.time = Math.max(0, Number.isFinite(d) ? Math.min(+t, d) : +t);
      this.ended = false; this.seeking = true;
      if (this.state > 1) this.state = 1;
      this.fire('seeking'); this.fire('timeupdate'); soon(() => this.step());
    }
    insist(t) {
      const by = t - this.time, name = by < 0 ? 'seekbackward' : 'seekforward';
      if (!acts[name]) return this.seek(t);
      try { acts[name]({ action: name, seekOffset: Math.abs(by) }); } catch (_) { this.seek(t); }
    }
    // The page's player goes somewhere by itself. Right after it was sent to a place: the earliest it can give.
    moved(t) {
      const aim = this.aim;
      if (aim && +t > aim.at + 1 && +t < aim.to && performance.now() - aim.since < 5000) aim.earliest = +t;
      else if (aim && Math.abs(+t - aim.at) > 1 && !aim.earliest) { aim.off = performance.now(); aim.back = true; }
      this.seek(t);
    }
    // Starts over once the user said yes.
    begin() {
      this.fire('loadstart');
      this.source.open();
      this.paused = true;
      this.play().catch(() => {});
    }
    // Goes on in place of the real one, from where it was.
    resume(e, time, ready) {
      this.real = false;
      const paused = e.paused;
      // At once to where the part begins, while the page can still give it; then on from there.
      const got = this.source.got;
      this.early = got.length && got[0][0] > this.source.lo + 1 ? got[0][0] : 0;
      Object.assign(this, { time, state: ready, loaded: ready > 1, paused, ended: false, seeking: false, rate: 1 });
      srcObject.set.call(e, null); removeAttribute.call(e, 'src'); load.call(e);
      latest = this;
      if (paused) this.start(); // it was stopped for the question
      this.run();
      this.tell('playing');
      this.step();
    }
    run() {
      if (this.timer) return;
      this.last = this.hungry = performance.now();
      if (this.aim) this.aim.since = this.last;
      this.timer = setInterval(() => this.step(), 200);
    }
    stop() { clearInterval(this.timer); this.timer = null; }

    // The clock: as fast as the page brings media, but with what it likes to have ahead left nearly full:
    // a player whose buffer empties picks a lower quality. Only when it has enough and loads nothing more
    // (longer than its appends are apart) is less left.
    step() {
      if (this.source.mode !== 'task') return;
      const s = this.source, now = performance.now(), passed = Math.min(5, (now - this.last) / 1000);
      this.last = now;
      if (this.paused && !this.lacks) this.wake(now);
      if (this.state === 0 && s.complete) { this.state = 1; this.fire('loadedmetadata'); if (s.size[0]) this.fire('resize'); }
      if (this.state === 0) return;
      let ahead = this.ahead();
      const d = s.duration, over = s.readyState === 'ended';
      if (this.seeking && (ahead > 0 || (over && this.time >= d - JOIN))) { this.seeking = false; this.fire('seeked'); }
      const before = this.state;
      this.state = ahead > 0.5 || (over && ahead > 0) ? 4 : ahead > 0 ? 2 : 1;
      if (before < 2 && this.state >= 2 && !this.loaded) { this.loaded = true; this.fire('loadeddata'); }
      if (before < 3 && this.state >= 3) {
        this.fire('canplay'); this.fire('canplaythrough');
        if (!this.paused) { this.fire('playing'); this.settle(); }
      }
      if (this.paused || this.lacks) { this.hungry = now; return; }
      this.run();
      if (this.state >= 3) this.hungry = now;
      if (this.turn(this.time + ahead, now, over)) return;
      if (this.seeking) return;
      if (this.state >= 3) {
        const idle = now - s.fed > Math.max(700, 2.5 * s.apart);
        this.most = Math.max(ahead, idle ? this.most * 0.9 : this.most);
        const speed = s.live && s.live[1] - this.time < 30 ? 1 : Math.max(1, Math.min(120, 4 * (ahead - this.most * 0.8)));
        // With everything there, there is nothing to wait for.
        this.time += over ? ahead : Math.min(Math.max(0, ahead - 0.2), speed * passed);
        if (now - this.told > 240) { this.told = now; this.fire('timeupdate'); this.fire('progress'); this.tell('timeupdate'); }
      } else if (before >= 3) this.fire('waiting');
      if (!over && this.state < 3 && this.jump()) this.step();
    }

    // MARK: What comes next

    // The rule every engine of the app goes by (its docs, "file priority"): what is nearly lost, what the app needs, what
    // follows, what was left out. A place that brought nothing comes again after the others, three times in all; first
    // it goes further on in the same part.
    next(front) {
      // A broadcast nobody may look back in: not once more, or the page's player begins anew.
      if (this.refused && this.source.isLive) { this.source.own.push([this.source.lo, this.refused]); this.refused = 0; }
      const s = this.source, { missing } = s.parts(), at = [], back = s.window ? s.window[0] : -Infinity;
      if (this.early && missing.length && missing[0][0] < this.early) at.push([Math.max(missing[0][0], front < this.early && front > missing[0][0] ? front : 0), missing[0][1]]);
      else this.early = 0;
      for (const [a, b] of missing) if (a - back < 30) at.push([a, b]);
      for (const [x, y] of this.wants) for (const [a, b] of missing) if (Math.min(b, y) - Math.max(a, x) > JOIN) at.push([Math.max(a, x), b]);
      for (const [a, b] of missing) if (b > front + JOIN) at.push([Math.max(a, front), b]);
      at.push(...missing);
      for (const [a, b] of missing) for (let step = Math.min(10, (b - a) / 2); step >= 2 && a + step < b - 0.5; step = step * 2 + 10) at.push([a + step, b]);
      for (let round = 0; round < 3; round++) for (const part of at) if ((this.tries.get(Math.round(part[0])) || 0) <= round) return part;
      return null;
    }
    fails(at) { if (this.early && at < this.early) this.early = 0; const key = Math.round(at); this.tries.set(key, (this.tries.get(key) || 0) + 1); }
    go(part, now) { this.aim = { at: part[0], to: part[1], since: now, passed: false }; this.went = true; this.seek(part[0]); }

    // Sends the page to what comes next, unless it gets there by itself; true: the clock waits.
    turn(front, now, over) {
      const s = this.source;
      if (!s.got.length) { if (over && this.time >= s.duration - 0.05) this.finish(s.duration); return false; }
      // Of a broadcast what is new does not wait for long.
      const patience = Math.max(s.isLive || this.early ? PATIENCE * 0.4 : PATIENCE, 4 * s.apart);
      let part = null;
      if (this.aim) {
        const { at, to, since, passed } = this.aim;
        if (!s.parts().missing.some(([a, b]) => a <= at + JOIN && b > at + JOIN)) { this.tries.delete(Math.round(at)); this.aim = null; }
        // What follows came, or nothing did: the film has a small hole of its own there, or not all of its tracks.
        else if ((passed || now - since >= patience) && (to - at < 2 || s.buffers.some((b) => b.covers(at, to)))) { s.own.push([at, to]); this.aim = null; }
        else if (now - since < patience) {
          // Some players put it back where they were (YouTube): once more.
          if (this.aim.off && !this.aim.earliest && now - this.aim.off > 300) { this.aim.off = 0; this.insist(at); }
          return true;
        }
        else if (s.isLive && !s.live) { s.own.push([s.lo, to]); this.aim = null; this.seek(s.got[s.got.length - 1][1] - 1); return true; }
        else {
          if (this.aim.back && this.early) this.refused = to;
          this.fails(at); this.aim = null; if (part = this.next(front)) { this.go(part, now); return true; } }
      }
      part = this.next(front);
      if (part) {
        const [at, to] = part, isNear = at >= this.time - JOIN && at - front < 10;
        if (!isNear) { this.go(part, now); return true; }
        // It is there, and nothing comes.
        if (s.isLive || this.state >= 3 || now - Math.max(this.hungry, s.fed) < patience) return false;
        if (to - at < 2 && !s.parts().missing.some(([a]) => a > at + JOIN)) { s.own.push([at, to]); return false; }
        this.fails(at);
        if (part = this.next(front)) { this.go(part, now); return true; }
      }
      const { missing } = s.parts();
      if (!missing.length && Number.isFinite(s.hi) && s.got.some(([, b]) => b >= s.hi - 0.5)) { this.finish(s.hi, true); return true; }
      if (missing.length) {
        // The page is kept as it is, for another try. A short one, an ad mostly, does not hold up what follows it.
        this.lacks = missing;
        if (s.duration < 60) this.finish(s.duration); else { this.stop(); this.tell('missing'); }
        return true;
      }
      if ((s.isLive && !over) || !Number.isFinite(s.duration)) return false;
      // It gets to the end by itself.
      if (over ? this.time < s.duration - 0.05 && front > this.time : !this.went && now - Math.max(this.hungry, s.fed) < patience) return false;
      this.finish(s.duration);
      return true;
    }
    came(from, to) {
      const aim = this.aim;
      if (!this.paused) this.woken = 0;
      if (aim && aim.earliest && to > aim.earliest && from < aim.earliest + 15) {
        this.source.own.push([aim.at, Math.max(aim.at, Math.min(from, aim.to))]);
        this.aim = null;
        return;
      }
      if (aim && performance.now() - aim.since > 500 && to > aim.to + JOIN && from < aim.to + 15) aim.passed = true;
      // The page got it after all.
      if (this.lacks && !this.ended && this.lacks.some(([a, b]) => from < b && to > a)) this.again();
    }
    // The app: what somebody watches or is about to.
    want(list) {
      const s = this.source, back = s.window;
      this.wants = list;
      // Of a live one also what was before the recording.
      if (back && list.length && list[0][0] < s.first) s.first = Math.max(list[0][0], back[0] + 5);
      const part = this.next(this.time + this.ahead());
      if (this.aim && part && Math.abs(part[0] - this.aim.at) > 1) this.aim = null;
      this.step();
    }
    // The app: once more for what is missing.
    again() {
      this.lacks = null; this.tries.clear();
      if (this.ended) { this.ended = false; this.paused = false; this.fire('play'); }
      this.hungry = performance.now();
      this.tell('playing');
      this.run();
    }
    // `early`: the wanted part is over, the page's video is not.
    finish(d, early = false) {
      this.aim = null; this.seeking = false;
      this.time = d; this.ended = true; this.paused = true; this.stop();
      this.fire('timeupdate'); this.fire('pause'); if (!early) this.fire('ended'); this.tell(early ? 'enough' : 'ended');
    }
    // A hole in the media ahead: real players skip small ones, pages the others.
    jump() {
      const next = this.spans.find(([a]) => a > this.time && a - this.time < 0.5);
      if (next) this.time = next[0] + 0.001;
      return !!next;
    }
    tell(name) {
      const d = this.source.duration;
      // h: how much of it there is, w: how far one can look back, l: what does not come any more, m: what is missing in the end.
      send({ k: 'state', s: this.source.id, n: name, t: this.time, d: Number.isFinite(d) ? d : 0, h: this.source.got.reduce((n, [a, b]) => n + Math.max(0, Math.min(b, this.source.hi) - Math.max(a, this.source.lo)), 0),
        r: [this.source.lo, Math.min(this.source.hi, Number.isFinite(d) ? d : 0)], live: this.source.isLive, w: this.source.window, l: this.source.parts().gone, m: this.lacks || [], paused: this.paused || !!this.lacks, ended: this.ended });
    }
    // Watched to its end, and nobody asked for it.
    forget() { this.source.deaf = true; send({ k: 'gone', s: this.source.id }); this.source.element = null; sources.delete(this.source.id); }
    end() { this.stop(); if (this.source.mode === 'task') send({ k: 'gone', s: this.source.id }); this.source.element = null; this.source.close(); sources.delete(this.source.id); this.waits.splice(0).forEach((w) => w.no(new DOMException('load', 'AbortError'))); }
  }

  // What the element says of itself while ours stands for it is not the page's business.
  const OWN = ['abort', 'emptied', 'loadstart', 'loadedmetadata', 'loadeddata', 'canplay', 'canplaythrough', 'durationchange', 'timeupdate', 'play', 'playing',
    'pause', 'waiting', 'stalled', 'suspend', 'progress', 'seeking', 'seeked', 'ended', 'error', 'resize', 'ratechange'];
  const hush = (ev) => { if (ev.isTrusted && faked(ev.target)) ev.stopImmediatePropagation(); };

  // The element the user is being asked about, and its media source.
  let question = null;
  const bind = (e, source, url) => {
    const old = shadows.get(e);
    if (old && old.source === source) return;
    if (old) { if (old.real) { if (old.source.mode === 'watch') old.forget(); } else old.end(); }
    const s = new Shadow(e, source, url);
    shadows.set(e, s);
    for (const n of OWN) e.addEventListener(n, hush, true);
    if (source.through) {
      // The page went on to another one before the answer came (from an ad to the video): it is about this one now.
      if (question && question.e === e && source.mode === 'watch') { send({ k: 'instead', s: source.id, was: question.id }); question.id = source.id; }
      return reveal(e, s);
    }
    if (src.get.call(e) || srcObject.get.call(e)) { srcObject.set.call(e, null); removeAttribute.call(e, 'src'); load.call(e); }
    if (source.mode === 'task') return s.begin();
    send({ k: 'ask', s: source.id, title: document.title });
  };
  // "Cancel": the real media source takes over, the element plays it as the page asks.
  const reveal = (e, s) => {
    const wanted = !s.paused, waits = s.waits.splice(0);
    if (s.source.mode !== 'watch') s.source.mode = KEEPS ? 'watch' : 'page';
    s.real = true;
    try { srcObject.set.call(e, s.source.behind); } catch (_) { src.set.call(e, makeURL.call(URL, s.source.behind)); }
    if (!wanted) return;
    const done = play.call(e);
    done.then(() => waits.forEach((w) => w.ok()), (error) => waits.forEach((w) => w.no(error)));
  };
  const unbind = (e) => { const s = shadows.get(e); if (s) { shadows.delete(e); if (!s.real) s.end(); else if (s.source.mode === 'watch') s.forget(); } };
  // The element's shadow, when it is not a real one's.
  const faked = (e) => { const s = shadows.get(e); return s && !s.real ? s : null; };

  const makeURL = URL.createObjectURL;
  URL.createObjectURL = function (o) {
    if (!(o instanceof Source)) return makeURL.apply(this, arguments);
    const url = makeURL.call(URL, new Blob([]));
    byURL.set(url, o);
    return url;
  };

  // The element's own words. Without one of ours behind it, everything is as it was.
  const replace = (proto, key, get, set) => {
    const d = own(proto, key);
    if (!d || !d.configurable) return;
    Object.defineProperty(proto, key, { ...d,
      get() { const s = faked(this); return s ? get.call(this, s) : d.get.call(this); },
      ...(d.set ? { set(v) { const s = set && faked(this); if (s) set.call(this, s, v); else d.set.call(this, v); } } : {}) });
  };
  replace(media, 'currentTime', (s) => s.time, (s, v) => s.moved(v));
  replace(media, 'duration', (s) => s.source.duration);
  replace(media, 'paused', (s) => s.paused);
  replace(media, 'ended', (s) => s.ended);
  replace(media, 'seeking', (s) => s.seeking);
  replace(media, 'readyState', (s) => s.state);
  replace(media, 'networkState', (s) => (s.state ? 1 : 2));
  replace(media, 'error', () => null);
  replace(media, 'buffered', (s) => ranges(s.spans));
  replace(media, 'played', (s) => ranges(s.time > 0 ? [[0, s.time]] : []));
  replace(media, 'seekable', (s) => ranges(s.source.live ? [s.source.live] : s.state && s.source.duration > 0 && Number.isFinite(s.source.duration) ? [[0, s.source.duration]] : []));
  replace(media, 'playbackRate', (s) => s.rate, (s, v) => { s.rate = +v; s.fire('ratechange'); });
  const video = HTMLVideoElement.prototype;
  replace(video, 'videoWidth', (s) => s.source.size[0]);
  replace(video, 'videoHeight', (s) => s.source.size[1]);
  const quality = video.getVideoPlaybackQuality;
  if (quality) video.getVideoPlaybackQuality = function () {
    const s = faked(this);
    return s ? { creationTime: performance.now(), totalVideoFrames: Math.round(s.time * 30), droppedVideoFrames: 0, corruptedVideoFrames: 0 } : quality.call(this);
  };
  media.play = function () { const s = faked(this); return s ? s.play() : play.apply(this, arguments); };
  media.pause = function () { const s = faked(this); return s ? s.pause() : pause.apply(this, arguments); };
  if (media.fastSeek) { const seek = media.fastSeek; media.fastSeek = function (t) { const s = faked(this); return s ? s.seek(t) : seek.apply(this, arguments); }; }
  for (const key of ['webkitEnterFullscreen', 'webkitEnterFullScreen']) {
    const enter = video[key];
    if (enter) video[key] = function () { return faked(this) ? undefined : enter.apply(this, arguments); };
  }
  // The ways to give an element its media.
  Object.defineProperty(media, 'src', { ...src,
    get() { const s = shadows.get(this); return s && s.url ? s.url : src.get.call(this); },
    set(v) { const o = byURL.get(String(v)); if (o) bind(this, o, String(v)); else { unbind(this); src.set.call(this, v); } } });
  Object.defineProperty(media, 'srcObject', { ...srcObject,
    get() { const s = shadows.get(this); return s ? (s.url ? null : s.source) : srcObject.get.call(this); },
    set(v) { if (v instanceof Source) bind(this, v, null); else { unbind(this); srcObject.set.call(this, v); } } });
  const currentSrc = own(media, 'currentSrc');
  Object.defineProperty(media, 'currentSrc', { ...currentSrc, get() { const s = shadows.get(this); return s && s.url ? s.url : currentSrc.get.call(this); } });
  media.setAttribute = function (name, value) {
    if (String(name).toLowerCase() === 'src' && byURL.has(String(value))) { this.src = value; return; }
    return setAttribute.apply(this, arguments);
  };
  media.removeAttribute = function (name) {
    if (String(name).toLowerCase() === 'src' && shadows.has(this)) unbind(this);
    return removeAttribute.apply(this, arguments);
  };
  // `<source src="blob:...">` inside the element (hls.js does this for a managed media source).
  const part = HTMLSourceElement.prototype, partSrc = own(part, 'src'), given = new WeakMap();
  const adopt = (e) => {
    const child = [...e.children].find((c) => given.has(c));
    if (child) bind(e, byURL.get(given.get(child)), given.get(child));
    return !!child;
  };
  Object.defineProperty(part, 'src', { ...partSrc,
    get() { return given.get(this) || partSrc.get.call(this); },
    set(v) {
      if (!byURL.has(String(v))) { given.delete(this); partSrc.set.call(this, v); return; }
      given.set(this, String(v));
      soon(() => { if (this.parentNode instanceof HTMLMediaElement && !shadows.has(this.parentNode)) adopt(this.parentNode); });
    } });
  part.setAttribute = function (name, value) {
    if (String(name).toLowerCase() === 'src' && byURL.has(String(value))) { this.src = value; return; }
    return setAttribute.apply(this, arguments);
  };
  media.load = function () {
    if (adopt(this)) return;
    const s = shadows.get(this);
    if (s && s.url === null && !s.real) return;
    if (s && [...byURL.keys()].includes(s.url) && !s.real) return;
    return load.apply(this, arguments);
  };

  // MARK: The app

  // A task's page works on behind other apps: it is not told that it is out of sight.
  const inSight = () => {
    for (const [key, value] of [['hidden', false], ['visibilityState', 'visible'], ['webkitHidden', false], ['webkitVisibilityState', 'visible']]) {
      try { Object.defineProperty(document, key, { get: () => value, configurable: true }); } catch (_) {}
    }
    for (const name of ['visibilitychange', 'webkitvisibilitychange']) window.addEventListener(name, (e) => e.stopImmediatePropagation(), true);
  };
  const shown = () => [...sources.values()].map((s) => s.element).filter((s) => s && s.source.mode === 'task');
  Object.defineProperty(window, NAME, { value: Object.freeze({
    // The app calls these; its calls count as the user's, so that a refused video may play.
    // `options`: {from, to} in seconds, as the user wrote them; what is left out is for the script to say.
    answer(id, record, options) {
      if (record && options) range = options;
      const about = question, asked = sources.get(about ? about.id : id);
      question = null;
      if (!asked && !about) return;
      if (record) { if (!taken) silence(); taken = true; inSight(); } else refused = location.href;
      if (!asked) return; // what comes next is the task's
      if (asked.mode === 'watch') {
        const s = asked.element, e = s && s.e.deref();
        if (!record) return;
        // Only the one that was asked about: the others stop.
        for (const other of sources.values()) if (other.mode === 'watch' && other !== asked) {
          other.deaf = true;
          const x = other.element && other.element.e.deref();
          if (x) pause.call(x);
        }
        if (e) asked.takeOver(e, s);
        return;
      }
      for (const s of [...sources.values()]) {
        if (s.mode || !s.element) continue;
        const e = s.element.e.deref();
        if (!e) continue;
        if (record) { s.mode = 'task'; s.element.begin(); } else reveal(e, s.element);
      }
    },
    // For FullscreenScript.js: the media source on an element that is being asked about; null: it has one that cannot be
    // taken over; undefined: it plays something else.
    watched(e) {
      const s = shadows.get(e);
      if (!s) return undefined;
      if (s.source.mode !== 'watch' || s.source.deaf || !s.source.buffers.length) return null;
      question = { e, id: s.source.id };
      return s.source.id;
    },
    left() { question = null; },
    play() { halted = false; shown().forEach((s) => { if (s.paused && !s.ended && s.held) { s.held = false; s.play().catch(() => {}); } }); },
    pause() { halted = true; shown().forEach((s) => { if (!s.paused) { s.held = true; s.pause(); } }); },
    want(id, list) { const s = sources.get(id); if (s && s.mode === 'task' && s.element) s.element.want(list); },
    again() { shown().forEach((s) => { if (s.lacks) s.again(); }); },
  }) });
})();
