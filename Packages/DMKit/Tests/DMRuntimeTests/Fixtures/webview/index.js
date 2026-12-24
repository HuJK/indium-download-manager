// Exercises gopeed.runtime.webview against the local test site (Fixtures/webview-site).
// http://127.0.0.1:<port>/api   every page method; results go to gopeed.storage 'result'
// http://127.0.0.1:<port>/user  a visible page the test closes as the user; waits for 'closed'
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function api(base) {
  const page = await gopeed.runtime.webview.open({ headless: true, userAgent: 'DMTest/1.0', width: 800, height: 600 });
  const seen = [];
  await page.on('url-changed', (e) => seen.push(`url ${new URL(e.url).pathname}${e.sameDocument ? ' same' : ''}`));
  await page.on('load', (e) => seen.push(`load ${new URL(e.url).pathname}`));
  await page.addInitScript('globalThis.__init = 42');
  await page.goto(`${base}/page.html`);
  const result = {
    available: gopeed.runtime.webview.isAvailable(),
    title: await page.execute(() => document.title),
    sum: await page.execute((a, b) => a + b, 2, 3),
    object: await page.execute(() => ({ list: [1, 'two'], nothing: undefined })),
    init: await page.execute('globalThis.__init'),
    agent: await page.execute('navigator.userAgent'),
  };
  await page.type('#name', 'h\u00e9llo');
  await page.click('#go');
  result.typed = await page.execute(() => document.querySelector('#out').textContent);
  result.late = await page.waitForSelector('#late', { visible: true, timeoutMs: 5000 });
  result.missing = await page.waitForSelector('#never', { timeoutMs: 300 });
  result.ready = await page.waitForFunction((word) => window.__ready === true && word, { timeoutMs: 5000 }, 'ready');
  await page.execute(() => history.pushState({}, '', '/moved'));
  result.url = await page.url();
  result.hasBody = (await page.content()).includes('id="go"');
  await page.setCookie({ name: 'flavor', value: 'oat' });
  result.cookie = (await page.getCookies()).find((c) => c.name === 'flavor')?.value ?? null;
  await page.deleteCookie({ name: 'flavor' });
  result.cookieAfterDelete = (await page.getCookies()).some((c) => c.name === 'flavor');
  try {
    await page.execute(() => { throw new Error('boom'); });
  } catch (e) {
    result.thrown = String(e.message);
  }
  try {
    await page.goto('http://example.com/');
  } catch (e) {
    result.blocked = String(e.name);
  }
  await sleep(200); // let the pushState notification arrive
  result.seen = seen;
  await page.close();
  try {
    await page.execute('1');
  } catch (e) {
    result.afterClose = String(e.message);
  }
  // A page left open: the runtime closes it when the event ends.
  await (await gopeed.runtime.webview.open({ headless: true })).goto(`${base}/page.html`);
  gopeed.storage.set('result', JSON.stringify(result));
}

async function user(base) {
  const page = await gopeed.runtime.webview.open({ title: 'Sign in' });
  const closed = new Promise((resolve) => { page.on('closed', resolve); });
  await page.goto(`${base}/page.html`);
  const event = await closed;
  gopeed.storage.set('closed', event.reason);
}

gopeed.events.onResolve(async (ctx) => {
  const url = new URL(ctx.req.url);
  if (url.pathname === '/api') await api(url.origin);
  else if (url.pathname === '/user') await user(url.origin);
  ctx.res = { files: [{ name: 'done.txt', req: { url: `${url.origin}/page.html` } }] };
});
