const at = (name) => ({ url: 'https://media.example.test/' + name });
gopeed.events.onResolve(async (ctx) => {
  const { blob, ffmpeg } = gopeed.runtime;
  const file = async (name, make) => ({ name, req: { url: await blob.createObjectURL(make) } });
  const refused = [() => ffmpeg.merge({ video: at('video.m4s'), audio: at('audio.m4s'), format: 'avi' }), () => ffmpeg.convert({ input: at('video.m4s'), output: { format: 'mp4', video: { codec: 'divx' } } })]
    .map((ask) => { try { ask(); return 'fine'; } catch (e) { return e.name; } });
  ctx.res = {
    name: '',
    files: [
      await file('all.mkv', () => ffmpeg.merge({ video: at('video.m4s'), audio: at('audio.m4s'), subtitle: at('subtitle.srt'), format: 'mkv', args: ['-metadata', 'title=All'] })),
      await file('film.webm', () => ffmpeg.convert({ input: at('video.m4s'), output: { format: 'webm', video: { codec: 'vp9' }, audio: { codec: 'opus' } } })),
      await file('sound.mp3', () => ffmpeg.convert({ input: at('video.m4s'), output: { format: 'mp3', audio: { codec: 'mp3', bitrate: '320k' } } })),
      await file('refused.txt', () => refused.join(',')),
    ],
  };
});
