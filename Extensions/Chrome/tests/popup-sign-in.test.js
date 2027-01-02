import { test } from 'node:test';
import assert from 'node:assert/strict';

const settle = () => new Promise((resolve) => setImmediate(resolve));

function element() {
  const listeners = {};
  return {
    hidden: false, textContent: '', value: '',
    replaceChildren() {}, append() {}, focus() {},
    addEventListener(type, listener) { listeners[type] = listener; },
    change() { return listeners.change(); },
  };
}

test('the switch shows what is set, and goes back if Chrome cannot keep the change', async () => {
  const elements = {};
  const sent = [];
  let works = true;
  const replies = {
    'unsaved-list': [], 'never-state': { off: false }, 'add-site-answer': null,
    status: { associated: true, state: 'unlocked' },
    'popup-list': { url: 'https://example.com/', logins: [{ id: '1', title: 'Example', username: 'ada' }] },
    'sign-in': { on: true },
  };
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        sent.push(message);
        return works ? { ok: true, result: replies[message.type] } : { ok: false, error: 'internal-error' };
      },
    },
  };
  await import('../popup.js');
  await settle();
  const box = elements['sign-in-on'];
  assert.equal(elements['sign-in'].hidden, false);
  assert.equal(box.checked, true);

  box.checked = false;
  await box.change();
  assert.deepEqual(sent.at(-1), { type: 'sign-in', on: false });
  assert.equal(box.checked, false);

  works = false;
  box.checked = true;
  await box.change();
  assert.equal(box.checked, false);
  assert.equal(elements.message.textContent, 'Chrome could not change this setting.');
});
