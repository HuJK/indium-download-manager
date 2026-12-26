// In a plug-in's own pages: Android does not show the app the body of a request, so it goes ahead of it.
((name) => {
  let last = 0;
  const own = (url) => new URL(url, location.href).origin === location.origin;
  const ahead = async (body) => {
    const bytes = new Uint8Array(await new Response(body).arrayBuffer()), id = `${performance.timeOrigin}-${++last}`;
    let text = '';
    for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    window[name].say({ sent: id, data: btoa(text) });
    return id;
  };
  const fetch = window.fetch;
  window.fetch = async (input, init) => {
    const request = new Request(input, init);
    if (!own(request.url) || request.method === 'GET' || request.method === 'HEAD') return fetch(input, init);
    const headers = new Headers(request.headers);
    headers.set('X-Indium-Body', await ahead(await request.arrayBuffer()));
    return fetch(request.url, { method: request.method, headers, signal: request.signal });
  };
  const { open, send } = XMLHttpRequest.prototype;
  XMLHttpRequest.prototype.open = function (method, url, ...rest) {
    this.indium = own(url);
    return open.call(this, method, url, ...rest);
  };
  XMLHttpRequest.prototype.send = function (body) {
    if (!this.indium || body == null) return send.call(this, body);
    ahead(body).then((id) => { this.setRequestHeader('X-Indium-Body', id); send.call(this); });
  };
})(PORT);
