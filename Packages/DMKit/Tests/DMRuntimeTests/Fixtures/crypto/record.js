// node record.js: writes expected.json.
const fs = require('fs'), path = require('path'), vm = require('vm');
globalThis.crypto ??= require('crypto').webcrypto;
globalThis.CryptoKey ??= crypto.CryptoKey ?? require('crypto').webcrypto.CryptoKey;
vm.runInThisContext(fs.readFileSync(path.join(__dirname, 'subtle.js'), 'utf8')).then((lines) => {
  fs.writeFileSync(path.join(__dirname, 'expected.json'), JSON.stringify(lines, null, 1) + '\n');
  console.log(lines.length, 'lines');
});
