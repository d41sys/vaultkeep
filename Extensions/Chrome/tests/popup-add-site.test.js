import { test } from 'node:test';
import assert from 'node:assert/strict';

/** Just enough of an element for popup.js. */
function element() {
  const listeners = {};
  return {
    children: [], textContent: '', hidden: true, value: '', className: '',
    append(...nodes) { this.children.push(...nodes); },
    replaceChildren(...nodes) { this.children = nodes; },
    addEventListener(type, listener) { listeners[type] = listener; },
    focus() {},
    click() { return listeners.click?.(); },
  };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));
let popups = 0;

/** Opens a popup on a connected browser. `app` holds the logins of the page and the answer kept for it. */
async function openPopup(app) {
  const elements = {};
  const sent = [];
  globalThis.document = { getElementById: (id) => (elements[id] ??= element()), createElement: element };
  globalThis.chrome = {
    commands: { getAll: async () => [] },
    tabs: { query: async () => [{ id: 7 }] },
    runtime: {
      sendMessage: async (message) => {
        sent.push(message);
        const ok = (result) => ({ ok: true, result });
        switch (message.type) {
          case 'unsaved-list': return ok([]);
          case 'status': return ok({ associated: true, state: 'unlocked' });
          case 'popup-list': return ok({ url: 'https://shop.example/', logins: app.logins });
          case 'add-provider':
          case 'add-site': if (app.fails) return { ok: false, error: app.fails }; app.answer = app.reply(); return ok(undefined);
          case 'add-site-answer': {
            const { answer = null } = app;
            app.answer = null;
            return ok(answer);
          }
          case 'lookalike': return app.original ? ok({ site: 'https://paypa1.example', ...(app.trusted ? { trusted: true } : { original: app.original }) })
            : { ok: false, error: 'bad-request' };
          case 'trust-site': app.trusted = true; return ok(undefined);
          case 'trust-remove': app.trusted = false; return ok(undefined);
          default: return { ok: false, error: 'internal-error' };
        }
      },
    },
  };
  await import(`../popup.js?popup=${++popups}`);
  await settle();
  const click = async (id) => { await elements[id].click(); await settle(); };
  return { elements, sent, click };
}

const shop = { id: 'id-1', title: 'Shop', username: 'alice', hasTOTP: false };

test('a site without a login offers to add it, and then lists the login it was added to', async () => {
  const app = { logins: [] };
  app.reply = () => {
    app.logins = [shop];
    return { result: 'added', login: shop };
  };
  const { elements, sent, click } = await openPopup(app);
  assert.equal(elements.add.hidden, false);
  assert.equal(elements.more.hidden, true);

  await click('add');
  assert.deepEqual(sent.find((m) => m.type === 'add-site'), { type: 'add-site', tabId: 7 });
  assert.equal(elements['added-text'].textContent, 'Added this site to “Shop” (alice). Chrome can fill it here now.');
  assert.equal(elements.added.hidden, false);
  assert.equal(elements.add.hidden, true);
  assert.equal(elements.more.hidden, false);
});

test('a site with a login has it in the menu, and a refusal is said', async () => {
  const app = { logins: [shop], reply: () => ({ result: 'declined' }) };
  const { elements, click } = await openPopup(app);
  assert.equal(elements.add.hidden, true);
  assert.equal(elements.more.hidden, false);
  assert.equal(document.getElementById('added').hidden, true);

  await click('add-item');
  assert.equal(elements['added-text'].textContent, 'Nothing was saved for this site.');
});

test('the next popup shows the answer that came after the last one closed', async () => {
  const { elements } = await openPopup({ logins: [], answer: { result: 'save-failed' } });
  assert.equal(elements['added-text'].textContent, 'VaultKeep could not save the change. Open VaultKeep to see why.');
});

test('a failure of the helper or an unknown one is said in words', async () => {
  for (const [result, words] of [['host-not-installed', /Chrome is not set up/], ['replayed-nonce', /could not do that/]]) {
    const { elements } = await openPopup({ logins: [], answer: { result } });
    assert.match(elements['added-text'].textContent, words);
    assert.doesNotMatch(elements['added-text'].textContent, new RegExp(result));
  }
});

test('a signature the app does not accept offers to connect again', async () => {
  const { elements, click } = await openPopup({ logins: [], reply: () => ({ result: 'declined' }), fails: 'bad-mac' });
  await click('add');
  assert.equal(elements.connect.hidden, false);
  assert.match(elements.message.textContent, /Connect it again/);
});

test('a site that only looks like a saved one is warned about, unless it has a login or is trusted', async () => {
  const plain = await openPopup({ logins: [] });
  assert.equal(plain.elements.lookalike.hidden, true);
  assert.equal(plain.elements.message.hidden, true);
  const own = await openPopup({ logins: [shop], original: 'paypal.com' });
  assert.equal(own.elements.lookalike.hidden, true);
  assert.equal(own.sent.some(({ type }) => type === 'lookalike'), false);

  const { elements, sent, click } = await openPopup({ logins: [], original: 'paypal.com' });
  assert.equal(elements.lookalike.hidden, false);
  assert.equal(elements['lookalike-title'].textContent, 'This is not paypal.com, where you have a login.');
  await click('trust');
  assert.equal(elements.lookalike.hidden, true);
  assert.deepEqual(sent.at(-1), { type: 'trust-site', tabId: 7, site: 'https://paypa1.example' });
  assert.equal(elements.trusted.hidden, false);
  assert.match(elements['trusted-text'].textContent, /^You trust https:\/\/paypa1\.example/);
  await click('warn-again');
  assert.equal(elements.trusted.hidden, true);
  assert.equal(elements.lookalike.hidden, false);
});

test('a site without a login takes how the user signs in there, and then says it instead of a button to fill', async () => {
  const google = { id: 'id-2', title: 'club.example', username: 'ada@example.com', hasTOTP: false, provider: 'Google' };
  const app = { logins: [] };
  app.reply = () => {
    app.logins = [google];
    return { result: 'added', login: google };
  };
  const { elements, sent, click } = await openPopup(app);
  assert.equal(elements['add-provider'].hidden, false);
  await click('add-provider');
  assert.ok(sent.some(({ type, tabId }) => type === 'add-provider' && tabId === 7));
  assert.equal(elements['added-text'].textContent, 'Saved. On this site VaultKeep now says: Sign in with Google (ada@example.com).');
  assert.equal(elements['add-provider'].hidden, true);

  const [title, line, actions] = elements.logins.children[0].children;
  assert.equal(title.textContent, 'club.example');
  assert.equal(line.textContent, 'Sign in with Google (ada@example.com)');
  assert.deepEqual(actions.children.map((b) => b.textContent), ['Copy username']);

  const bare = await openPopup({ logins: [{ ...google, username: '' }] });
  assert.deepEqual(bare.elements.logins.children[0].children.map((e) => e.textContent), ['club.example', 'Sign in with Google']);
});
