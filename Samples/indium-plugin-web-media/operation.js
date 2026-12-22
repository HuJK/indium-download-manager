// 媒體嗅探瀏覽器：app 的本機代理看到影片、音訊時送 `sniff` 事件，這裡只負責數字和面板。
// 請求本身（cookie、User-Agent、Referer）留在 app，插件只拿到代號 `ref`。

const added = new Map(); // ref -> 任務 id，面板用來顯示「已加入」

async function activeTab() {
  return (await indium.browser.tabs()).find((t) => t.active) || null;
}

// 工具列按鈕上的數字：目前分頁找到幾個媒體。
async function updateBadge() {
  const tab = await activeTab();
  const count = tab ? (await tab.requests()).length : 0;
  await indium.browser.setBadge('media', count ? String(count) : '');
}

indium.on('sniff', async (e) => { if (e.tab && e.tab.active) await updateBadge(); });
indium.on('tabActivated', updateBadge);
indium.on('tabClosed', updateBadge);

function describe(r) {
  let name = '';
  try {
    const path = new URL(r.url).pathname.split('/').filter(Boolean);
    name = decodeURIComponent(path[path.length - 1] || new URL(r.url).host);
  } catch (_) { name = r.url; }
  return {
    ref: r.ref,
    media: r.media,
    url: r.url,
    name,
    type: (r.response && r.response.type) || null,
    size: (r.response && r.response.size) || null,
    task: added.get(r.ref) || null,
  };
}

indium.operation.onRequest(async (req) => {
  if (req.path === '/api/media') {
    const tab = await activeTab();
    if (!tab) return { title: null, items: [] };
    const items = (await tab.requests()).map(describe);
    // 播放清單（HLS、DASH）排在前面：通常就是使用者要的那支影片。
    const order = { hls: 0, dash: 1, video: 2, audio: 3 };
    items.sort((a, b) => (order[a.media] ?? 9) - (order[b.media] ?? 9));
    return { title: tab.title || tab.url, items };
  }
  if (req.path === '/api/add') {
    const ref = new URLSearchParams(req.query || '').get('ref');
    if (!ref) return { status: 400, body: { error: '少了 ref' } };
    const task = await indium.tasks.create({ files: [{ ref }] });
    if (!task) return { cancelled: true };
    added.set(ref, task.id);
    return { task: task.id };
  }
  return { status: 404, body: { error: 'no such path' } };
});
