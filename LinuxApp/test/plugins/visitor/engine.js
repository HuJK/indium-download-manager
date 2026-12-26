// For the tests on Linux (LinuxApp/scripts/app.sh, PLUGINS=1): visit:web asks the user to work with a website, visit:page shows one of its own.
indium.engine.onStart(async (start) => {
  const answer = JSON.stringify(start.descriptor).includes('visit://page')
    ? await indium.prompt.page({ entry: 'own.html', title: 'A page of the plug-in', params: { word: 'given' } })
    : await indium.prompt.web({ url: 'http://127.0.0.1:PORT/check.html', title: 'Prove that you are human', message: 'Press the button on the page' },
        async (page) => { for (;;) { const done = await page.evaluate('return document.title'); if (done === 'passed') return done; await new Promise((go) => setTimeout(go, 200)); } });
  await indium.fs.writeText('answer.txt', JSON.stringify(answer));
  indium.state('completed');
});
