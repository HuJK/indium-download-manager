// The app's script in third-party pages (tabs), in the app's content world.
(() => {
  if (window.__indiumTab) return;
  window.__indiumTab = true;
  const H = window.webkit.messageHandlers;
  const now = () => performance.timeOrigin + performance.now();
  const target = (e) => (e.target && (e.target.id || e.target.tagName)) || '?';
  document.addEventListener('focusin', (e) => H.tab.postMessage({ kind: 'focus', type: 'in', target: target(e), t: now() }), true);
  document.addEventListener('focusout', (e) => H.tab.postMessage({ kind: 'focus', type: 'out', target: target(e), t: now() }), true);
  addEventListener('blur', (e) => { if (e.target === window) H.tab.postMessage({ kind: 'window', type: 'blur', t: now() }); });
  addEventListener('focus', (e) => { if (e.target === window) H.tab.postMessage({ kind: 'window', type: 'focus', t: now() }); });
  addEventListener('message', (e) => H.tab.postMessage({
    kind: 'message', origin: e.origin, data: typeof e.data === 'string' ? e.data : JSON.stringify(e.data), t: now(),
  }));
  if (window.visualViewport) {
    visualViewport.addEventListener('resize', () => H.tab.postMessage({ kind: 'vv', h: visualViewport.height, y: visualViewport.offsetTop, ih: innerHeight, t: now() }));
  }
  window.__favicon = () => {
    const l = document.querySelector('link[rel~="icon"]');
    return l ? l.href : (location.origin + '/favicon.ico');
  };
})();
