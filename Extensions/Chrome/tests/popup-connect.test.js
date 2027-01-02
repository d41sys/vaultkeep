import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js. */
function element() {
  const listeners = {};
  return {
    children: [], textContent: '', hidden: false,
    append() {},
    replaceChildren() {},
    focus() {},
    addEventListener(type, listener) { listeners[type] = listener; },
    click() { return listeners.click?.(); },
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test('Connect opens one window that stays open, and shows it again if it is there', async () => {
  const elements = {};
  const opened = [];
  const focused = [];
  let windows = [];
  let popupClosed = 0;
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.window = { close: () => { popupClosed += 1; } };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      getURL: (path) => `chrome-extension://ext/${path}`,
      getContexts: async () => windows,
      sendMessage: async (message) => ({ ok: true, result: message.type === 'status' ? { associated: false } : [] }),
    },
    windows: {
      create: async (options) => { opened.push(options); },
      update: async (id, options) => { focused.push([id, options]); },
    },
  };
  await import('../popup.js');
  await settle();
  assert.equal(elements.connect.hidden, false);

  await elements.connect.click();
  await settle();
  assert.deepEqual(opened.map(({ url, type }) => ({ url, type })), [{ url: 'chrome-extension://ext/connect.html', type: 'popup' }]);
  assert.equal(popupClosed, 1);

  // The popup is gone by now; a later one starts with an enabled button.
  assert.equal(elements.connect.disabled, true);
  windows = [{ windowId: 4 }];
  await elements.connect.click();
  await settle();
  assert.equal(opened.length, 1);
  assert.deepEqual(focused, [[4, { focused: true }]]);
});
