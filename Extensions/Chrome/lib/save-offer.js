// Decides whether the page script may offer to save a login. A page can submit, click and press keys by itself,
// so only a real action of the user counts. Pure, so it can be tested under `node --test`.
// Loaded as a classic content script (globalThis.VaultKeepSaveOffer) and as CommonJS in tests.

(function (root) {
  'use strict';

  /** How long after a click or Enter a form submit still counts as caused by it. */
  const ACTION_MS = 5000;
  /** Replies that settle a login: it is in the vault, or the user said "Not now". */
  const SETTLED = new Set(['saved', 'updated', 'unchanged', 'declined']);

  function create({ now }) {
    /** The last real action: { event, form, at, used }. */
    let action = null;
    const offered = new Set();

    /** Records a click or an Enter keydown the user made in `form` (null outside a form). */
    function act(event, form) {
      if (!event.isTrusted || event.repeat || event.isComposing) return;
      // Seen again by a listener nearer to the target, which knows the form better.
      if (action?.event === event && action.used) return;
      action = { event, form, at: now(), used: false };
    }

    /**
     * The key of the login to offer for `event`, or null. `event` is a recorded action, or a submit in the form
     * of one. An action leads to one offer: whatever the page submits after it is the page's doing.
     */
    function offer(event, form, username, password) {
      if (!event.isTrusted || !action) return null;
      if (event.type === 'submit') {
        if (action.used || action.form !== form || now() - action.at > ACTION_MS) return null;
      } else if (action.event !== event) {
        return null;
      }
      action.used = true;
      const key = `${username}\u0000${password}`;
      if (offered.has(key)) return null;
      offered.add(key);
      return key;
    }

    /** Takes the reply to an offer; after a failure the same login can be offered again. */
    function answered(key, response) {
      if (!response.ok || !SETTLED.has(response.result.result)) offered.delete(key);
    }

    return { act, offer, answered };
  }

  const api = { ACTION_MS, create };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepSaveOffer = api;
})(globalThis);
