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

/**
 * Ends `process` if it has not answered within 20 seconds: one that hangs must fail the steps that need it, not keep
 * each of them waiting.
 */
export function inTime(answer, process) {
  const timer = setTimeout(() => process.kill('SIGKILL'), 20_000);
  return answer.finally(() => clearTimeout(timer));
}
