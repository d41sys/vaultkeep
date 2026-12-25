import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for connect.js. */
function element() {
  const listeners = {};
  const attributes = {};
  return {
    textContent: '', hidden: false, attributes,
    addEventListener(type, listener) { listeners[type] = listener; },
    setAttribute(name, value) { attributes[name] = value; },
    click() { return listeners.click?.(); },
  };
}

test('the window shows the code while the app decides, then how it ended', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const elements = {};
  const ports = [];
  let closed = false;
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()) };
  globalThis.window = { close: () => { closed = true; } };
  globalThis.chrome = {
    runtime: {
      connect({ name }) {
        assert.equal(name, 'connect');
        const port = {
          onMessage: { addListener: (l) => { port.send = l; } },
          onDisconnect: { addListener: (l) => { port.drop = l; } },
          disconnect() {},
        };
        ports.push(port);
        return port;
      },
    },
  };
  await import('../connect.js');
  const shown = (id) => !elements[id].hidden && elements[id].textContent;

  ports[0].send({ code: '002526' });
  assert.equal(shown('code'), '002 526');
  assert.equal(elements.code.attributes['aria-label'], '0 0 2 5 2 6');
  assert.match(shown('message'), /VaultKeep shows the same code/);
  assert.equal(elements.retry.hidden, true);

  ports[0].send({ error: 'locked' });
  assert.equal(elements.code.hidden, true);
  assert.match(shown('message'), /locked.*Unlock/);
  assert.equal(elements.retry.hidden, false);

  elements.retry.click();
  assert.equal(ports.length, 2);
  assert.equal(elements.retry.hidden, true);
  ports[1].send({ code: '002526' });
  ports[1].send({ connected: true });
  assert.equal(elements.code.hidden, true);
  assert.match(shown('message'), /Connected/);
  // The worker ends the port after the outcome, which must not replace it.
  ports[1].drop();
  assert.match(shown('message'), /Connected/);

  assert.equal(closed, false);
  t.mock.timers.tick(1500);
  assert.equal(closed, true);
  closed = false;
  elements.close.click();
  assert.equal(closed, true);
});
