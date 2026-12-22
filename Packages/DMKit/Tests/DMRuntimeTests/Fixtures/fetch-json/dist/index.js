// Resolves a "video page" by fetching JSON metadata and returning two files.
gopeed.events.onResolve(async (ctx) => {
  const id = new URL(ctx.req.url).pathname.split('/').pop();
  const res = await fetch(`https://api.example.test/media/${id}.json`, {
    headers: { 'X-Extension': gopeed.info.identity },
  });
  if (!res.ok) throw new Error(`api returned ${res.status}`);
  const data = await res.json();
  ctx.res = {
    name: data.title,
    files: data.items.map((item) => ({
      name: item.name,
      path: item.dir,
      size: item.size,
      req: {
        url: item.url,
        extra: { header: { Referer: ctx.req.url, 'User-Agent': 'fixture/1.0' } },
        labels: { [gopeed.info.identity]: '1', quality: item.quality },
      },
    })),
  };
});
