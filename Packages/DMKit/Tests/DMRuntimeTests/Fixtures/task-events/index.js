// Baidu-style: resolve gives a placeholder, onStart fetches the real link, onError renews it.
gopeed.events.onResolve(async (ctx) => {
  ctx.res = {
    files: [{
      name: 'a.bin',
      req: { url: 'https://files.example.test/placeholder/a', labels: { [gopeed.info.identity]: '1', id: 'a' } },
    }],
  };
});

gopeed.events.onStart(async (ctx) => {
  const req = ctx.task.meta.req;
  if (ctx.task.status !== 'running') throw new MessageError(`unexpected status ${ctx.task.status}`);
  await req.putLabel('started', String(Number(req.labels.started ?? 0) + 1));
  if (req.labels.renewed) return; // onError has the link already
  const res = await fetch(`https://api.example.test/link?id=${req.labels.id}`);
  const { url } = await res.json();
  req.setUrl(url);
  await req.putHeader('X-Token', 'abc');
});

gopeed.events.onError(async (ctx) => {
  const req = ctx.task.meta.req;
  if (!String(ctx.error.message).includes('403')) return;
  req.url = req.url.replace('expired', 'fresh');
  req.extra = { header: { 'X-Token': 'renewed' } };
  req.labels.renewed = '1';
  await ctx.task.continue();
});

gopeed.events.onDone(async (ctx) => {
  gopeed.storage.set('done', ctx.task.meta.req.url);
});
