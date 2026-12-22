// YouTube-style: onResolve returns the watch page URLs, and the merged-video blob URL is only
// created in onStart. The task is added on URLSession and has to move to the plugin stream engine.
const VIDEO = 'https://media.example.test/video.m4s';
const AUDIO = 'https://media.example.test/audio.m4s';

gopeed.events.onResolve(async (ctx) => {
  const id = gopeed.info.identity;
  const video = (n) => ({
    name: `${n}. video.mp4`,
    req: { url: `https://media.example.test/watch/${n}`, rawUrl: ctx.req.url, labels: { [id]: '1', type: 'merged', video: String(n) } },
  });
  ctx.res = {
    name: 'playlist',
    range: false,
    files: [
      video(1),
      video(2),
      { name: 'notes.txt', req: { url: 'https://media.example.test/notes.txt', labels: { [id]: '1', type: 'plain' } } },
    ],
  };
});

gopeed.events.onStart(async (ctx) => {
  const req = ctx.task.meta.req;
  if (req.labels.type !== 'merged') return;
  const key = `starts:${req.labels.video}`;
  gopeed.storage.set(key, String(Number(gopeed.storage.get(key) || 0) + 1));
  const url = await gopeed.runtime.blob.createObjectURL(
    () => gopeed.runtime.ffmpeg.merge({ video: { url: VIDEO }, audio: { url: AUDIO } }),
    { contentType: 'video/mp4', range: false });
  await ctx.task.setUrl(url);
});
