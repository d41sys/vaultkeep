// A file of its own: popup.js reads the popup once, when it is first imported.
import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js, hidden as the elements it shows later are. */
const element = () => ({ textContent: '', hidden: true, append() {}, replaceChildren() {}, addEventListener() {}, focus() {}, value: '' });

test('A popup opened by the shortcut on a page without a form says so, and how to set a key when none is', async () => {
  const elements = {};
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  const replies = {
    status: { associated: true, state: 'unlocked' },
    'popup-list': { url: 'https://example.com/', logins: [], notice: 'no-fields' },
    'unsaved-list': [],
    'never-state': { site: 'https://example.com', off: false },
  };
  globalThis.chrome = {
    commands: { getAll: async () => [{ name: 'fill-login', shortcut: '' }] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: { sendMessage: async ({ type }) => ({ ok: true, result: replies[type] }) },
  };
  await import('../popup.js');
  await new Promise((resolve) => setImmediate(resolve));

  assert.equal(elements.message.textContent, 'No login fields found on this page.');
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.shortcut.textContent,
    'No shortcut is set for filling. To set one, open chrome://extensions/shortcuts.');
  assert.equal(elements.shortcut.hidden, false);
});
