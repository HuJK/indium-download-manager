// The sample plug-in's operation logic: the page finds it with fetch('/api/...'); only it has the network and may make tasks.
indium.operation.onRequest(async (req) => {
  switch (req.path) {
    case '/api/texts':
      return { language: indium.language, texts: indium.texts };
    case '/api/single': {
      const task = await indium.tasks.create({
        files: [{ url: 'https://httpbin.org/bytes/1048576', name: 'random-1MB.bin' }],
      });
      return { task: task && task.id };
    }
    case '/api/folder': {
      const task = await indium.tasks.create({
        name: indium.settings.folder || 'Indium sample',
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
