gopeed.events.onResolve(async () => {
  await new Promise((resolve) => setTimeout(resolve, 5));
  throw new MessageError('Please log in first');
});
