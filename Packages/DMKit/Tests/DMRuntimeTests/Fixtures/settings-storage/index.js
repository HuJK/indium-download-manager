// Uses settings and storage; returns one file that inherits ctx.req.
gopeed.events.onResolve((ctx) => {
  const runs = Number(gopeed.storage.get('runs') ?? '0') + 1;
  gopeed.storage.set('runs', runs);
  gopeed.storage.remove('stale');
  gopeed.storage.set('env', JSON.stringify({
    info: gopeed.info,
    env: gopeed.host.env,
    keys: gopeed.storage.keys(),
    webview: gopeed.runtime.webview.isAvailable(),
    ffmpeg: typeof gopeed.runtime.ffmpeg,
    blob: typeof gopeed.runtime.blob,
  }));
  gopeed.logger.info('settings', gopeed.settings);
  const s = gopeed.settings;
  ctx.req.labels.seen = 'yes';
  ctx.res = {
    files: [{ name: `q${s.quality}-hd${s.hd}-${s.codec}-${s.token}-run${runs}.bin`, size: 42 }],
  };
});
