// Sample Gopeed extension for the local dev server (Samples/dev-server).
//   onResolve  http://localhost:<port>/show/<name> -> a folder with two files:
//              1. video.mp4: video + audio merged by gopeed.runtime.ffmpeg behind a blob URL
//              2. attachment.bin: a placeholder link; the real (signed) link is fetched in onStart
//              http://localhost:<port>/clip/<name> -> one <name>.mp4 that stays the page URL until
//              onStart creates its blob URL, like the YouTube extension. The app adds it on URLSession
//              and moves it to the plugin stream engine when onStart returns the blob URL.
//   onStart    creates / refreshes the blob URL, fetches the signed link
//   onError    a 403 means the signature expired: get a new token and continue
//   onDone     counts finished files in gopeed.storage
// The server address comes from the link the user added and travels in the `base` label.

function baseOf(req) {
  return req.labels.base || 'http://localhost:8765'; // tasks added by version 0.1.0
}

function mergedURL(base, name) {
  const referer = `${base}/show/${encodeURIComponent(name)}`;
  return gopeed.runtime.blob.createObjectURL(
    () => gopeed.runtime.ffmpeg.merge({
      video: { url: `${base}/media/video.m4s`, headers: { Referer: referer } },
      audio: { url: `${base}/media/audio.m4s`, headers: { Referer: referer } },
      args: ['-metadata', `title=${name}`],
    }),
    { contentType: 'video/mp4', range: false });
}

gopeed.events.onResolve(async (ctx) => {
  if (typeof gopeed.runtime?.ffmpeg?.merge !== 'function' || typeof gopeed.runtime?.blob?.createObjectURL !== 'function') {
    throw new MessageError('This app can\'t merge video and audio');
  }
  const page = new URL(ctx.req.url);
  const base = page.origin;
  const [kind, last] = page.pathname.split('/').filter(Boolean);
  const name = decodeURIComponent(last || kind || 'show');
  const identity = gopeed.info.identity;
  if (kind === 'clip') {
    ctx.res = {
      range: false,
      files: [{
        name: `${name}.mp4`,
        req: { url: ctx.req.url, rawUrl: ctx.req.url, labels: { [identity]: '1', type: 'clip', show: name, base } },
      }],
    };
    return;
  }
  ctx.res = {
    name,
    range: false,
    files: [
      {
        name: 'video.mp4',
        size: 0,
        req: { url: await mergedURL(base, name), rawUrl: ctx.req.url, labels: { [identity]: '1', type: 'merged', show: name, base } },
      },
      {
        name: 'attachment.bin',
        req: { url: `${base}/placeholder/b.bin`, rawUrl: ctx.req.url, labels: { [identity]: '1', type: 'signed', file: 'b.bin', base } },
      },
    ],
  };
});

gopeed.events.onStart(async (ctx) => {
  const req = ctx.task.meta.req;
  if (req.labels.type === 'merged' || req.labels.type === 'clip') {
    const previous = req.url;
    req.setUrl(await mergedURL(baseOf(req), req.labels.show));
    if (previous.startsWith('blob:')) {
      try { await gopeed.runtime.blob.revokeObjectURL(previous); } catch (_) { /* from an earlier launch */ }
    }
  } else if (req.labels.type === 'signed' && !req.labels.signed) {
    const res = await fetch(`${baseOf(req)}/api/link?file=${encodeURIComponent(req.labels.file)}`);
    const { url } = await res.json();
    req.setUrl(url);
    req.putLabel('signed', '1');
    gopeed.logger.info('signed link', url);
  }
});

gopeed.events.onError(async (ctx) => {
  const req = ctx.task.meta.req;
  if (req.labels.type !== 'signed' || !String(ctx.error.message).includes('403')) return;
  const { token } = await (await fetch(`${baseOf(req)}/api/token`)).json();
  const url = new URL(req.url);
  url.searchParams.set('token', token);
  req.setUrl(url.toString());
  gopeed.logger.info('renewed link', req.url);
  await ctx.task.continue();
});

gopeed.events.onDone(async (ctx) => {
  const done = Number(gopeed.storage.get('done') ?? 0) + 1;
  gopeed.storage.set('done', String(done));
  gopeed.logger.info(`done #${done}:`, ctx.task.name);
});
