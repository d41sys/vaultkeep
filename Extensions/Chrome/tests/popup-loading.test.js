import { test } from 'node:test';
import assert from 'node:assert/strict';

const settle = () => new Promise((resolve) => setImmediate(resolve));
const element = () => ({
  children: [], textContent: '', hidden: false, value: '',
  append(...nodes) { this.children.push(...nodes); },
  replaceChildren(...nodes) { this.children = nodes; },
  addEventListener() {}, setAttribute() {}, focus() { this.focused = true; },
});
const ids = ['parts', 'search', 'footer', 'sign-in', 'shortcut', 'unsaved', 'lookalike', 'message', 'waiting'];

let opened = 0;

/** Opens a popup in which the answer to `late` is still to come, and everything else is there. */
async function open(late, replies = {}) {
  const elements = Object.fromEntries(ids.map((id) => [id, { ...element(), hidden: true }]));
  let arrive;
  const answers = {
    'unsaved-list': [], 'never-state': { off: false }, 'add-site-answer': null,
    status: { associated: true, state: 'unlocked' }, 'sign-in': { on: false },
    'popup-list': { url: 'https://example.com/', logins: [{ id: '1', title: 'Example', username: 'ada' }] },
    ...replies,
  };
  const waiting = new Promise((resolve) => { arrive = resolve; });
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: { sendMessage: ({ type }) => (type === late ? waiting : Promise.resolve({ ok: true, result: answers[type] })) },
  };
  // Another address loads the module again, as another popup does.
  await import(`../popup.js?${opened += 1}`);
  await settle();
  return { elements, arrive: async (reply) => { arrive(reply ?? { ok: true, result: answers[late] }); await settle(); } };
}

// Whatever comes late would push what is there already away from under a click.
for (const late of ['unsaved-list', 'never-state', 'add-site-answer', 'status', 'sign-in', 'popup-list']) {
  test(`nothing can be clicked until the answer to ${late} is there`, async () => {
    const { elements, arrive } = await open(late);
    assert.equal(elements.parts.hidden, true);
    await arrive();
    for (const id of ['parts', 'search', 'footer', 'sign-in', 'shortcut']) assert.equal(elements[id].hidden, false, id);
    assert.equal(elements.search.focused, true);
  });
}

test('a warning about the address is there with the buttons below it', async () => {
  const { elements, arrive } = await open('lookalike', {
    'popup-list': { url: 'https://examp1e.com/', logins: [] },
    lookalike: { site: 'examp1e.com', original: 'example.com' },
  });
  assert.equal(elements.parts.hidden, true);
  await arrive();
  assert.equal(elements.parts.hidden, false);
  assert.equal(elements.lookalike.hidden, false);
});

for (const late of ['status', 'popup-list', 'unsaved-list', 'lookalike']) {
  test(`the popup is there when ${late} fails`, async () => {
    const { elements, arrive } = await open(late, late === 'lookalike' ? { 'popup-list': { url: 'https://example.com/', logins: [] } } : {});
    await arrive({ ok: false, error: 'internal-error' });
    assert.equal(elements.parts.hidden, false);
    assert.equal(elements.message.hidden, late === 'lookalike');
  });
}

test('the popup says that it waits once that takes a second, and no longer than it does', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { elements, arrive } = await open('status');
  t.mock.timers.tick(999);
  assert.equal(elements.waiting.textContent, '');
  t.mock.timers.tick(1);
  assert.equal(elements.waiting.textContent, 'Waiting for VaultKeep…');
  assert.equal(elements.parts.hidden, true);
  await arrive();
  assert.equal(elements.waiting.textContent, '');
  assert.equal(elements.parts.hidden, false);
});

test('a popup that was quick never says that it waits', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { elements, arrive } = await open('status');
  await arrive();
  t.mock.timers.tick(5000);
  assert.equal(elements.waiting.textContent, '');
});
