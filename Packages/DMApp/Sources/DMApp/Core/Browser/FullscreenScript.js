// Which video goes full screen, whatever it plays: the page's half. Runs in the page's own world, in every frame, before
// the page's scripts. The app is told of the video before it goes there, for the app's window would lie behind the system's
// player; the video waits, stopped, for the answer. "No": it goes full screen as if nobody had asked. It also tells which
// addresses play right now.
(() => {
  const NAME = '__NAME__', MEDIA = '__MEDIA__', ASKS = __ASKS__; // MEDIA: the page global of MediaSourceScript.js, where that runs
  const port = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[NAME];
  if (!port || Object.prototype.hasOwnProperty.call(window, NAME)) return;
  const send = (m) => { port.postMessage(m); };
  const frame = Math.random().toString(36).slice(2) + Date.now().toString(36);
  const media = HTMLMediaElement.prototype, video = HTMLVideoElement.prototype;
  const { play, pause } = media, load = window.fetch, later = window.setTimeout.bind(window);
  const enter = video.webkitEnterFullscreen, leave = video.webkitExitFullscreen, present = video.webkitSetPresentationMode;
  const finite = (n) => (Number.isFinite(n) ? n : null);
  let count = 0;
  let question = null; // { e, id, played }: what the user is being asked about
  let passing = null; // goes full screen with the user's "no"

  // What it plays, as something to download; null: nothing that can be (a camera, a protected film).
  const source = (e) => {
    if (e.mediaKeys || e.webkitKeys || (window.MediaStream && e.srcObject instanceof MediaStream)) return null;
    const held = window[MEDIA] ? window[MEDIA].watched(e) : undefined;
    if (held !== undefined) return held && { s: held };
    // Before it began to load there is only what the page wrote.
    const first = e.querySelector('source'), src = e.currentSrc || e.src || (first && first.src) || '';
    return /^(https?|blob|data):/i.test(src) ? { src } : null;
  };

  // True: it waits for the answer.
  const ask = (e, played) => {
    if (!ASKS || passing === e) return false;
    if (question) return question.e === e;
    const what = source(e);
    if (!what) return false;
    question = { e, id: frame + ':' + (++count), played };
    pause.call(e);
    const tell = (type) => send({ k: 'ask', q: question && question.id, ...what, type, title: document.title, d: finite(e.duration), t: finite(e.currentTime) });
    // The page's own file: only the page knows what is in it.
    if (!what.src || !/^blob:/i.test(what.src)) tell(null);
    else load.call(window, what.src).then((r) => tell(r.headers.get('content-type')), () => tell(null));
    return true;
  };

  const goOn = (e, played) => {
    passing = e;
    later(() => { if (passing === e) passing = null; }, 3000);
    if (played) play.call(e).catch(() => {});
    try { enter.call(e); } catch (_) { passing = null; }
  };

  for (const key of ['webkitEnterFullscreen', 'webkitEnterFullScreen']) {
    const own = video[key];
    if (own) video[key] = function () { return ask(this, !this.paused) ? undefined : own.apply(this, arguments); };
  }
  if (present) video.webkitSetPresentationMode = function (mode) { return mode === 'fullscreen' && ask(this, !this.paused) ? undefined : present.apply(this, arguments); };
  // By the system's own button, or because the page may not play it inline, nothing can be asked before: out again first.
  // Not before it has a picture and its way in is over: WebKit pays no attention, or loses the video.
  window.addEventListener('webkitbeginfullscreen', (ev) => {
    const e = ev.target;
    if (!ev.isTrusted || !leave) return;
    if (passing === e) { passing = null; return; }
    if (!ASKS || question || !source(e)) return;
    const played = !e.paused, out = setInterval(() => { if (e.readyState >= 2) leave.call(e); }, 300);
    e.addEventListener('webkitendfullscreen', () => { clearInterval(out); ask(e, played); }, { once: true });
  }, true);

  // What plays, for the list of what was found.
  const playing = new Set();
  let told = '[]';
  const report = (ev) => {
    const e = ev.target;
    if (!(e instanceof HTMLMediaElement)) return;
    if (ev.type === 'playing') playing.add(e); else playing.delete(e);
    const urls = [...new Set([...playing].map((x) => x.currentSrc).filter((u) => /^https?:/i.test(u)))], text = JSON.stringify(urls);
    if (text !== told) { told = text; send({ k: 'playing', f: frame, urls }); }
  };
  for (const name of ['playing', 'pause', 'ended', 'emptied']) window.addEventListener(name, report, true);

  Object.defineProperty(window, NAME, { value: Object.freeze({
    // `yes`: there is a task. The video stays where it is, stopped.
    answer(id, yes) {
      if (!question || question.id !== id) return;
      const { e, played } = question;
      question = null;
      if (yes) return;
      if (window[MEDIA]) window[MEDIA].left();
      goOn(e, played);
    },
    // The page's own file goes the way of the page's downloads.
    save(url, name) {
      const a = document.createElement('a');
      a.href = url;
      a.download = name;
      a.click();
    },
  }) });
})();
