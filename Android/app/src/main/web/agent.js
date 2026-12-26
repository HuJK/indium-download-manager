// The first script of every document, once for each world: `window.webkit.messageHandlers`, as WebKit has it, over the one
// channel Android gives a frame. PORT is that channel's name, NAMES the world's listeners ({name: whether it answers}),
// ALONE whether the world has its `window` for itself (an old web view has no worlds: all share the page's).
((name, world, names, alone) => {
  let hub = window[name];
  if (!hub) return;
  if (!hub.kit) {
    const port = hub, waiting = new Map();
    let last = 0;
    const say = (message) => port.postMessage(JSON.stringify(message));
    hub = {
      kit: Object.create(null),
      say,
      ask: (message) => new Promise((resolve, reject) => {
        waiting.set(message.ask = ++last, [resolve, reject]);
        say(message);
      }),
      // What the app calls: the end of the async function goes back with its number.
      end: (number, made) => made.then(
        (value) => say({ end: number, value: value === undefined ? null : value }),
        (error) => say({ end: number, error: String(error?.message ?? error) })),
    };
    Object.defineProperty(window, name, { value: hub, configurable: true });
    port.onmessage = (event) => {
      const message = JSON.parse(event.data);
      if (message.answer) {
        const [resolve, reject] = waiting.get(message.answer) ?? [];
        waiting.delete(message.answer);
        if (message.error == null) resolve?.(message.value); else reject?.(new Error(message.error));
      } else if (message.run) (0, eval)(message.run);
      else if (message.pause) for (const media of document.querySelectorAll('video, audio')) media.pause();
    };
    say({ here: location.href, key: performance.timeOrigin });
  }
  const handlers = {};
  for (const [name, answers] of Object.entries(names)) {
    handlers[name] = Object.freeze({ postMessage: (body) => {
      const message = { say: name, in: world, at: location.href, body: body === undefined ? null : body };
      return answers ? hub.ask(message) : hub.say(message);
    } });
  }
  hub.kit[world] = { messageHandlers: Object.freeze(handlers) };
  if ((alone || world === '') && Object.keys(handlers).length) {
    Object.defineProperty(window, 'webkit', { value: hub.kit[world], configurable: true, writable: true });
  }
  if (world !== '') return;
  // What a navigation cannot tell: that a link was followed, and that it is to be saved, and as what. It has to be known
  // before the navigation is, so it goes another way: this call returns when the app has it.
  const tell = window[name + 'l'];
  delete window[name + 'l'];
  const followed = (link) => {
    if (!link?.href) return;
    const save = link.hasAttribute('download');
    tell?.followed(link.href, save, link.download);
    // A page may take a blob back right after the click.
    if (save && link.href.startsWith('blob:')) (hub.blobs ??= new Map()).set(link.href, fetch(link.href).then((answer) => answer.blob()));
  };
  // What is only to be saved is the app's to fetch: the web view would ask for it once by itself.
  const save = (link, place) => {
    if (tell && link?.hasAttribute('download') && /^https?:/.test(link.href)) {
      place.addEventListener('click', (event) => {
        if (event.defaultPrevented || event.composedPath().find(isLink) !== link) return;
        event.preventDefault();
        tell.save(link.href, link.download);
      }, { once: true });
    }
  };
  const isLink = (node) => node instanceof HTMLAnchorElement;
  window.addEventListener('click', (event) => {
    const link = event.composedPath().find(isLink);
    followed(link);
    save(link, window);
  }, true);
  // A click on a link that is not in the document comes by nowhere else.
  const detached = (node) => { followed(node); save(node, node); };
  HTMLAnchorElement.prototype.click = new Proxy(HTMLAnchorElement.prototype.click, { apply: (click, node, rest) => {
    if (!node.isConnected) detached(node);
    return Reflect.apply(click, node, rest);
  } });
  EventTarget.prototype.dispatchEvent = new Proxy(EventTarget.prototype.dispatchEvent, { apply: (dispatch, node, rest) => {
    if (rest[0]?.type === 'click' && isLink(node) && !node.isConnected) detached(node);
    return Reflect.apply(dispatch, node, rest);
  } });
})(PORT, WORLD, NAMES, ALONE);
