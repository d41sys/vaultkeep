import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js. */
function element() {
  const listeners = {};
  return {
    children: [], textContent: '', hidden: false, value: '', className: '',
    append(...nodes) { this.children.push(...nodes); },
    replaceChildren(...nodes) { this.children = nodes; },
    addEventListener(type, listener) { listeners[type] = listener; },
    focus() {},
    click() { return listeners.click?.(); },
  };
}

/** Everything written inside `node`, as the user reads it. */
const text = (node) => (typeof node === 'string' ? node : node.textContent + node.children.map(text).join(''));

const find = (node, label) => (typeof node === 'string' ? undefined
  : node.textContent === label ? node : node.children.map((child) => find(child, label)).find(Boolean));

const settle = () => new Promise((resolve) => setImmediate(resolve));

/**
 * Opens the popup on a connected browser with one saved login. `replies` maps a message type to what the service
 * worker answers. popup.js runs once per process, so there is one popup.
 */
async function openPopup(replies) {
  const elements = {};
  const sent = [];
  const written = [];
  const login = { id: 'id-1', title: 'Example', username: 'alice', hasTOTP: true };
  Object.assign(replies, {
    'unsaved-list': { ok: true, result: [] },
    status: { ok: true, result: { associated: true, state: 'unlocked' } },
    'popup-list': { ok: true, result: { url: 'https://example.com/', logins: [login] } },
  });
  globalThis.document = {
    getElementById: (id) => (elements[id] ??= element()),
    createElement: element,
  };
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true,
    value: { clipboard: { writeText: async (value) => { written.push(value); } } },
  });
  globalThis.chrome = {
    commands: { getAll: async () => [{ name: '_execute_action', shortcut: '⇧⌘Y' }, { name: 'fill-login', shortcut: '⇧⌘L' }] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        sent.push(message);
        return replies[message.type] ?? { ok: false, error: 'internal-error' };
      },
    },
  };
  await import('../popup.js');
  await settle();
  const click = async (label) => {
    const button = find(elements.logins, label) ?? elements[label];
    await button.click();
    await settle();
  };
  return { elements, sent, written, click };
}

test('copying goes through the app, and the popup writes nothing to the clipboard', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const replies = { 'popup-copy': { ok: true, result: { code: '123456', remaining: 20 } }, generate: { ok: true, result: {} } };
  const popup = await openPopup(replies);
  const [toast, message, logins] = ['toast', 'message', 'logins'].map((id) => document.getElementById(id));

  assert.equal(document.getElementById('shortcut').textContent, 'Press ⇧⌘L to fill the login for a page.');
  assert.equal(document.getElementById('shortcut').hidden, false);

  await popup.click('Copy username');
  assert.equal(toast.textContent, 'Username copied');
  await popup.click('Copy password');
  assert.equal(toast.textContent, 'Password copied');
  await popup.click('Code');
  assert.equal(toast.textContent, 'Code copied');
  assert.match(text(logins), /123456 20s/);
  await popup.click('generate');
  assert.equal(toast.textContent, 'New password copied');

  // After the five that load the popup.
  assert.deepEqual(popup.sent.slice(5), [
    { type: 'popup-copy', tabId: 7, id: 'id-1', field: 'username' },
    { type: 'popup-copy', tabId: 7, id: 'id-1', field: 'password' },
    { type: 'popup-copy', tabId: 7, id: 'id-1', field: 'totp' },
    { type: 'generate', tabId: 7, copy: true },
  ]);

  replies.generate = { ok: true, result: { length: 5 } };
  await popup.click('generate');
  assert.equal(toast.textContent, 'New password copied. This site allows only 5 characters.');
  popup.sent.pop();
  for (const [result, sentence] of [
    [{ length: 10 }, 'The rules of this site made it 10 characters long.'],
    [{ length: 10, choicesKept: false }, 'The rules of this site changed what you chose: it has 10 characters.'],
    [{ choicesKept: false }, 'The rules of this site changed what you chose.'],
    [{ outdated: true }, 'Update VaultKeep on this Mac to choose more than the length.'],
  ]) {
    replies.generate = { ok: true, result };
    await popup.click('generate');
    assert.equal(toast.textContent, `New password copied. ${sentence}`);
    popup.sent.pop();
  }
  replies.generate = { ok: true, result: { choicesKept: true } };
  await popup.click('generate');
  assert.equal(toast.textContent, 'New password copied');
  popup.sent.pop();

  // The app can no longer be reached: every button says so, and none claims a copy.
  replies['popup-copy'] = replies.generate = { ok: false, error: 'app-not-running' };
  t.mock.timers.tick(20_000);
  for (const label of ['Copy username', 'Copy password', 'Code', 'generate']) {
    toast.textContent = 'Password copied';
    message.hidden = true;
    await popup.click(label);
    assert.equal(message.hidden, false, label);
    assert.match(message.textContent, /Open VaultKeep/, label);
    assert.equal(toast.textContent, '', label);
  }
  assert.deepEqual(popup.written, []);
});
