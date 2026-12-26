// For the desktop's tests (Stage.kt): a task that asks before it goes on.
indium.engine.onStart(async () => {
  const answer = await indium.prompt.form({ id: 'code', title: 'Archive password', message: 'This file has a password',
    fields: [{ name: 'code', title: 'Password', type: 'secret', required: true }, { name: 'keep', title: 'Remember it', type: 'boolean' }] });
  await indium.fs.writeText('answer.txt', JSON.stringify(answer));
  indium.state('completed');
});
