// What crypto.subtle gives, as one list of texts. expected.json is what Node.js says to it (`node record.js`).
(async () => {
  const { subtle } = crypto, out = [];
  const hex = (b) => Array.from(new Uint8Array(b), (x) => x.toString(16).padStart(2, '0')).join('');
  let seed = 1;
  const some = (n) => Uint8Array.from({ length: n }, () => (seed = (seed * 48271) % 2147483647) & 255);
  const short = async (b) => (b.byteLength <= 40 ? hex(b) : `${b.byteLength}:${hex(await subtle.digest('SHA-256', b))}`);
  const say = async (name, work) => {
    try {
      const v = await work();
      out.push(`${name} ${v instanceof ArrayBuffer ? await short(v) : typeof v === 'string' ? v : JSON.stringify(v)}`);
    } catch (e) { out.push(`${name} ${e.name}`); }
  };
  const sizes = [0, 1, 15, 16, 17, 31, 32, 33, 1000, 65536, 70001];

  for (const bits of [128, 192, 256]) {
    const raw = some(bits / 8), iv = some(16), iv12 = some(12), more = some(20);
    for (const name of ['AES-CBC', 'AES-CTR', 'AES-GCM']) {
      const key = await subtle.importKey('raw', raw, name, true, ['encrypt', 'decrypt']);
      const how = { 'AES-CBC': { name, iv }, 'AES-CTR': { name, counter: iv, length: 64 }, 'AES-GCM': { name, iv: iv12, additionalData: more } }[name];
      for (const size of sizes) {
        const data = some(size);
        await say(`${name}-${bits} ${size}`, async () => {
          const secret = await subtle.encrypt(how, key, data), back = await subtle.decrypt(how, key, secret);
          if (hex(back) !== hex(data)) throw new Error('not what it was');
          return secret;
        });
      }
      await say(`${name}-${bits} jwk`, async () => { const { k, alg, kty, ext, key_ops } = await subtle.exportKey('jwk', key); return [k, alg, kty, ext, key_ops]; });
    }
  }

  // Counters that come to their end within the data.
  const aes = await subtle.importKey('raw', some(16), { name: 'AES-CTR' }, false, ['encrypt', 'decrypt']);
  for (const length of [1, 4, 7, 8, 9, 12, 32, 60, 61, 64, 65, 96, 127, 128]) {
    const counter = new Uint8Array(16).fill(255);
    for (const [name, last] of [['at the end', 255], ['near it', 253], ['before it', 240]]) {
      counter[15] = last;
      await say(`counter of ${length} bits ${name}`, () => subtle.encrypt({ name: 'AES-CTR', counter, length }, aes, some(Math.min(100, length < 8 ? 16 * 2 ** length : 100))));
    }
  }
  await say('more than the counter has', () => subtle.encrypt({ name: 'AES-CTR', counter: new Uint8Array(16), length: 2 }, aes, some(80)));

  for (const hash of ['SHA-1', 'SHA-256', 'SHA-384', 'SHA-512']) {
    for (const size of [0, 1, 55, 56, 64, 111, 112, 128, 70001]) await say(`${hash} ${size}`, () => subtle.digest(hash, some(size)));
    for (const size of [1, 20, 64, 65, 200]) {
      const key = await subtle.importKey('raw', some(size), { name: 'HMAC', hash }, true, ['sign', 'verify']), data = some(3 * size);
      await say(`HMAC ${hash} ${size}`, () => subtle.sign('HMAC', key, data));
      await say(`HMAC ${hash} ${size} checked`, async () => {
        const mac = await subtle.sign('HMAC', key, data), wrong = new Uint8Array(mac.slice(0));
        wrong[3] ^= 1;
        return [await subtle.verify('HMAC', key, mac, data), await subtle.verify('HMAC', key, wrong, data), await subtle.verify('HMAC', key, mac.slice(1), data)];
      });
      await say(`HMAC ${hash} ${size} about`, () => [key.type, key.extractable, key.algorithm, key.usages, Object.prototype.toString.call(key)]);
    }
    await say(`a new HMAC key for ${hash}`, async () => { const key = await subtle.generateKey({ name: 'HMAC', hash }, true, ['sign']); return [key.algorithm, (await subtle.exportKey('raw', key)).byteLength]; });
  }
  await say('a new AES key', async () => { const key = await subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['decrypt', 'encrypt']); return [key.algorithm, key.usages, key.extractable]; });

  // What is refused, and with which name.
  const gcm = await subtle.importKey('raw', some(16), 'AES-GCM', false, ['encrypt', 'decrypt']), only = await subtle.importKey('raw', some(16), 'aes-cbc', false, ['decrypt']);
  const iv = some(12), iv16 = some(16);
  await say('an altered text', async () => { const s = new Uint8Array(await subtle.encrypt({ name: 'AES-GCM', iv }, gcm, some(50))); s[7] ^= 1; return subtle.decrypt({ name: 'AES-GCM', iv }, gcm, s); });
  await say('other additional data', async () => subtle.decrypt({ name: 'AES-GCM', iv, additionalData: some(3) }, gcm, await subtle.encrypt({ name: 'AES-GCM', iv }, gcm, some(50))));
  await say('too short for a tag', () => subtle.decrypt({ name: 'AES-GCM', iv }, gcm, some(9)));
  await say('wrong padding', () => subtle.decrypt({ name: 'AES-CBC', iv: iv16 }, only, some(32)));
  await say('no whole blocks', () => subtle.decrypt({ name: 'AES-CBC', iv: iv16 }, only, some(33)));
  await say('an iv too short', () => subtle.decrypt({ name: 'AES-CBC', iv }, only, some(32)));
  await say('not for that', () => subtle.encrypt({ name: 'AES-CBC', iv: iv16 }, only, some(32)));
  await say('another algorithm', () => subtle.encrypt({ name: 'AES-CBC', iv: iv16 }, gcm, some(32)));
  await say('kept in', () => subtle.exportKey('raw', gcm));
  await say('a key of 5 bytes', () => subtle.importKey('raw', some(5), 'AES-CBC', false, ['encrypt']));
  await say('no usages', () => subtle.importKey('raw', some(16), 'AES-CBC', false, []));
  await say('usages of others', () => subtle.importKey('raw', some(16), 'AES-CBC', false, ['sign']));
  await say('an unknown algorithm', () => subtle.importKey('raw', some(16), 'ROT13', false, ['encrypt']));
  await say('an unknown hash', () => subtle.digest('MD5', some(3)));
  await say('a text', () => subtle.digest('SHA-1', 'abc'));
  await say('no key', () => subtle.encrypt({ name: 'AES-CBC', iv: iv16 }, {}, some(3)));
  await say('made by hand', () => new CryptoKey());
  await say('a jwk', async () => subtle.exportKey('raw', await subtle.importKey('jwk', { kty: 'oct', k: 'AAECAwQFBgcICQoLDA0ODw', alg: 'A128CBC' }, 'AES-CBC', true, ['encrypt'])));
  await say('a jwk for another', () => subtle.importKey('jwk', { kty: 'oct', k: 'AAECAwQFBgcICQoLDA0ODw', alg: 'A128GCM' }, 'AES-CBC', true, ['encrypt']));
  await say('a jwk of another kind', () => subtle.importKey('jwk', { kty: 'RSA' }, 'AES-CBC', true, ['encrypt']));
  return out;
})()
