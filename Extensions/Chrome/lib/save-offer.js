// Decides whether the page script may offer to save a login. A page can submit, click and press keys by itself,
// so only a real action of the user counts. Pure, so it can be tested under `node --test`.
// Loaded as a classic content script (globalThis.VaultKeepSaveOffer) and as CommonJS in tests.

(function (root) {
  'use strict';

  /** How long after a click or Enter a form submit still counts as caused by it. */
  const ACTION_MS = 5000;
  const BUTTONS = 'button, input[type=submit], input[type=button], input[type=image], [role=button], a';
  /** Where a click only places the cursor or picks a value. */
  const FIELDS = 'input:not([type=submit], [type=button], [type=image]), textarea, select';
  /** An Enter in a field makes the browser click the form's default button at once. */
  const ENTER_CLICK_MS = 100;
  /** Replies that settle a login: it is in the vault, or the user said "Not now". */
  const SETTLED = new Set(['saved', 'updated', 'unchanged', 'declined']);

  function create({ now }) {
    /** The last real action: { event, form, at, used }. */
    let action = null;
    const offered = new Set();

    /**
     * Records a click or an Enter keydown the user made. `path` is the event's composed path, so a button inside a
     * web component is found with the form around the component. Returns the button that was acted on, or null.
     */
    function act(event, path) {
      const button = path.find((node) => node.matches?.(BUTTONS)) ?? null;
      const form = button?.form ?? path[0].form ?? path.find((node) => node.localName === 'form') ?? null;
      if (!event.isTrusted || event.repeat || event.isComposing) return button;
      if (event.type === 'click') {
        if (path[0].matches?.(FIELDS) || (!button && !form)) return button;
        // The browser's own click for an Enter that has already offered.
        if (event.detail === 0 && action?.used && action.event.type === 'keydown' && action.form === form
          && now() - action.at < ENTER_CLICK_MS) return button;
      }
      // Seen again by a listener nearer to the target, which knows the form better.
      if (action?.event !== event || !action.used) action = { event, form, at: now(), used: false };
      return button;
    }

    /**
     * The key of the login to offer for `event`, or null. `event` is a recorded action, or a submit in the form
     * of one; an action outside every form counts for the next submit, wherever it is. An action leads to one
     * offer: whatever the page submits after it is the page's doing.
     */
    function offer(event, form, username, password) {
      if (!event.isTrusted || !action || action.used) return null;
      if (event.type === 'submit') {
        if ((action.form && action.form !== form) || now() - action.at > ACTION_MS) return null;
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

  const api = { ACTION_MS, BUTTONS, FIELDS, create };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepSaveOffer = api;
})(globalThis);
