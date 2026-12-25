// The sample plug-in's operation logic: the page finds it with fetch('/api/...'); only it has the network and may make tasks.

// The user is asked the first time only: the same id gets the same folder, until the user takes it back in the settings.
const askFolder = (again) => indium.prompt.folder({ id: 'sample', write: true, again });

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
    case '/api/files': {
      const folder = await askFolder(req.query === 'again');
      if (!folder) return { folder: null };
      const [disk, files] = [await folder.info(), await folder.list()];
      return { folder: folder.name, disk: disk.type, files };
    }
    case '/api/write': {
      const folder = await askFolder(false);
      if (!folder) return { folder: null };
      const name = 'Indium sample.txt', text = `${indium.language} ${new Date().toISOString()}\n`;
      await folder.write(name, text);
      const read = new TextDecoder().decode(await folder.read(name, 0, 1000));
      if (read !== text) throw new Error(`${name}: ${read}`);
      return { folder: folder.name, name };
    }
    case '/api/denied':
      await fetch('https://example.com/');
      return { allowed: true };
    default:
      return { status: 404, body: { error: 'no such path' } };
  }
});
