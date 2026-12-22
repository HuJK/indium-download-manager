// 範例插件的操作邏輯：頁面用 fetch('/api/…') 找它，它才有網路和建立任務的權限。
indium.operation.onRequest(async (req) => {
  switch (req.path) {
    case '/api/single': {
      const task = await indium.tasks.create({
        files: [{ url: 'https://httpbin.org/bytes/1048576', name: 'random-1MB.bin' }],
      });
      return { task: task && task.id };
    }
    case '/api/folder': {
      const task = await indium.tasks.create({
        name: indium.settings.folder || '範例下載',
        files: [
          { url: 'https://httpbin.org/json', name: 'sample.json' },
          { url: 'https://httpbin.org/image/png', name: 'pig.png', path: 'images' },
        ],
      });
      return { task: task && task.id };
    }
    case '/api/denied':
      await fetch('https://example.com/');
      return { allowed: true };
    default:
      return { status: 404, body: { error: 'no such path' } };
  }
});
