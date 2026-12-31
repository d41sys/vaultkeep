// A file of its own: popup.js reads the popup once, when it is first imported.
import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js, hidden as the elements it shows later are. */
const element = () => ({ textContent: '', hidden: true, append() {}, replaceChildren() {}, addEventListener() {} });

test('A popup the app no longer knows offers Connect at once', async () => {
  const elements = {};
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  // The session still says it is connected; the app has restarted since.
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) =>
        message.type === 'status' ? { ok: false, error: 'unknown-client' } : { ok: true, result: [] },
    },
  };
  await import('../popup.js');
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(elements.connect.hidden, false);
  assert.match(elements.message.textContent, /the browser or VaultKeep restarts/);
});
