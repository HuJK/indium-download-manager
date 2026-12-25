// Web Downloads: the browser is the app's; this says what in its pages is a download, and asks for the task.

// Is what a page is about to open a file to download? The app tells what the response's head says, the settings what counts.
function isDownload({ asked, url, response }) {
  if (asked) return true;
  const { attachments, unshowable, largerThan, extensions } = indium.settings;
  if (attachments && response.attachment) return true;
  if (unshowable && !response.canShow) return true;
  if (largerThan > 0 && response.size > largerThan * 1e6) return true;
  const wanted = String(extensions || '').toLowerCase().split(/[\s,;\uFF0C\u3001]+/).map((e) => e.replace(/^\.+/, '')).filter(Boolean);
  const names = [response.name || '', url.split(/[?#]/)[0]].map((n) => n.toLowerCase());
  return wanted.some((e) => names.some((n) => n.endsWith('.' + e)));
}

// No task: the page keeps it. A task the user cancels goes back to the page, too.
indium.on('download', async (e) => {
  if (isDownload(e)) await indium.tasks.create({ files: [{ ref: e.ref }] });
});

// A link another app takes: the user's setting says whether it opens there.
indium.on('openApp', () => indium.settings.openApps);
