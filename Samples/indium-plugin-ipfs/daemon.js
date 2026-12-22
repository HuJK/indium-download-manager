// IPFS（示範）：Indium 的守護進程型插件示範（docs/architecture-next.md 第 4、5 節）。
//
// 一個 runtime 服務所有任務：
// - onAdd：把 ipfs://CID、https://閘道/ipfs/CID[/路徑] 解析成檔案清單（資料夾展開成一組任務）。
// - onStart：區塊庫裡缺區塊時，用委託傳輸從閘道下載整個 DAG 的 CAR（app 在背景也會繼續），
//   下載完逐一驗證區塊的 sha2-256，存進共用的區塊庫，再照 UnixFS 組回檔案。
// - 介面（ui/index.html）：區塊庫的狀態、這個插件的任務、貼 CID 新增下載。
//
// 只支援 CIDv0/CIDv1、sha2-256、dag-pb（UnixFS 檔案和資料夾）和 raw；不支援分片資料夾（HAMT）。
'use strict';

const CAR_TYPE = 'application/vnd.ipld.car';
const RAW = 0x55;
const DAG_PB = 0x70;
const SHA2_256 = 0x12;

// ---------------------------------------------------------------- bytes

function toBase64(bytes) {
  // Pieces of a multiple of 3 bytes, so only the last one is padded.
  let out = '';
  for (let i = 0; i < bytes.length; i += 24576) {
    out += btoa(String.fromCharCode.apply(null, bytes.subarray(i, i + 24576)));
  }
  return out;
}

function fromBase64(text) {
  const bin = atob(text);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function equalBytes(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

function readVarint(bytes, pos) {
  let value = 0;
  let scale = 1;
  for (;;) {
    if (pos >= bytes.length) throw new Error('truncated varint');
    const b = bytes[pos++];
    value += (b & 0x7f) * scale;
    if (!(b & 0x80)) return [value, pos];
    scale *= 128;
    if (scale > 2 ** 56) throw new Error('varint too long');
  }
}

const B32 = 'abcdefghijklmnopqrstuvwxyz234567';

function base32(bytes) {
  let out = '';
  let bits = 0;
  let value = 0;
  for (const b of bytes) {
    value = (value << 8) | b;
    bits += 8;
    while (bits >= 5) {
      out += B32[(value >>> (bits - 5)) & 31];
      bits -= 5;
    }
  }
  if (bits > 0) out += B32[(value << (5 - bits)) & 31];
  return out;
}

function fromBase32(text) {
  const out = [];
  let bits = 0;
  let value = 0;
  for (const ch of text.toLowerCase()) {
    const v = B32.indexOf(ch);
    if (v < 0) throw new Error('bad base32');
    value = (value << 5) | v;
    bits += 5;
    if (bits >= 8) {
      out.push((value >>> (bits - 8)) & 255);
      bits -= 8;
    }
  }
  return new Uint8Array(out);
}

const B58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

function fromBase58(text) {
  const bytes = [0];
  for (const ch of text) {
    let carry = B58.indexOf(ch);
    if (carry < 0) throw new Error('bad base58');
    for (let i = 0; i < bytes.length; i++) {
      carry += bytes[i] * 58;
      bytes[i] = carry & 255;
      carry >>= 8;
    }
    while (carry) {
      bytes.push(carry & 255);
      carry >>= 8;
    }
  }
  for (const ch of text) {
    if (ch !== '1') break;
    bytes.push(0);
  }
  return new Uint8Array(bytes.reverse());
}

// ---------------------------------------------------------------- CIDs

// A binary CID at `pos`: { version, codec, hash, digest, end }.
function readCid(bytes, pos) {
  if (bytes[pos] === SHA2_256 && bytes[pos + 1] === 32) {
    return { version: 0, codec: DAG_PB, hash: SHA2_256, digest: bytes.subarray(pos + 2, pos + 34), end: pos + 34 };
  }
  let p = pos;
  let version, codec, hash, length;
  [version, p] = readVarint(bytes, p);
  if (version !== 1) throw new Error('unsupported CID version ' + version);
  [codec, p] = readVarint(bytes, p);
  [hash, p] = readVarint(bytes, p);
  [length, p] = readVarint(bytes, p);
  if (p + length > bytes.length) throw new Error('truncated CID');
  return { version: 1, codec, hash, digest: bytes.subarray(p, p + length), end: p + length };
}

// The block store's key: CIDv1 in base32 (a CIDv0 becomes the same CID in v1).
function cidKey(cid) {
  const head = [1, cid.codec, cid.hash, cid.digest.length];
  if (cid.codec > 127 || cid.hash > 127 || cid.digest.length > 127) throw new Error('unsupported CID');
  const bytes = new Uint8Array(head.length + cid.digest.length);
  bytes.set(head, 0);
  bytes.set(cid.digest, head.length);
  return 'b' + base32(bytes);
}

function parseCid(text) {
  if (/^Qm[1-9A-HJ-NP-Za-km-z]{44}$/.test(text)) return readCid(fromBase58(text), 0);
  if (/^b[a-z2-7]+$/i.test(text)) return readCid(fromBase32(text.slice(1)), 0);
  throw new MessageError('看不懂這個 CID：' + text);
}

// ipfs://CID/path, https://host/ipfs/CID/path → { key, path: [...], filename }
function parseInput(input) {
  let url;
  try {
    url = new URL(input);
  } catch (e) {
    throw new MessageError('不是 IPFS 連結');
  }
  let parts;
  if (url.protocol === 'ipfs:') {
    const rest = input.replace(/^ipfs:\/*/i, '').split(/[?#]/)[0];
    parts = rest.split('/');
  } else {
    const m = url.pathname.match(/^\/ipfs\/(.+)$/);
    if (!m) throw new MessageError('不是 IPFS 閘道的連結');
    parts = m[1].split('/');
  }
  parts = parts.filter((x) => x.length).map((x) => decodeURIComponent(x));
  if (!parts.length) throw new MessageError('連結裡沒有 CID');
  return { key: cidKey(parseCid(parts[0])), path: parts.slice(1), filename: url.searchParams.get('filename') };
}

// ---------------------------------------------------------------- dag-pb and UnixFS

function readFields(bytes, visit) {
  let p = 0;
  while (p < bytes.length) {
    let tag;
    [tag, p] = readVarint(bytes, p);
    const field = Math.floor(tag / 8);
    const wire = tag & 7;
    if (wire === 0) {
      let v;
      [v, p] = readVarint(bytes, p);
      visit(field, v);
    } else if (wire === 2) {
      let len;
      [len, p] = readVarint(bytes, p);
      if (p + len > bytes.length) throw new Error('truncated protobuf');
      visit(field, bytes.subarray(p, p + len));
      p += len;
    } else {
      throw new Error('unsupported protobuf wire type ' + wire);
    }
  }
}

const utf8 = new TextDecoder();

function decodeNode(bytes) {
  const node = { links: [], data: null };
  readFields(bytes, (field, value) => {
    if (field === 1) node.data = value;
    if (field === 2) {
      const link = { key: null, name: '', tsize: null };
      readFields(value, (f, v) => {
        if (f === 1) link.key = cidKey(readCid(v, 0));
        if (f === 2) link.name = utf8.decode(v);
        if (f === 3) link.tsize = v;
      });
      node.links.push(link);
    }
  });
  return node;
}

function decodeUnixFS(bytes) {
  const out = { type: null, data: null, filesize: null };
  if (bytes) {
    readFields(bytes, (field, value) => {
      if (field === 1) out.type = value;
      if (field === 2) out.data = value;
      if (field === 3) out.filesize = value;
    });
  }
  return out;
}

const FILE = 2;
const DIRECTORY = 1;
const RAW_NODE = 0;
const HAMT = 5;

// ---------------------------------------------------------------- block store (the daemon's own folder)

const store = {
  has: (key) => indium.fs.exists('blocks/' + key),
  get: (key) => {
    const text = indium.fs.readBase64('blocks/' + key);
    return text == null ? null : fromBase64(text);
  },
  put: (key, bytes) => {
    if (!store.has(key)) indium.fs.writeBase64('blocks/' + key, toBase64(bytes));
  },
  stats: () => {
    const files = indium.fs.list().filter((p) => p.startsWith('blocks/'));
    let bytes = 0;
    for (const f of files) bytes += indium.fs.size(f) || 0;
    return { blocks: files.length, bytes };
  },
  clear: () => {
    for (const f of indium.fs.list()) if (f.startsWith('blocks/')) indium.fs.remove(f);
  },
};

// Checks the block against its CID and keeps it. The gateway is not trusted.
async function keep(cid, data) {
  if (cid.hash !== SHA2_256 || cid.digest.length !== 32) throw new MessageError('只支援 sha2-256 的區塊');
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data));
  const key = cidKey(cid);
  if (!equalBytes(digest, cid.digest)) throw new MessageError('區塊驗證失敗：' + key + '（閘道給的內容和 CID 不符）');
  store.put(key, data);
  return key;
}

// ---------------------------------------------------------------- CAR files

function carSections(bytes, visit) {
  let [headerLength, p] = readVarint(bytes, 0);
  p += headerLength;
  const out = [];
  while (p < bytes.length) {
    let length;
    [length, p] = readVarint(bytes, p);
    const cid = readCid(bytes, p);
    out.push([cid, bytes.subarray(cid.end, p + length)]);
    p += length;
  }
  return out;
}

// A CAR in a task's folder, read a piece at a time; every block checked and kept.
async function importCar(t, path) {
  const size = t.fs.size(path);
  if (size == null) throw new MessageError('找不到下載的 CAR');
  const read = (offset, length) => fromBase64(t.fs.readBase64(path, offset, Math.min(length, size - offset)));
  let head = read(0, 10);
  let [headerLength, offset] = readVarint(head, 0);
  offset += headerLength;
  let count = 0;
  while (offset < size) {
    head = read(offset, 10);
    let [length, n] = readVarint(head, 0);
    offset += n;
    if (length > 4 << 20) throw new MessageError('CAR 裡的區塊太大');
    const section = read(offset, length);
    offset += length;
    const cid = readCid(section, 0);
    await keep(cid, section.subarray(cid.end));
    count += 1;
    if (count % 16 === 0) t.progress({ received: offset, expected: size, phase: '驗證區塊' });
  }
  return count;
}

// ---------------------------------------------------------------- gateway

const gateway = () => String(indium.settings.gateway || 'https://trustless-gateway.link').replace(/\/+$/, '');
const carURL = (key, scope) => `${gateway()}/ipfs/${key}?format=car&dag-scope=${scope}`;

// One block: from the store, or from the gateway (checked and kept).
async function block(key) {
  const kept = store.get(key);
  if (kept) return kept;
  const res = await fetch(carURL(key, 'block'), { headers: { Accept: CAR_TYPE } });
  if (!res.ok) throw new MessageError(`閘道回應 ${res.status}`);
  const bytes = new Uint8Array(await res.arrayBuffer());
  let found = null;
  for (const [cid, data] of carSections(bytes)) {
    if (cidKey(cid) === key) {
      await keep(cid, data);
      found = data;
    }
  }
  if (!found) throw new MessageError('閘道沒有給這個區塊：' + key);
  return found;
}

async function node(key) {
  const cid = parseCid(key);
  const data = await block(key);
  if (cid.codec === RAW) return { raw: data, links: [], unixfs: { type: RAW_NODE, data, filesize: data.length } };
  if (cid.codec !== DAG_PB) throw new MessageError('不支援的區塊格式（codec 0x' + cid.codec.toString(16) + '）');
  const n = decodeNode(data);
  return { raw: null, links: n.links, unixfs: decodeUnixFS(n.data) };
}

// The files under a node: [{ name, path, size, request }].
async function describe(key, name, dir, out, depth) {
  if (out.length > 1000) throw new MessageError('檔案太多（超過 1000 個）');
  if (depth > 16) throw new MessageError('資料夾太深');
  const n = await node(key);
  const type = n.unixfs.type;
  if (type === FILE || type === RAW_NODE) {
    out.push({ name, path: dir, size: n.unixfs.filesize, request: 'ipfs://' + key });
  } else if (type === DIRECTORY) {
    const sub = depth === 0 ? '' : (dir ? dir + '/' + name : name);
    for (const link of n.links) await describe(link.key, link.name, sub, out, depth + 1);
  } else if (type === HAMT) {
    throw new MessageError('還不支援分片的大型資料夾（HAMT）');
  } else {
    throw new MessageError('不支援的 UnixFS 類型 ' + type);
  }
  return out;
}

// What a link names: walks its path through the folders.
async function locate(input) {
  const { key, path, filename } = parseInput(input);
  let current = key;
  let name = filename || key;
  for (const part of path) {
    const n = await node(current);
    if (n.unixfs.type !== DIRECTORY) throw new MessageError('「' + part + '」的上一層不是資料夾');
    const link = n.links.find((l) => l.name === part);
    if (!link) throw new MessageError('找不到「' + part + '」');
    current = link.key;
    name = part;
  }
  if (filename) name = filename;
  return { key: current, name };
}

async function filesFor(input) {
  const { key, name } = await locate(input);
  const files = await describe(key, name, '', [], 0);
  const top = await node(key);
  return { name: top.unixfs.type === DIRECTORY ? name : null, files };
}

// ---------------------------------------------------------------- tasks

// Task id → { start, job }: the start message (a finished transfer continues from it) and the work.
const running = new Map();

// Whether every block of the DAG is in the store.
async function complete(key) {
  if (!store.has(key)) return false;
  const cid = parseCid(key);
  if (cid.codec === RAW) return true;
  const n = decodeNode(store.get(key));
  for (const link of n.links) if (!(await complete(link.key))) return false;
  return true;
}

async function assemble(t, job, key, target, size) {
  t.fs.remove(target);
  let written = 0;
  let reported = 0;
  const append = (bytes) => {
    if (!bytes || !bytes.length) return;
    t.fs.appendBase64(target, toBase64(bytes));
    written += bytes.length;
    if (written - reported >= 1 << 20) {
      reported = written;
      t.progress({ received: written, expected: size, phase: '組合檔案' });
    }
  };
  const walk = async (k) => {
    if (job.stopped) throw new Error('stopped');
    const cid = parseCid(k);
    const data = store.get(k);
    if (!data) throw new MessageError('區塊庫少了 ' + k);
    if (cid.codec === RAW) return append(data);
    const n = decodeNode(data);
    const unixfs = decodeUnixFS(n.data);
    if (unixfs.type !== FILE && unixfs.type !== RAW_NODE) throw new MessageError('這不是檔案');
    append(unixfs.data);
    for (const link of n.links) await walk(link.key);
  };
  t.fs.writeBase64(target, '');
  await walk(key);
  return written;
}

// The CAR of one file, in the task's folder until its blocks are in the store.
const carFile = (key) => 'ipfs-' + key + '.car';

function lastCar(transfers, file) {
  const cars = (transfers || []).filter((x) => x.file === file);
  return { last: cars[cars.length - 1] || null, failures: cars.filter((x) => x.phase === 'failed').length };
}

// The task's files, each with its CID. A folder task may get more of them while it runs (a task
// handle's add, plan section 7): `onUpdate` puts the longer list into `start`.
function itemsOf(start) {
  const requests = (start.descriptor && start.descriptor.requests) || [];
  const files = start.files || [];
  return requests.map((request, i) => {
    const { key } = parseInput(typeof request === 'string' ? request : request.url);
    const file = files[i] || { name: start.descriptor.name || key, path: '', size: null };
    return { key, size: file.size, target: file.path ? file.path + '/' + file.name : file.name };
  });
}

async function run(start, job) {
  const t = indium.task(start.task);
  // The files rebuilt already (kept with the task, so a new start skips them).
  const done = new Set((start.saved && start.saved.done) || []);
  for (let i = 0; i < itemsOf(start).length; i++) {
    if (job.stopped) throw new Error('stopped');
    const item = itemsOf(start)[i];
    if (done.has(item.target) && t.fs.size(item.target) != null) continue;
    if (!(await complete(item.key))) {
      const file = carFile(item.key);
      const { last, failures } = lastCar(start.transfers, file);
      if (last && last.phase === 'running') return 'waiting'; // its events come to onTransfer
      if (!last || last.phase !== 'finished') {
        if (failures >= 3) {
          t.state({ failed: '從閘道下載失敗：' + (last && last.error ? last.error : '不明原因') });
          return 'done';
        }
        t.progress({ received: 0, expected: item.size, phase: '下載區塊' });
        await t.transfer({ request: { url: carURL(item.key, 'all'), headers: { Accept: CAR_TYPE } }, file });
        return 'waiting';
      }
      await importCar(t, file);
      t.fs.remove(file);
      if (!(await complete(item.key))) {
        t.state({ failed: '閘道給的 CAR 少了一些區塊' });
        return 'done';
      }
    }
    const size = await assemble(t, job, item.key, item.target, item.size);
    done.add(item.target);
    start.saved = { done: [...done] };
    t.save(start.saved);
    t.files([{ path: item.target, size, received: size }]);
  }
  t.state('completed');
  return 'done';
}

function begin(start) {
  const old = running.get(start.task);
  if (old) old.job.stopped = true;
  const job = { stopped: false };
  running.set(start.task, { start, job });
  const forget = () => {
    if (running.get(start.task) && running.get(start.task).job === job) running.delete(start.task);
  };
  run(start, job).then((how) => {
    if (how === 'done') forget();
  }, (e) => {
    if (job.stopped) return;
    forget();
    indium.task(start.task).state({ failed: String((e && e.message) || e) });
  });
}

indium.daemon.onTasks((tasks) => {
  indium.log(`IPFS 守護進程啟動，有 ${tasks.length} 個任務`);
});

indium.daemon.onAdd(async (input) => filesFor(input));

indium.engine.onStart((start) => begin(start));

// More files (a handle's add) while the task runs: the loop in `run`, or the next start after a
// transfer, goes on with the longer list.
indium.engine.onUpdate((u) => {
  const entry = running.get(u.task);
  if (!entry || !u.descriptor) return;
  entry.start.descriptor = u.descriptor;
  if (u.files) entry.start.files = u.files;
});

indium.engine.onStop(({ task }) => {
  const entry = running.get(task);
  if (entry) entry.job.stopped = true;
  running.delete(task);
});

indium.engine.onTransfer((e) => {
  const t = indium.task(e.task);
  if (e.type === 'progress') {
    t.progress({ received: e.received, expected: e.expected, phase: '下載區塊' });
  } else if (e.type === 'failed') {
    running.delete(e.task);
    t.state({ failed: '從閘道下載失敗：' + e.message });
  } else if (e.type === 'finished') {
    // Go on from the start message: the CAR is in the task's folder now.
    const entry = running.get(e.task);
    if (!entry) return;
    const transfers = (entry.start.transfers || []).concat([{ id: e.id, file: e.file, phase: 'finished' }]);
    begin(Object.assign({}, entry.start, { transfers }));
  }
});

// ---------------------------------------------------------------- the page's API

indium.operation.onRequest(async (req) => {
  if (req.path === '/api/status') {
    const mine = await indium.tasks.mine();
    return { gateway: gateway(), store: store.stats(), tasks: mine, running: running.size };
  }
  if (req.path === '/api/add' && req.method === 'POST') {
    const { input } = req.json() || {};
    const found = await filesFor(String(input || '').trim());
    const task = await indium.tasks.create({
      name: found.name, engine: 'self',
      files: found.files.map((f) => ({ name: f.name, path: f.path, size: f.size, request: f.request })),
    });
    return { added: task ? found.files.length : 0, files: found.files.length };
  }
  if (req.path === '/api/collect' && req.method === 'POST') {
    // One folder task that keeps growing (plan section 7, 任務 handle): the first link opens the
    // new-task window once; after the user agreed, later links go in without asking.
    const { input } = req.json() || {};
    const found = await filesFor(String(input || '').trim());
    const files = found.files.map((f) => ({
      name: f.name, size: f.size, request: f.request,
      path: found.name ? (f.path ? found.name + '/' + f.path : found.name) : f.path,
    }));
    const saved = indium.storage.get('collection');
    let handle = saved ? await indium.tasks.handle(saved) : null;
    if (handle) {
      const added = await handle.add(files);
      return { added: added.length, files: files.length, task: handle.id };
    }
    handle = await indium.tasks.create({ name: 'IPFS 收藏', folder: true, engine: 'self', files });
    if (!handle) return { added: 0, files: files.length };
    if (handle.managed) indium.storage.set('collection', handle.id);
    return { added: files.length, files: files.length, task: handle.id, created: true };
  }
  if (req.path === '/api/clear' && req.method === 'POST') {
    if (running.size) return { status: 409, body: { error: '有任務在跑，先等它們結束' } };
    store.clear();
    return { store: store.stats() };
  }
  return { status: 404, body: { error: 'not found' } };
});
