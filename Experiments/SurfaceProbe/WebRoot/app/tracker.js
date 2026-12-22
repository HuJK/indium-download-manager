// The app's own script in the UI page. Runs in the app's content world: it shares the DOM with the
// plugin page but the plugin's JS cannot see it, and only this world has window.webkit.
// It finds <web-surface> elements and reports where they are.
(() => {
  if (window.__indiumTracker) return;
  window.__indiumTracker = true;
  const H = window.webkit.messageHandlers;
  const now = () => performance.timeOrigin + performance.now();
  let seq = 0, last = '', activeUntil = 0, looping = false;

  function snapshot() {
    const vv = window.visualViewport;
    const surfaces = [];
    document.querySelectorAll('web-surface').forEach((el) => {
      const r = el.getBoundingClientRect();
      const cs = getComputedStyle(el);
      surfaces.push({
        name: el.getAttribute('name') || '', x: r.left, y: r.top, w: r.width, h: r.height,
        hidden: el.hidden || cs.display === 'none' || cs.visibility === 'hidden' || r.width < 1 || r.height < 1,
      });
    });
    return {
      surfaces, iw: innerWidth, ih: innerHeight, sx: scrollX, sy: scrollY,
      vv: vv ? { x: vv.offsetLeft, y: vv.offsetTop, w: vv.width, h: vv.height, pl: vv.pageLeft, pt: vv.pageTop, s: vv.scale } : null,
    };
  }

  // Hiding reveals the plugin's page under the native view; the plugin's new content may not be painted
  // yet, so with delayHide the app waits two frames before taking the native view away.
  const delayHide = window.__indiumDelayHide === true;
  let wasHidden = {}, hidePending = false;
  function report(reason, force) {
    if (hidePending && reason !== 'hide-delayed') return;
    const s = snapshot();
    if (delayHide && reason !== 'hide-delayed' && s.surfaces.some((x) => x.hidden && wasHidden[x.name] === false)) {
      hidePending = true;
      requestAnimationFrame(() => requestAnimationFrame(() => { hidePending = false; report('hide-delayed', true); }));
      return;
    }
    s.surfaces.forEach((x) => { wasHidden[x.name] = x.hidden; });
    const key = JSON.stringify(s);
    if (!force && key === last) return;
    last = key;
    s.seq = ++seq;
    s.t = now();
    s.reason = reason;
    H.track.postMessage(s);
  }

  // Measure right away, then every frame for a while (animations, momentum scrolling).
  function loop() {
    report('raf');
    if (now() < activeUntil) requestAnimationFrame(loop); else looping = false;
  }
  // sync: report right away (one frame early for changes that reveal web content);
  // raf: report only from requestAnimationFrame, in the same frame the change is painted.
  const sync = window.__indiumTrackerSync !== false;
  function poke(reason, ms) {
    if (sync) report(reason);
    activeUntil = Math.max(activeUntil, now() + (ms || 300));
    if (!looping) { looping = true; requestAnimationFrame(loop); }
  }

  addEventListener('scroll', () => poke('scroll'), { passive: true, capture: true });
  addEventListener('resize', () => poke('resize'));
  if (window.visualViewport) {
    visualViewport.addEventListener('resize', () => poke('vvresize', 600));
    visualViewport.addEventListener('scroll', () => poke('vvscroll'));
  }
  document.addEventListener('transitionrun', () => poke('transition', 1200), true);
  document.addEventListener('transitionend', () => poke('transitionend'), true);
  document.addEventListener('animationstart', () => poke('animation', 1200), true);
  document.addEventListener('animationend', () => poke('animationend'), true);
  new MutationObserver(() => poke('mutation')).observe(document.documentElement, { attributes: true, childList: true, subtree: true });
  const ro = new ResizeObserver(() => poke('resizeobs'));
  ro.observe(document.documentElement);
  document.querySelectorAll('web-surface').forEach((el) => ro.observe(el));

  const focusInfo = (e, type) => ({ kind: 'focus', type, target: (e.target && (e.target.id || e.target.tagName)) || '?', t: now(),
    vv: window.visualViewport ? { y: visualViewport.offsetTop, h: visualViewport.height } : null, ih: innerHeight, sy: scrollY });
  document.addEventListener('focusin', (e) => H.track.postMessage(focusInfo(e, 'in')), true);
  document.addEventListener('focusout', (e) => H.track.postMessage(focusInfo(e, 'out')), true);
  addEventListener('blur', (e) => { if (e.target === window) H.track.postMessage({ kind: 'window', type: 'blur', t: now(), active: document.activeElement && document.activeElement.id }); });
  addEventListener('focus', (e) => { if (e.target === window) H.track.postMessage({ kind: 'window', type: 'focus', t: now(), active: document.activeElement && document.activeElement.id }); });

  // Script message round trip, for comparison with fetch to the own origin.
  window.__appBench = async (n) => {
    const t0 = performance.now();
    for (let i = 0; i < n; i++) await H.app.postMessage({ op: 'ping' });
    return (performance.now() - t0) / n;
  };
  window.__report = () => report('forced', true);
  report('init', true);
})();
