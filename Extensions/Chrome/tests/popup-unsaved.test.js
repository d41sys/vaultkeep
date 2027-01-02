import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js. */
function element() {
  const listeners = {};
  return {
    children: [], textContent: '', hidden: false,
    append(...nodes) { this.children.push(...nodes); },
    replaceChildren(...nodes) { this.children = nodes; },
    focus() {},
    addEventListener(type, listener) { listeners[type] = listener; },
    setAttribute() {},
    click() { return listeners.click?.(); },
  };
}

const text = (node) => (typeof node === 'string' ? node : node.textContent + node.children.map(text).join(' '));
const settle = () => new Promise((resolve) => setImmediate(resolve));

test('the popup lists what was not saved, even with the app closed, and Dismiss removes it', async () => {
  const elements = {};
  let entries = [{ id: 'e1', host: 'shop.example', username: 'alice', reason: 'app-not-running' }];
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        if (message.type === 'unsaved-list') return { ok: true, result: entries };
        if (message.type === 'unsaved-dismiss') {
          entries = entries.filter((e) => e.id !== message.id);
          return { ok: true };
        }
        return { ok: false, error: 'app-not-running' };
      },
    },
  };
  await import('../popup.js');
  await settle();

  const list = elements['unsaved-list'];
  assert.equal(elements.unsaved.hidden, false);
  assert.match(text(list), /shop\.example .*alice .*Not checked: VaultKeep was not running/);

  const [, dismiss] = list.children[0].children;
  await dismiss.click();
  await settle();
  assert.deepEqual(list.children, []);
  assert.equal(elements.unsaved.hidden, true);
});
