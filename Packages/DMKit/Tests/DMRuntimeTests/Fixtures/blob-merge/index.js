// Bilibili-style: video and audio merged into one MP4 behind a blob URL, refreshed in onStart.
const VIDEO = 'https://media.example.test/video.m4s';
const AUDIO = 'https://media.example.test/audio.m4s';

function requireRuntime() {
  if (typeof gopeed.runtime?.blob?.createObjectURL !== 'function' ||
      typeof gopeed.runtime?.ffmpeg?.merge !== 'function') {
    throw new MessageError('no blob runtime');
  }
}

function createMerged() {
  return gopeed.runtime.blob.createObjectURL(
    () => gopeed.runtime.ffmpeg.merge({
      video: { url: VIDEO, headers: { Referer: 'https://media.example.test/' } },
      audio: { url: AUDIO, headers: [['Referer', 'https://media.example.test/']] },
      args: ['-metadata', 'title=Fixture'],
    }),
    { contentType: 'video/mp4', range: false });
}

// Stream inputs through the inputs() factory, as SABR-style extensions do.
function createFactoryMerged() {
  return gopeed.runtime.blob.createObjectURL(
    () => gopeed.runtime.ffmpeg.merge({
      inputs: async ({ signal }) => {
        const bytes = await (await fetch(VIDEO, { signal })).bytes();
        return { video: new Blob([bytes]).stream(), audio: { url: AUDIO } };
      },
    }),
    { contentType: 'video/mp4' });
}

gopeed.events.onResolve(async (ctx) => {
  requireRuntime();
  const labels = { [gopeed.info.identity]: '1', type: 'merged' };
  const text = await gopeed.runtime.blob.createObjectURL(() => new ReadableStream({
    start(c) {
      c.enqueue(new TextEncoder().encode('hello '));
      c.enqueue('world');
      c.close();
    },
  }), { contentType: 'text/plain' });
  ctx.res = {
    name: 'pack',
    range: false,
    files: [
      { name: 'video.mp4', req: { url: await createMerged(), rawUrl: ctx.req.url, labels } },
      { name: 'note.txt', req: { url: text, rawUrl: ctx.req.url, labels: { ...labels, type: 'text' } } },
      { name: 'factory.mp4', req: { url: await createFactoryMerged(), rawUrl: ctx.req.url, labels: { ...labels, type: 'factory' } } },
    ],
  };
});

gopeed.events.onStart(async (ctx) => {
  const req = ctx.task.meta.req;
  if (req.labels.type !== 'merged') return;
  requireRuntime();
  const previous = req.url;
  req.setUrl(await createMerged());
  await req.putLabel('refreshed', '1');
  try {
    await gopeed.runtime.blob.revokeObjectURL(previous);
  } catch (_) {
    // From an earlier process: already gone.
  }
});
