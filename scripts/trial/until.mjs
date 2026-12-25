/** Asks `check` again until it gives something, and returns that. `failure` is the message, or makes it. */
export async function until(check, failure, seconds = 10) {
  const end = Date.now() + seconds * 1000;
  for (;;) {
    const result = await check();
    if (result) return result;
    if (Date.now() > end) throw new Error(typeof failure === 'function' ? await failure() : failure);
    await new Promise((resolve) => { setTimeout(resolve, 100); });
  }
}
