// A file of its own: popup.js reads the popup once, when it is first imported.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

/** Just enough of an element for popup.js, hidden as the elements it shows later are. */
function element() {
  const listeners = {};
  return {
    textContent: '', hidden: true, value: '',
    append() {}, replaceChildren() {}, focus() {},
    addEventListener(type, listener) { listeners[type] = listener; },
    click() { return listeners.click?.(); },
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test('the popup of a site where saving is off says so, app locked or not, and turns it on again', async () => {
  const elements = {};
  const sent = [];
  let remove = { ok: false, error: 'storage-failed' };
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        sent.push(message);
        if (message.type === 'never-state') return { ok: true, result: { site: 'http://shop.example:8080', off: true } };
        if (message.type === 'never-remove') return remove;
        if (message.type === 'unsaved-list') return { ok: true, result: [] };
        return { ok: true, result: { associated: true, state: 'locked' } };
      },
    },
  };
  await import('../popup.js');
  await settle();

  assert.equal(elements.never.hidden, false);
  assert.equal(elements['never-text'].textContent, 'VaultKeep does not offer to save logins on http://shop.example:8080.');

  // Chrome could not store the change: the notice says so, and the message about the app stays.
  elements['never-off'].hidden = false;
  await elements['never-off'].click();
  await settle();
  assert.equal(elements.never.hidden, false);
  assert.match(elements['never-text'].textContent, /Saving is still off/);
  assert.equal(elements['never-off'].hidden, false);
  assert.match(elements.message.textContent, /VaultKeep is locked/);

  remove = { ok: true };
  await elements['never-off'].click();
  await settle();
  assert.equal(elements['never-off'].hidden, true);
  assert.equal(elements['never-text'].textContent, 'VaultKeep will offer to save here again.');
  assert.match(elements.message.textContent, /VaultKeep is locked/);
  assert.deepEqual(sent.at(-1), { type: 'never-remove', tabId: 7 });

  // The words the user clicks are in the page itself.
  assert.match(await readFile(new URL('../popup.html', import.meta.url), 'utf8'), /id="never-off">Ask to save again</);
});
