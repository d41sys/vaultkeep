// The sites where the user chose "Never for this site". chrome.storage.local keeps their origins (scheme, host and
// port) across browser restarts, and nothing else.

const KEY = 'neverSave';

export function neverSave(storage) {
  let queue = Promise.resolve();

  const sites = async () => (await storage.get(KEY))[KEY] ?? [];

  /** One change at a time. Rejects when it could not be stored. */
  function change(edit) {
    const done = queue.then(async () => storage.set({ [KEY]: edit(await sites()) }));
    queue = done.catch(() => {});
    return done;
  }

  return {
    /** A list that cannot be read turns nothing off: asking once too often loses no password. */
    async has(url) {
      try {
        return (await sites()).includes(new URL(url).origin);
      } catch {
        return false;
      }
    },

    add(url) {
      const { origin } = new URL(url);
      return change((list) => (list.includes(origin) ? list : [...list, origin]));
    },

    remove(url) {
      const { origin } = new URL(url);
      return change((list) => list.filter((site) => site !== origin));
    },
  };
}
