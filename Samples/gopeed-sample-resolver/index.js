// A Gopeed-style extension: resolve an "album" page into a folder of files.
gopeed.events.onResolve(async (ctx) => {
  const page = new URL(ctx.req.url);
  const album = decodeURIComponent(page.pathname.split('/').pop() || 'album');
  const resp = await fetch(`${page.origin}/api/files.json`);
  if (!resp.ok) throw new MessageError(`Couldn't get the list of files (HTTP ${resp.status})`);
  const list = await resp.json();
  const prefix = gopeed.settings.prefix || '';
  gopeed.storage.set('lastAlbum', album);
  gopeed.logger.info(`resolved ${list.files.length} files for ${album}`);
  ctx.res = {
    name: album,
    files: list.files.map((f) => ({
      name: prefix + f.name,
      path: f.path || '',
      size: f.size,
      req: {
        url: new URL(f.url, page.origin).toString(),
        extra: { header: { 'X-Sample': 'gopeed-compat' } },
        labels: { [gopeed.info.identity]: '1' },
      },
    })),
  };
});
