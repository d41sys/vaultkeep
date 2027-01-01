// A file of its own: popup.js reads the popup once, when it is first imported.
import { test } from 'node:test';
import assert from 'node:assert/strict';

function element() {
  const listeners = {};
  return {
    children: [], textContent: '', hidden: true, value: '',
    append(...nodes) { this.children.push(...nodes); },
    replaceChildren(...nodes) { this.children = nodes; },
    addEventListener(type, listener) { listeners[type] = listener; },
    focus() {},
    click() { return listeners.click?.(); },
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test('A popup opened for a right-clicked field says so, and its button fills only that field', async () => {
  const elements = {};
  const sent = [];
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.window = { close() {} };
  const field = { frameId: 4, url: 'https://example.com/inner', kind: 'username' };
  const login = (id, username) => ({ id, title: 'Example', username, hasTOTP: false });
  const replies = {
    status: { associated: true, state: 'unlocked' },
    'popup-list': { url: 'https://example.com/', logins: [login('id-1', 'alice'), login('id-2', 'bob')], field },
    'unsaved-list': [],
    'never-state': { site: 'https://example.com', off: false },
  };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        sent.push(message);
        return { ok: true, result: replies[message.type] };
      },
    },
  };
  await import('../popup.js');
  await settle();
  assert.equal(elements.message.textContent, 'Choose the login for the field you right-clicked.');
  const buttons = elements.logins.children[1].children[2].children;
  assert.equal(buttons[0].textContent, 'Fill username');
  await buttons[0].click();
  assert.deepEqual(sent.at(-1), { type: 'popup-fill', tabId: 7, id: 'id-2', field });
});
