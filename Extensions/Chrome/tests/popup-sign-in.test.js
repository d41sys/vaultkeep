import { test } from 'node:test';
import assert from 'node:assert/strict';

const settle = () => new Promise((resolve) => setImmediate(resolve));

/** A popup whose list of logins is `list`, and what it asks for. */
async function open(list) {
  const elements = { 'sign-in': { ...element(), hidden: true }, footer: { ...element(), hidden: true } };
  const popup = { elements, sent: [], works: true };
  const replies = {
    'unsaved-list': [], 'never-state': { off: false }, 'add-site-answer': null,
    status: { associated: true, state: 'unlocked' }, 'sign-in': { on: true },
  };
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        popup.sent.push(message);
        if (!popup.works) return { ok: false, error: 'internal-error' };
        return message.type === 'popup-list' ? list : { ok: true, result: replies[message.type] };
      },
    },
  };
  await import(`../popup.js?${opened += 1}`);
  await settle();
  return popup;
}
let opened = 0;

const listed = { ok: true, result: { url: 'https://example.com/', logins: [{ id: '1', title: 'Example', username: 'ada' }] } };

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
  const popup = await open(listed);
  const { elements, sent } = popup;
  const box = elements['sign-in-on'];
  assert.equal(elements['sign-in'].hidden, false);
  assert.equal(box.checked, true);

  box.checked = false;
  await box.change();
  assert.deepEqual(sent.at(-1), { type: 'sign-in', on: false });
  assert.equal(box.checked, false);

  popup.works = false;
  box.checked = true;
  await box.change();
  assert.equal(box.checked, false);
  assert.equal(elements.message.textContent, 'Chrome could not change this setting.');
});

test('the switch comes after the logins, which would push it away from under a click', async () => {
  let arrive;
  const { elements } = await open(new Promise((resolve) => { arrive = resolve; }));
  assert.equal(elements.footer.hidden, false);
  assert.equal(elements['sign-in'].hidden, true);
  arrive(listed);
  await settle();
  assert.equal(elements['sign-in'].hidden, false);
});

test('the switch is there when the logins cannot be listed', async () => {
  const { elements } = await open({ ok: false, error: 'internal-error' });
  assert.equal(elements['sign-in'].hidden, false);
});
