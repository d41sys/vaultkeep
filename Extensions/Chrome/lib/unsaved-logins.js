// The background worker's memory of logins that were not saved, so the user can still learn about them after the
// page has moved on. It holds the site and the username, never the password, in chrome.storage.session.
//
// An entry is { id, host, username, at, reason }. It has no reason while the app has not answered yet.

/** Results after which there is nothing left to tell: it is in the vault, or the user said no to saving it. */
const SETTLED = new Set(['saved', 'updated', 'unchanged', 'declined', 'never']);
const LIMIT = 20;
/** A page chooses the username, and storage has a quota. */
const MAX_LENGTH = 200;

export function unsavedLogins({ storage, showCount, now = Date.now }) {
  let queue = Promise.resolve();

  /** Applies `edit` to the stored entries, one change at a time. */
  function change(edit) {
    const done = queue.then(async () => {
      const entries = edit((await storage.get('unsaved')).unsaved ?? []).slice(-LIMIT);
      await storage.set({ unsaved: entries });
      await showCount(entries.filter((e) => e.reason).length);
    });
    queue = done.catch(() => {});
    // The list is only a notice: failing to write it must not stop a login from being saved.
    return queue;
  }

  return {
    /** A login is being sent to the app. Returns the id to report its outcome with. */
    async started(host, username) {
      const id = crypto.randomUUID();
      const entry = { id, host: host.slice(0, MAX_LENGTH), username: username.slice(0, MAX_LENGTH), at: now() };
      await change((entries) => [...entries, entry]);
      return id;
    },

    /** `outcome` is the app's result or the error code. */
    finished(id, outcome) {
      return change((entries) => {
        const entry = entries.find((e) => e.id === id);
        if (!entry) return entries;
        const others = entries.filter((e) => e !== entry);
        // VaultKeep has this login already; only some other change could not be written.
        if (outcome === 'unsaved-changes') return others;
        // One entry per login: this outcome replaces what earlier attempts reported.
        const rest = others.filter((e) => !e.reason || e.at > entry.at
          || e.host !== entry.host || e.username !== entry.username);
        return SETTLED.has(outcome) ? rest : [...rest, { ...entry, reason: outcome }];
      });
    },

    /** At worker start: an entry still waiting was sent by a stopped worker, so its answer is lost. */
    resume() {
      return change((entries) => entries.map((e) => (e.reason ? e : { ...e, reason: 'interrupted' })));
    },

    async list() {
      await queue;
      return ((await storage.get('unsaved')).unsaved ?? []).filter((e) => e.reason);
    },

    dismiss(id) {
      return change((entries) => entries.filter((e) => e.id !== id));
    },
  };
}
