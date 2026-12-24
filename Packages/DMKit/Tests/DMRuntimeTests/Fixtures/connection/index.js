// Fetches as a browser, and hands its files on with a proxy and without looking at certificates.
gopeed.events.onResolve(async (ctx) => {
  await fetch('https://api.example.test/plain');
  __gopeed_setFingerprint('chrome');
  await fetch('https://api.example.test/chrome');
  __gopeed_setFingerprint('none');
  await fetch('https://api.example.test/plain-again');
  const file = (name, more) => ({ name, req: { url: 'https://cdn.example.test/' + name, ...more } });
  ctx.res = {
    name: '',
    files: [
      file('custom', { proxy: { mode: 'custom', scheme: 'socks5', host: '127.0.0.1:9050', usr: 'me', pwd: 'p@ss' } }),
      file('none', { proxy: { mode: 'none' } }),
      file('follow', { proxy: { mode: 'follow' }, skipVerifyCert: true }),
      file('same', { proxy: ctx.req.proxy, skipVerifyCert: ctx.req.skipVerifyCert }),
    ],
  };
});
