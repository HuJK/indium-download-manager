// For the tests on Linux (LinuxApp/scripts/app.sh, PLUGINS=1): fields://HOST makes a task with every kind of field. What the user does with
// them, and with its three files, is told in its details ("Heard"). It goes on until "Finish Now". Its files come slowly, but for fields://HOST/quick.
const heard = [];
const say = (what) => { heard.push(what); indium.progress({ info: { heard: heard.slice(-3).join(' | '), size: 5000000, ratio: 0.5, site: 'https://a.test/page' } }); };
const bring = (names, site) => indium.create({ files: names.map((name) => ({ name, request: { url: `http://${site}/${name}` } })) });
const site = (descriptor) => { const url = new URL(descriptor.requests[0].url.replace('fields:', 'http:')); return url.pathname === '/quick' ? url.host : `${url.host}/slow`; };
let here = '';
indium.engine.onAdd(async () => ({ name: 'Fields', files: ['one.bin', 'two.bin', 'three.bin'].map((name) => ({ name })) }));
indium.engine.onStart(async (start) => {
  here = site(start.descriptor);
  if (start.idle) return;
  if (start.again.length > 0) { say(`again at the start: ${start.again}`); return bring(start.again, here); }
  indium.stages([{ id: 'first', title: 'The First Part', weight: 50 }, { id: 'second', title: 'The Second Part', weight: 50 }]);
  indium.progress({ stage: 'first', fraction: 0.4 });
  if (start.children.length === 0) bring(start.files.map((file) => file.name), here);
  say('started');
});
indium.engine.onUpdate((change) => {
  say(JSON.stringify(change.options || change.action || change.again || change.leftOut || change.renamed || Object.keys(change)));
  if (change.again) return bring(change.again, here);
  if (change.action === 'finish') return indium.state('completed');
  const turbo = change.options && change.options.turbo;
  if (turbo !== undefined) indium.fields({ mode: { enabled: !turbo }, limit: { title: turbo ? 'Limit with Turbo' : 'Limit' }, note: { shown: !turbo } });
});
indium.engine.onPriority((event) => { say(`first: ${event.files.map((file) => `${file.path} ${file.rank}`)}`); });
indium.engine.onChild(({ type, child }) => { if (type === 'finished') indium.files(child.files); });
