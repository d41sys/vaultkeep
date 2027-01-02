import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { base64ToBytes, bytesToBase64, canonicalResponse, connectCode, signRequest } from '../lib/protocol.js';

/** chrome.storage area backed by a plain object, so tests can read what was written and wipe it. */
function area() {
  const data = {};
  const pick = (keys) => Object.fromEntries([keys].flat().filter((k) => k in data).map((k) => [k, data[k]]));
  return {
    data,
    get: async (keys) => pick(keys),
    set: async (items) => { Object.assign(data, items); },
    remove: async (keys) => { for (const k of [keys].flat()) delete data[k]; },
  };
}

/** The app: approves every connect request, then answers signed requests from the approved key only. */
function fakeApp() {
  const keys = new Map();
  const seen = [];
  const payloads = [];
  const app = {
    keys, seen, payloads, respond, state: 'unlocked', save: async () => ({ result: 'saved' }), logins: async () => [],
    used: [], knowsUsed: true,
  };
  async function respond(request) {
    seen.push(request.action);
    const payload = JSON.parse(request.payload);
    payloads.push(payload);
    if (request.action === 'associate') keys.set(request.clientID, payload.key);
    const stored = keys.get(request.clientID);
    if (!stored) return { error: 'unknown-client' };
    const key = base64ToBytes(stored);
    const expected = await signRequest(key, request.action, request.clientID, payload,
      { nonce: request.nonce, timestamp: request.timestamp });
    if (expected.mac !== request.mac) return { error: 'bad-mac' };
    let answer = request.action === 'associate' ? { clientID: request.clientID } : { state: app.state };
    if (request.action === 'show-prompt') answer = {};
    if (request.action === 'used-login') {
      if (!app.knowsUsed) return { error: 'bad-request' };
      app.used.push(payload);
      answer = {};
    }
    if (request.action === 'get-logins') {
      answer = app.state === 'locked' ? { error: 'locked' } : { logins: await app.logins(payload.url) };
    }
    if (request.action === 'save-login') answer = await app.save(payload);
    if (['add-site', 'add-provider'].includes(request.action)) answer = await app.addSite(payload);
    if (request.action === 'get-cards') answer = { cards: app.cards };
    if (request.action === 'fill-card') answer = app.card(payload);
    if (request.action === 'sign-in') answer = await app.signIn(payload);
    if (answer.error) return answer;
    const result = JSON.stringify(answer);
    const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(request.nonce, result)));
    return { payload: result, mac: bytesToBase64(new Uint8Array(mac)) };
  }
  return app;
}

let launches = 0;

/** Loads a fresh service worker against `chrome`, as a browser launch or a worker restart does. */
async function startWorker(chrome) {
  let listener;
  chrome.runtime.onMessage = { addListener: (l) => { listener = chrome.listener = l; } };
  globalThis.chrome = chrome;
  await import(`../background.js?launch=${++launches}`);
  return (message, sender = { id: chrome.runtime.id }) => new Promise((resolve) => {
    assert.equal(listener(message, sender, resolve), true);
  });
}

function browser(app, local = area(), session = area()) {
  return {
    storage: { local, session },
    commands: { onCommand: { addListener(listener) { this.press = listener; } } },
    contextMenus: {
      items: [],
      onClicked: { addListener(listener) { this.click = listener; } },
      removeAll(done) { this.items = []; done(); },
      create(item) {
        assert.ok(!this.items.some(({ id }) => id === item.id), 'the same menu item twice');
        this.items.push(item);
      },
    },
    action: {
      badge: '',
      opened: [],
      async openPopup(options) { this.opened.push(options); },
      async setBadgeText({ text }) { this.badge = text; },
      async setBadgeBackgroundColor() {},
    },
    webRequest: events('onAuthRequired', 'onErrorOccurred'),
    runtime: {
      id: 'ext',
      getURL: (path) => `chrome-extension://ext/${path}`,
      onInstalled: { ...events('added').added, install() { this.emit({ reason: 'update' }); } },
      onConnect: { addListener(listener) { this.open = listener; } },
      sendNativeMessage: (_host, request) => app.respond(request),
      /** A native port: the app answers, unless the worker has disconnected by then. */
      connectNative() {
        const port = {
          ...events('onMessage', 'onDisconnect'),
          disconnected: false,
          disconnect() { this.disconnected = true; },
          postMessage(request) {
            app.respond(request).then((response) => { if (!port.disconnected) port.onMessage.emit(response); });
          },
        };
        this.native = port;
        return port;
      },
    },
  };
}

/** The `addListener` side of a port, and `emit` for the test. */
function events(...names) {
  return Object.fromEntries(names.map((name) => {
    const listeners = [];
    return [name, {
      listeners,
      addListener: (l) => listeners.push(l),
      removeListener: (l) => { listeners.splice(listeners.indexOf(l), 1); },
      emit: (...args) => [...listeners].forEach((l) => l(...args)),
    }];
  }));
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 10));

/** Opens a port as the connect window does. `posted` collects what the worker sends it. */
function openConnectWindow(chrome, url = chrome.runtime.getURL('connect.html')) {
  const posted = [];
  let open = true;
  const port = {
    name: 'connect',
    sender: { id: chrome.runtime.id, url },
    ...events('onDisconnect'),
    postMessage(message) {
      assert.ok(open, 'posted to a closed window');
      posted.push(message);
    },
  };
  chrome.runtime.onConnect.open(port);
  return { posted, close: () => { open = false; port.onDisconnect.emit(); } };
}

/** Connects through the window and returns what it was told. */
async function connect(chrome) {
  const window = openConnectWindow(chrome);
  for (let i = 0; i < 200 && !window.posted.some((m) => !m.code); i++) await settle();
  return window.posted;
}

test('the signing key stays in session storage and each browser launch needs a new approval', async () => {
  const app = fakeApp();
  const local = area();
  const firstSession = area();
  let chrome = browser(app, local, firstSession);
  let send = await startWorker(chrome);

  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: false } });
  assert.deepEqual((await connect(chrome)).at(-1), { connected: true });
  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: true, state: 'unlocked' } });

  const clientID = local.data.clientID;
  const firstKey = firstSession.data.key;
  assert.deepEqual(Object.keys(local.data), ['clientID']);
  assert.equal(app.keys.get(clientID), firstKey);

  // The worker is stopped and started again within one browser session: still connected, same key.
  send = await startWorker(browser(app, local, firstSession));
  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: true, state: 'unlocked' } });
  assert.equal(firstSession.data.key, firstKey);

  // The browser restarts: session storage is empty, local storage survives.
  const secondSession = area();
  chrome = browser(app, local, secondSession);
  send = await startWorker(chrome);
  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: false } });
  assert.deepEqual((await connect(chrome)).at(-1), { connected: true });
  assert.equal(local.data.clientID, clientID);
  assert.notEqual(secondSession.data.key, firstKey);
  assert.equal(app.keys.get(clientID), secondSession.data.key);
  assert.equal(app.keys.size, 1);
  assert.deepEqual(Object.keys(local.data), ['clientID']);
});

test('a generated password is asked for with the page it is for, when there is a web page', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  const tabs = { 1: 'https://popup.example/signup', 2: 'chrome://newtab/' };
  chrome.tabs = { get: async (id) => ({ url: tabs[id] }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  const page = { id: 'ext', tab: { id: 1, url: 'https://shop.example/' }, frameId: 3, url: 'https://pay.example/register' };

  await send({ type: 'generate' }, page);
  await send({ type: 'generate', tabId: 1 });
  assert.equal((await send({ type: 'generate', tabId: 2 })).ok, true);

  assert.deepEqual(app.payloads.slice(1),
    [{ url: 'https://pay.example/register' }, { url: 'https://popup.example/signup' }, {}]);
});

test('the rules of a page go to the app with the request; the popup sends none', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/signup' }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  const rules = { passwordRules: 'required: digit;', maxLength: 12 };

  // The address decides which site's listed rules the app applies: it is the browser's, never one a message names.
  await send({ type: 'generate', rules, url: 'https://bank.example/' },
    { id: 'ext', tab: { id: 1, url: 'https://shop.example/' }, frameId: 0, url: 'https://shop.example/signup' });
  await send({ type: 'generate', tabId: 1, rules });

  assert.deepEqual(app.payloads.slice(1),
    [{ url: 'https://shop.example/signup', rules }, { url: 'https://shop.example/signup' }]);
});

test('before the app approved this session, pages get unknown-client and nothing is sent to the app', async () => {
  const app = fakeApp();
  const send = await startWorker(browser(app));
  const page = { id: 'ext', tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login' };
  assert.deepEqual(await send({ type: 'list' }, page), { ok: false, error: 'unknown-client' });
  assert.deepEqual(await send({ type: 'save', username: 'u', password: 'p' }, page), { ok: true, result: { result: 'not-associated' } });
  assert.deepEqual(app.seen, []);
});

const page = (url = 'https://shop.example/signup') => ({ id: 'ext', tab: { id: 1, url }, frameId: 0, url });
const save = (password = 'hunter2-secret', username = 'alice') => ({ type: 'save', username, password });

async function connected() {
  const app = fakeApp();
  const session = area();
  const chrome = browser(app, area(), session);
  const send = await startWorker(chrome);
  await connect(chrome);
  const unsaved = async () => (await send({ type: 'unsaved-list' })).result.map(({ host, username, reason }) => ({ host, username, reason }));
  return { app, chrome, session, send, unsaved };
}

test('a login that was not saved is remembered without its password and shown as a badge', async () => {
  const { app, chrome, session, send, unsaved } = await connected();
  app.save = async () => ({ error: 'locked' });
  await send(save(), page());

  assert.deepEqual(await unsaved(), [{ host: 'shop.example', username: 'alice', reason: 'locked' }]);
  assert.equal(chrome.action.badge, '1');
  assert.ok(!JSON.stringify(session.data.unsaved).includes('hunter2'));

  // The worker is stopped and started again: still remembered.
  const restarted = await startWorker(chrome);
  assert.equal((await restarted({ type: 'unsaved-list' })).result.length, 1);
});

test('a later save of the same login, or "Not now", clears it', async () => {
  for (const result of ['saved', 'updated', 'unchanged', 'declined']) {
    const { app, chrome, send, unsaved } = await connected();
    app.save = async () => ({ error: 'save-failed' });
    await send(save(), page());
    app.save = async () => ({ result });
    await send(save(), page('https://shop.example/login'));
    assert.deepEqual(await unsaved(), [], result);
    assert.equal(chrome.action.badge, '');
  }
});

test('"Not now" is not a failure, another open prompt is', async () => {
  const { app, send, unsaved } = await connected();
  app.save = async () => ({ result: 'declined' });
  await send(save(), page());
  assert.deepEqual(await unsaved(), []);
  app.save = async () => ({ error: 'busy' });
  await send(save(), page());
  assert.deepEqual(await unsaved(), [{ host: 'shop.example', username: 'alice', reason: 'busy' }]);
});

test('a login VaultKeep already has is not named as lost', async () => {
  const { app, send, unsaved } = await connected();
  app.save = async () => ({ error: 'unsaved-changes' });
  await send(save(), page());
  assert.deepEqual(await unsaved(), []);
  // One that was reported before stays until it is on disk.
  app.save = async () => ({ error: 'save-failed' });
  await send(save(), page());
  app.save = async () => ({ error: 'unsaved-changes' });
  await send(save(), page());
  assert.deepEqual(await unsaved(), [{ host: 'shop.example', username: 'alice', reason: 'save-failed' }]);
});

test('a browser that is not connected remembers the login, and Dismiss forgets it', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  const send = await startWorker(chrome);
  await send(save(), page());
  const [entry] = (await send({ type: 'unsaved-list' })).result;
  assert.equal(entry.reason, 'not-associated');
  await send({ type: 'unsaved-dismiss', id: entry.id });
  assert.deepEqual((await send({ type: 'unsaved-list' })).result, []);
  assert.equal(chrome.action.badge, '');
});

test('the same login sent again while its prompt is open is one offer', async () => {
  const { app, send, unsaved } = await connected();
  const prompts = [];
  app.save = () => new Promise((answer) => prompts.push(answer));
  const first = send(save(), page());
  const second = send(save(), page('https://shop.example/signup?error=1'));
  while (!prompts.length) await new Promise((r) => setTimeout(r, 1));
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(prompts.length, 1);
  assert.deepEqual(await unsaved(), [], 'an open prompt is not a failure');
  prompts[0]({ result: 'saved' });
  assert.equal((await first).result.result, 'saved');
  assert.equal((await second).result.result, 'saved');
  assert.deepEqual(await unsaved(), []);
});

test('a login whose answer was lost with a stopped worker is remembered', async () => {
  const { app, chrome, send } = await connected();
  app.save = () => new Promise(() => {});
  send(save(), page());
  while (!app.seen.includes('save-login')) await new Promise((r) => setTimeout(r, 1));

  const restarted = await startWorker(chrome);
  const list = (await restarted({ type: 'unsaved-list' })).result;
  assert.deepEqual(list.map((e) => e.reason), ['interrupted']);
  assert.equal(chrome.action.badge, '1');
});

test('a page cannot read or dismiss the list of unsaved logins', async () => {
  const { chrome } = await connected();
  let listener;
  chrome.runtime.onMessage = { addListener: (l) => { listener = l; } };
  globalThis.chrome = chrome;
  await import(`../background.js?launch=${++launches}`);
  assert.equal(listener({ type: 'unsaved-list' }, page(), () => {}), false);
  assert.equal(listener({ type: 'unsaved-dismiss', id: 'x' }, page(), () => {}), false);
});

test('the popup copies through the app, for the address of its tab, and has it copy a new password', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/login' }) };
  const send = await startWorker(chrome);
  await connect(chrome);

  assert.equal((await send({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password', url: 'https://evil.example/' })).ok, true);
  assert.deepEqual(app.seen.slice(1), ['copy']);
  assert.deepEqual(app.payloads.at(-1), { id: 'id-1', field: 'password', url: 'https://shop.example/login' });

  await send({ type: 'generate', tabId: 1, copy: true });
  assert.equal(app.payloads.at(-1).copy, true);
});

test('the popup\'s choices shape the passwords it asks for, and no others', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/' }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  const made = async () => { await send({ type: 'generate', tabId: 1, copy: true }); return app.payloads.at(-1); };
  const url = 'https://shop.example/';

  assert.deepEqual(await made(), { url, copy: true });
  const { result } = await send({ type: 'password-choices', choices: { length: 3, symbols: false } });
  assert.equal(result.length, 8);
  assert.deepEqual((await send({ type: 'password-choices' })).result, result);
  assert.deepEqual(await made(), { url, copy: true, length: 8, choices: { symbols: false, lookAlikes: true } });
  await send({ type: 'password-choices', choices: { kind: 'words', words: 4 } });
  assert.deepEqual(await made(), { url, copy: true, choices: { words: 4 } });

  const page = { id: 'ext', tab: { id: 1, url }, frameId: 0, url };
  await send({ type: 'generate' }, page);
  assert.deepEqual(app.payloads.at(-1), { url });
  assert.equal(chrome.listener({ type: 'password-choices', choices: { length: 8 } }, page, () => {}), false);
});

test('a site is checked against the saved ones until the user trusts it', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  let url = 'https://paypa1.example/login';
  chrome.tabs = { get: async () => ({ url }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  await send({ type: 'lookalike', tabId: 1 });
  assert.equal(app.seen.at(-1), 'check-site');
  assert.deepEqual(app.payloads.at(-1), { url });
  const asked = app.seen.length;
  const site = 'https://paypa1.example';
  // The tab went elsewhere after the warning.
  url = 'https://other.example/';
  assert.deepEqual(await send({ type: 'trust-site', tabId: 1, site }), { ok: false, error: 'page-changed' });
  url = 'https://paypa1.example/next';
  await send({ type: 'trust-site', tabId: 1, site });
  assert.deepEqual(await send({ type: 'lookalike', tabId: 1 }), { ok: true, result: { site, trusted: true } });
  assert.equal(app.seen.length, asked);
  // That answer is for this address only.
  url = 'https://paypa1.example:8443/login';
  await send({ type: 'lookalike', tabId: 1 });
  assert.equal(app.seen.length, asked + 1);
  await send({ type: 'trust-remove', site });
  url = 'https://paypa1.example/login';
  await send({ type: 'lookalike', tabId: 1 });
  assert.equal(app.seen.length, asked + 2);
  const page = { id: 'ext', tab: { id: 1, url }, frameId: 0, url };
  for (const type of ['lookalike', 'trust-site', 'trust-remove']) assert.equal(chrome.listener({ type, tabId: 1 }, page, () => {}), false);
});

test('a page cannot make the app copy', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  const send = await startWorker(chrome);
  await connect(chrome);
  const page = { id: 'ext', tab: { id: 1, url: 'https://shop.example/' }, frameId: 0, url: 'https://shop.example/' };

  assert.deepEqual(await send({ type: 'generate', copy: true }, page), { ok: false, error: 'bad-request' });
  assert.deepEqual(app.seen.slice(1), []);
  let answered = false;
  assert.equal(chrome.listener({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password' }, page, () => { answered = true; }), false);
  assert.equal(answered, false);
});

test('copying while the app cannot be reached answers with an error', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/' }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  app.respond = async () => ({ error: 'app-not-running' });

  assert.deepEqual(await send({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password' }),
    { ok: false, error: 'app-not-running' });
});

test('a username field showing the password is not remembered', async () => {
  const { app, session, send, unsaved } = await connected();
  app.save = async () => ({ error: 'locked' });
  await send(save('hunter2-secret', 'hunter2-secret'), page());
  assert.deepEqual(await unsaved(), [{ host: 'shop.example', username: '', reason: 'locked' }]);
  assert.ok(!JSON.stringify(session.data.unsaved).includes('hunter2'));
});

test('a huge username is cut, and a list that cannot be written does not stop saving', async () => {
  const { app, session, send, unsaved } = await connected();
  app.save = async () => ({ error: 'message-too-large' });
  await send(save('pw', 'a'.repeat(1_000_000)), page());
  assert.ok(JSON.stringify(session.data.unsaved).length < 1000);
  assert.equal((await unsaved())[0].username.length, 200);

  session.set = async () => { throw new Error('QUOTA_BYTES quota exceeded'); };
  app.save = async () => ({ result: 'saved' });
  assert.deepEqual(await send(save(), page()), { ok: true, result: { result: 'saved' } });
});

test('the connect window shows the code of the key it sends to the app', async () => {
  const app = fakeApp();
  const session = area();
  const chrome = browser(app, area(), session);
  await startWorker(chrome);

  const posted = await connect(chrome);

  const code = await connectCode(base64ToBytes(session.data.key), chrome.storage.local.data.clientID);
  assert.deepEqual(posted, [{ code }, { connected: true }]);
});

test('closing the connect window gives the request up, and a later answer connects nothing', async () => {
  const app = fakeApp();
  const session = area();
  const chrome = browser(app, area(), session);
  const respond = app.respond;
  let asked;
  app.respond = (request) => new Promise(() => { asked = request; });
  await startWorker(chrome);
  const window = openConnectWindow(chrome);
  while (!asked) await settle();

  window.close();
  assert.equal(chrome.runtime.native.disconnected, true);
  // The app's approval, already on its way.
  chrome.runtime.native.onMessage.emit(await respond(asked));
  await settle();

  assert.equal(session.data.associated, false);
});

test('a refused, failed or unanswered connect request is reported to the window', async () => {
  for (const error of ['denied', 'locked', 'busy', 'app-not-running']) {
    const app = fakeApp();
    const chrome = browser(app);
    app.respond = async () => ({ error });
    const send = await startWorker(chrome);

    assert.deepEqual((await connect(chrome)).at(-1), { error });
    assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: false } });
  }
  const chrome = browser(fakeApp());
  await startWorker(chrome);
  chrome.runtime.connectNative = () => {
    const port = { ...events('onMessage', 'onDisconnect'), disconnect() {}, postMessage() { queueMicrotask(() => port.onDisconnect.emit()); } };
    return port;
  };
  assert.deepEqual((await connect(chrome)).at(-1), { error: 'host-not-installed' });
});

test('only the connect window can ask to connect', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  await startWorker(chrome);

  const window = openConnectWindow(chrome, 'https://evil.example/connect.html');
  await settle();

  assert.deepEqual(window.posted, []);
  assert.deepEqual(app.seen, []);
});

const manifest = JSON.parse(await readFile(new URL('../manifest.json', import.meta.url), 'utf8'));
const alice = { id: 'id-1', title: 'Shop', username: 'alice', password: 'secret', hasTOTP: false };

/**
 * A connected browser showing shop.example in tab 1. `saved` are the app's logins for that site; `page.form` says
 * whether the top frame has a login form, and `page.filled` collects what it was asked to fill.
 */
async function onShop({ saved = [alice], approve = true } = {}) {
  const app = fakeApp();
  app.logins = async (url) => (new URL(url).host === 'shop.example' ? saved : []);
  const chrome = browser(app);
  const page = { url: 'https://shop.example/login', form: true, filled: [], active: 1 };
  chrome.tabs = {
    get: async () => ({ url: page.url }),
    query: async () => [{ id: page.active, url: page.url }],
    sendMessage: async (tabId, message, { frameId }) => {
      if (!page.form) return { ok: false, error: 'no-fields' };
      page.filled.push({ tabId, frameId, id: message.id, ...(message.kind && { kind: message.kind }) });
      return { ok: true };
    },
  };
  const send = await startWorker(chrome);
  if (approve) await connect(chrome);
  // Chrome ignores what the listener returns; here it says when the key press has been dealt with.
  const press = () => chrome.commands.onCommand.press(Object.keys(manifest.commands)[0], { id: 1, windowId: 9, url: page.url });
  const choose = (menuItemId, frame = { frameId: 0 }) => chrome.contextMenus.onClicked.click(
    { menuItemId, pageUrl: page.url, editable: true, ...frame }, { id: 1, windowId: 9, url: page.url });
  return { app, chrome, page, send, press, choose };
}

test('the shortcut fills the only login into the top frame, without opening the popup', async () => {
  const { chrome, page, press } = await onShop();
  await press();
  assert.deepEqual(page.filled, [{ tabId: 1, frameId: 0, id: 'id-1' }]);
  assert.deepEqual(chrome.action.opened, []);
});

for (const [name, setUp] of [
  ['no login', { saved: [] }],
  ['several logins', { saved: [alice, { ...alice, id: 'id-2', username: 'bob' }] }],
  ['a locked vault', { state: 'locked' }],
  ['a browser not approved', { approve: false }],
  ['a page that is not a web page', { url: 'chrome://newtab/' }],
]) {
  test(`the shortcut opens the popup and fills nothing with ${name}`, async () => {
    const { app, chrome, page, press } = await onShop(setUp);
    if (setUp.state) app.state = setUp.state;
    if (setUp.url) page.url = setUp.url;
    await press();
    assert.deepEqual(chrome.action.opened, [{ windowId: 9 }]);
    assert.deepEqual(page.filled, []);
  });
}

test('without a login form the shortcut opens the popup, which is told once that there is none', async () => {
  const { chrome, page, send, press } = await onShop();
  page.form = false;
  await press();
  assert.deepEqual(chrome.action.opened, [{ windowId: 9 }]);
  assert.equal((await send({ type: 'popup-list', tabId: 1 })).result.notice, 'no-fields');
  assert.equal((await send({ type: 'popup-list', tabId: 1 })).result.notice, undefined);
  // The popup's own Fill says so as well.
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 1, id: 'id-1' }), { ok: false, error: 'no-fields' });
});

test('a tab that moved on, or is no longer in front, while the app was answering is not filled', async () => {
  for (const change of [{ url: 'https://other.example/' }, { url: 'https://shop.example/other' }, { active: 2 }]) {
    const { app, chrome, page, press } = await onShop();
    app.logins = async () => {
      Object.assign(page, change);
      return [alice];
    };
    await press();
    assert.deepEqual(page.filled, [], JSON.stringify(change));
    assert.deepEqual(chrome.action.opened, [], JSON.stringify(change));
  }
});

test('no message from a page or content script presses the shortcut', async () => {
  const { app, chrome, page } = await onShop();
  const asked = app.seen.length;
  const sender = { id: 'ext', tab: { id: 1, url: page.url }, frameId: 0, url: page.url };
  for (const type of [...Object.keys(manifest.commands), 'command', 'popup-fill', 'field-request', 'password']) {
    assert.equal(chrome.listener({ type, command: 'fill-login', tabId: 1, id: 'id-1' }, sender, () => {}), false, type);
  }
  await settle();
  assert.equal(app.seen.length, asked);
  assert.deepEqual(page.filled, []);
  assert.deepEqual(chrome.action.opened, []);
});

const bob = { ...alice, id: 'id-2', username: 'bob', hasTOTP: false };

test('a right click fills the site\'s only login, or a new password, into the field of that frame', async () => {
  const { chrome, page, choose } = await onShop({ saved: [{ ...alice, hasTOTP: true }] });
  const inside = { frameId: 4, frameUrl: 'https://shop.example/inner' };
  await choose('username');
  await choose('password', inside);
  await choose('code');
  await choose('new-password', inside);
  assert.deepEqual(page.filled, [
    { tabId: 1, frameId: 0, id: 'id-1', kind: 'username' }, { tabId: 1, frameId: 4, id: 'id-1', kind: 'password' },
    { tabId: 1, frameId: 0, id: 'id-1', kind: 'code' }, { tabId: 1, frameId: 4, id: undefined, kind: 'new-password' },
  ]);
  assert.deepEqual(chrome.action.opened, []);
});

test('with several logins the popup asks which one goes into the right-clicked field', async () => {
  const { chrome, page, send, choose } = await onShop({ saved: [alice, bob] });
  await choose('password', { frameId: 4, frameUrl: 'https://shop.example/inner' });
  assert.deepEqual([page.filled, chrome.action.opened], [[], [{ windowId: 9 }]]);
  const { field, logins } = (await send({ type: 'popup-list', tabId: 1 })).result;
  assert.deepEqual(logins.map((l) => l.username), ['alice', 'bob']);
  await send({ type: 'popup-fill', tabId: 1, id: 'id-2', field });
  assert.deepEqual(page.filled, [{ tabId: 1, frameId: 4, id: 'id-2', kind: 'password' }]);
  // The next popup is an ordinary one.
  assert.equal((await send({ type: 'popup-list', tabId: 1 })).result.field, undefined);
});

test('a right click for a code looks only at the logins that have one', async () => {
  const one = await onShop({ saved: [{ ...alice, hasTOTP: true }, bob] });
  await one.choose('code');
  assert.deepEqual(one.page.filled, [{ tabId: 1, frameId: 0, id: 'id-1', kind: 'code' }]);
  const none = await onShop({ saved: [bob] });
  await none.choose('code');
  assert.deepEqual([none.page.filled, none.chrome.action.opened.length], [[], 1]);
  assert.equal((await none.send({ type: 'popup-list', tabId: 1 })).result.notice, 'no-code');
});

test('installing and updating leave one menu, for text fields of web pages', async () => {
  const { chrome } = await onShop();
  for (let i = 0; i < 2; i++) chrome.runtime.onInstalled.install();
  const { items } = chrome.contextMenus;
  assert.deepEqual(items.map((item) => item.title), ['Fill Username', 'Fill Password', 'Fill One-Time Code', 'Generate Password']);
  assert.ok(items.every((item) => item.contexts.join() === 'editable' && item.documentUrlPatterns.every((p) => /^https?:/.test(p))));
});

test('the frame is told which page the click was on', async () => {
  const { chrome, choose } = await onShop();
  const told = [];
  chrome.tabs.sendMessage = async (_tab, message) => { told.push(message); return { ok: false, error: 'click-again' }; };
  await choose('username', { frameId: 4, frameUrl: 'https://shop.example/inner' });
  assert.deepEqual(told, [{ type: 'field-request', kind: 'username', id: 'id-1', url: 'https://shop.example/inner' }]);
});

test('what the popup finds out itself is not kept for it', async () => {
  const { app, send, choose } = await onShop();
  app.state = 'locked';
  await choose('password');
  app.state = 'unlocked';
  assert.equal((await send({ type: 'popup-list', tabId: 1 })).result.notice, undefined);
});

test('a right click in a frame of another site is refused before the app is asked', async () => {
  for (const kind of ['password', 'new-password']) {
    const { app, page, send, choose } = await onShop();
    const asked = app.seen.length;
    await choose(kind, { frameId: 4, frameUrl: 'https://ads.example/' });
    assert.deepEqual([page.filled, app.seen.length], [[], asked]);
    assert.equal((await send({ type: 'popup-list', tabId: 1 })).result.notice, 'cross-origin-frame');
  }
});

test('a sandboxed page is not the site in its address, and the app is not asked', async () => {
  const { app, send } = await onShop();
  const asked = app.seen.length;
  const url = 'https://shop.example/login';
  const sender = { id: 'ext', tab: { id: 1, url }, frameId: 0, url, origin: 'null' };
  for (const type of ['list', 'credentials', 'totp', 'save', 'list-cards', 'fill-card']) {
    assert.deepEqual(await send({ type, id: '1', password: 'x' }, sender), { ok: false, error: 'unsupported-page' }, type);
  }
  assert.equal(app.seen.length, asked);
});

test('a right click fills nothing without a login, with a locked vault or on a tab that moved on', async () => {
  const empty = await onShop({ saved: [] });
  await empty.choose('password');
  assert.deepEqual([empty.page.filled, empty.chrome.action.opened.length], [[], 1]);
  const locked = await onShop();
  locked.app.state = 'locked';
  await locked.choose('password');
  assert.deepEqual([locked.page.filled, locked.chrome.action.opened.length], [[], 1]);
  const moved = await onShop();
  moved.app.logins = async () => {
    moved.page.url = 'https://shop.example/other';
    return [alice];
  };
  await moved.choose('password');
  assert.deepEqual([moved.page.filled, moved.chrome.action.opened], [[], []]);
});

/** A connected browser whose user picks "Never for this site" at every prompt. `never` lists what was stored. */
async function answeringNever() {
  const app = fakeApp();
  const local = area();
  const session = area();
  const chrome = browser(app, local, session);
  const send = await startWorker(chrome);
  await connect(chrome);
  app.save = async () => ({ result: 'never' });
  const prompts = () => app.seen.filter((a) => a === 'save-login').length;
  return { app, chrome, local, session, send, prompts };
}

test('"Never for this site" keeps the scheme, host and port and nothing else, also after Chrome restarts', async () => {
  const { app, chrome, local, session, send, prompts } = await answeringNever();
  const clientID = local.data.clientID;
  assert.deepEqual(await send(save(), page('https://shop.example/signup?user=alice#x')), { ok: true, result: { result: 'never' } });
  assert.equal(app.payloads.at(-1).offersNever, true);
  assert.deepEqual(local.data, { clientID, neverSave: ['https://shop.example'] });
  assert.deepEqual(session.data.unsaved, [], 'not a failure');
  assert.equal(chrome.action.badge, '');
  assert.ok(!/alice|hunter2/.test(JSON.stringify([local.data, session.data.unsaved])));

  // Nothing is offered there again, on any page of the site, connected or not.
  for (const restarted of [send, await startWorker(browser(app, local, area()))]) {
    assert.deepEqual(await restarted(save('other-pw', 'bob'), page('https://shop.example:443/login')),
      { ok: true, result: { result: 'never' } });
    assert.deepEqual((await restarted({ type: 'unsaved-list' })).result, []);
  }
  assert.equal(prompts(), 1);
});

test('another port, plain http and other hosts of a "never" site are still offered', async () => {
  const { app, local, send, prompts } = await answeringNever();
  await send(save(), page('https://shop.example/signup'));
  app.save = async () => ({ result: 'declined' });
  for (const url of ['https://shop.example:8443/', 'http://shop.example/', 'https://www.shop.example/', 'https://example/']) {
    assert.deepEqual(await send(save(url), page(url)), { ok: true, result: { result: 'declined' } }, url);
  }
  assert.equal(prompts(), 5);
  assert.deepEqual(local.data.neverSave, ['https://shop.example']);
});

test('"Not now", a closed prompt and a failure are not "never"', async () => {
  const { app, local, send, prompts } = await answeringNever();
  // The app answers "declined" for both "Not now" and a closed prompt.
  for (const answer of [{ result: 'declined' }, { error: 'locked' }, { error: 'busy' }, { error: 'save-failed' }]) {
    app.save = async () => answer;
    await send(save(), page());
  }
  assert.equal(prompts(), 4);
  assert.equal(local.data.neverSave, undefined);
});

test('a "never" that Chrome could not store is reported, and the site is still offered', async () => {
  const { chrome, local, send, prompts } = await answeringNever();
  local.set = async () => { throw new Error('QUOTA_BYTES quota exceeded'); };
  assert.deepEqual(await send(save(), page()), { ok: true, result: { result: 'never-failed' } });
  assert.deepEqual((await send({ type: 'unsaved-list' })).result.map((e) => e.reason), ['never-failed']);
  assert.equal(chrome.action.badge, '1');
  await send(save(), page());
  assert.equal(prompts(), 2);
});

test('a list of "never" sites that cannot be read does not stop the offer', async () => {
  const { app, local, send, prompts } = await answeringNever();
  const get = local.get;
  local.get = async (keys) => {
    if (keys === 'neverSave') throw new Error('read failed');
    return get(keys);
  };
  app.save = async () => ({ result: 'saved' });
  assert.deepEqual(await send(save(), page()), { ok: true, result: { result: 'saved' } });
  assert.equal(prompts(), 1);
});

test('two sites answered "never" at once are both kept', async () => {
  const { app, local, send } = await answeringNever();
  const waiting = [];
  app.save = () => new Promise((answer) => waiting.push(answer));
  const both = ['https://a.example/', 'https://b.example/'].map((url) => send(save(), page(url)));
  while (waiting.length < 2) await settle();
  waiting.forEach((answer) => answer({ result: 'never' }));
  await Promise.all(both);
  assert.deepEqual(local.data.neverSave.toSorted(), ['https://a.example', 'https://b.example']);
});

test('the popup learns that saving is off for its tab, and turns it on again', async () => {
  const { app, chrome, local, send, prompts } = await answeringNever();
  let url = 'https://shop.example/account';
  chrome.tabs = { get: async () => ({ url }) };
  await send(save(), page());

  const state = async () => (await send({ type: 'never-state', tabId: 1 })).result;
  assert.deepEqual(await state(), { site: 'https://shop.example', off: true });
  for (url of ['http://shop.example/', 'https://shop.example:8443/']) assert.equal((await state()).off, false, url);
  url = 'https://shop.example/account';

  const set = local.set;
  local.set = async () => { throw new Error('disk full'); };
  assert.deepEqual(await send({ type: 'never-remove', tabId: 1 }), { ok: false, error: 'storage-failed' });
  assert.equal((await state()).off, true);
  local.set = set;

  assert.equal((await send({ type: 'never-remove', tabId: 1 })).ok, true);
  assert.equal((await state()).off, false);
  assert.deepEqual(local.data.neverSave, []);
  app.save = async () => ({ result: 'saved' });
  assert.equal((await send(save(), page())).result.result, 'saved');
  assert.equal(prompts(), 2);
});

test('a page cannot ask about or change where saving is off', async () => {
  const { chrome, local, send } = await answeringNever();
  await send(save(), page());
  for (const type of ['never-state', 'never-remove']) {
    assert.equal(chrome.listener({ type, tabId: 1 }, page(), () => {}), false, type);
  }
  assert.deepEqual(local.data.neverSave, ['https://shop.example']);
});

test('the app hears which login was filled, and an app that does not know the message loses nothing', async () => {
  const { app, send } = await onShop();
  const sender = page('https://shop.example/signup');
  await send({ type: 'list' }, sender);
  assert.deepEqual(app.used, []);

  await send({ type: 'credentials', id: 'id-1' }, sender);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(app.used, [{ id: 'id-1', url: 'https://shop.example/signup' }]);

  app.knowsUsed = false;
  assert.equal((await send({ type: 'credentials', id: 'id-1' }, sender)).result.password, 'secret');
});

test('filling and generating go on where saving is off', async () => {
  const { app, chrome, page: tab, send, press } = await onShop();
  await chrome.storage.local.set({ neverSave: ['https://shop.example'] });
  const sender = page('https://shop.example/signup');

  assert.equal((await send({ type: 'list' }, sender)).result.logins.length, 1);
  assert.deepEqual((await send({ type: 'credentials', id: 'id-1' }, sender)).result, { username: 'alice', password: 'secret' });
  await press();
  await send({ type: 'popup-fill', tabId: 1, id: 'id-1' });
  assert.equal(tab.filled.length, 2);
  // The app stores a generated password before it answers, so it has to be asked there as anywhere.
  assert.equal((await send({ type: 'generate' }, sender)).ok, true);
  assert.equal(app.seen.at(-1), 'generate-password');
  assert.deepEqual(app.payloads.at(-1), { url: 'https://shop.example/signup' });
});

/** A connected browser on a tab of shop.example, and the app's window that the test answers. */
async function addingSite() {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/signin?next=%2Fcart#top' }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  const windows = [];
  app.addSite = (payload) => new Promise((answer) => windows.push({ payload, answer }));
  const ask = () => send({ type: 'add-site', tabId: 1 });
  const answer = async () => (await send({ type: 'add-site-answer', tabId: 1 })).result;
  return { app, chrome, send, windows, ask, answer };
}

const shown = (app) => app.seen.filter((action) => action === 'show-prompt').length;

test('adding a site sends only its address, and keeps the answer until the popup has shown it', async () => {
  const { app, windows, ask, answer } = await addingSite();
  const summary = { id: 'id-1', title: 'Shop', username: 'alice', hasTOTP: false };

  assert.equal(await answer(), null);
  const asked = ask();
  await settle();
  assert.deepEqual(await answer(), { result: 'pending' });
  assert.equal(shown(app), 0);
  const again = ask();
  await settle();
  assert.equal(shown(app), 1);
  assert.deepEqual(windows.map((w) => w.payload), [{ url: 'https://shop.example' }]);

  windows[0].answer({ result: 'added', login: summary });
  assert.equal((await asked).ok, true);
  assert.equal((await again).ok, true);
  assert.deepEqual(await answer(), { result: 'added', login: summary });
  assert.equal(await answer(), null);
});

test('a refusal or an error of the app is kept as the answer', async () => {
  const { windows, ask, answer } = await addingSite();
  for (const [reply, result] of [[{ result: 'declined' }, 'declined'], [{ error: 'busy' }, 'busy'],
    [{ error: 'save-failed' }, 'save-failed']]) {
    const asked = ask();
    await settle();
    windows.at(-1).answer(reply);
    await asked;
    assert.deepEqual(await answer(), { result });
  }
});

test('no message from a page or content script adds its site to a login', async () => {
  const { app, chrome, windows } = await addingSite();
  for (const sender of [page('https://shop.example/signin'), page('chrome-extension://ext/popup.html')]) {
    for (const type of ['add-site', 'add-site-answer']) {
      let answered = false;
      assert.equal(chrome.listener({ type, tabId: 1 }, sender, () => { answered = true; }), false, type);
      await settle();
      assert.equal(answered, false, type);
    }
  }
  assert.equal(windows.length, 0);
  assert.deepEqual(app.seen, ['associate']);
});

test('an answer that names a login waits for the vault to be open', async () => {
  const { app, windows, ask, answer } = await addingSite();
  const login = { id: 'id-1', title: 'Shop', username: 'alice', hasTOTP: false };
  const asked = ask();
  await settle();
  windows[0].answer({ result: 'added', login });
  await asked;

  app.state = 'locked';
  assert.equal(await answer(), null);
  app.state = 'unlocked';
  assert.deepEqual(await answer(), { result: 'added', login });
});

test('sending a login again while its prompt is open brings the prompt forward', async () => {
  const { app, send } = await connected();
  let saved;
  app.save = () => new Promise((resolve) => { saved = resolve; });
  const first = send(save(), page());
  await settle();
  const again = send(save(), page());
  await settle();
  assert.equal(app.seen.filter((a) => a === 'save-login').length, 1);
  assert.equal(app.seen.filter((a) => a === 'show-prompt').length, 1);
  saved({ result: 'declined' });
  assert.deepEqual(await first, await again);
});

test('a signature the app does not accept ends the connection', async () => {
  const { app, chrome, send } = await connected();
  app.respond = async () => ({ error: 'bad-mac' });
  assert.deepEqual(await send({ type: 'status' }), { ok: false, error: 'bad-mac' });
  assert.equal(chrome.storage.session.data.associated, false);
});

test('a card goes only to an https page of the tab\'s own site, and its number is never in the list', async () => {
  const app = fakeApp();
  app.cards = [{ id: 'c1', title: 'Everyday Card', lastDigits: '4444', number: '5555555555554444' }];
  app.card = ({ id }) => ({ card: id === 'c1' ? { number: '5555555555554444' } : undefined });
  const chrome = browser(app);
  const send = await startWorker(chrome);
  await connect(chrome);
  const page = (url, top = url) => ({ id: 'ext', tab: { id: 1, url: top }, frameId: top === url ? 0 : 3, url });

  const shop = page('https://shop.example/pay');
  assert.deepEqual(await send({ type: 'list-cards' }, shop),
    { ok: true, result: { cards: [{ id: 'c1', title: 'Everyday Card', lastDigits: '4444' }] } });
  // A page cannot say that it is another.
  assert.deepEqual(await send({ type: 'fill-card', id: 'c1', url: 'https://bank.example', asksForCode: 'yes' }, shop),
    { ok: true, result: { card: { number: '5555555555554444' } } });
  assert.deepEqual(app.payloads.at(-1), { id: 'c1', url: 'https://shop.example/pay', asksForCode: false });

  const before = app.seen.length;
  for (const type of ['list-cards', 'fill-card']) {
    assert.deepEqual(await send({ type, id: 'c1' }, page('http://shop.example/pay')), { ok: false, error: 'unsupported-page' });
    assert.deepEqual(await send({ type, id: 'c1' }, page('https://ads.example/pay', 'https://shop.example/')),
      { ok: false, error: 'cross-origin-frame' });
    // Nor does the popup, which shows no page a card could go to.
    assert.equal(chrome.listener({ type, id: 'c1' }, { id: 'ext' }, () => {}), false);
  }
  assert.equal(app.seen.length, before);
});

/** A connected browser on `url`. `challenge` is Chrome asking who signs in; it resolves to what Chrome is told. */
async function askedByChrome({ on = true, url = 'https://router.example/status', active = true, focused = true } = {}) {
  const app = fakeApp();
  app.signIn = async () => ({ login: { username: 'ada', password: 'secret' } });
  const chrome = browser(app);
  chrome.tabs = { get: async (id) => {
    if (id < 0) throw new Error('no such tab');
    return { id, url, active, windowId: 7 };
  } };
  chrome.windows = { get: async () => ({ focused }) };
  const send = await startWorker(chrome);
  await connect(chrome);
  if (on) assert.deepEqual(await send({ type: 'sign-in', on }), { ok: true, result: { on } });
  let last = 0;
  const challenge = (details = {}) => new Promise((resolve) => {
    chrome.webRequest.onAuthRequired.emit({
      requestId: String(++last), url, frameId: 0, tabId: 1, isProxy: false, documentLifecycle: 'active', ...details,
    }, resolve);
  });
  return { app, chrome, send, challenge, asked: () => app.payloads.filter((_, i) => app.seen[i] === 'sign-in') };
}

const signedIn = { authCredentials: { username: 'ada', password: 'secret' } };

test('where Chrome would ask for a password, the login chosen in the app signs in, once for each request', async () => {
  const { app, chrome, challenge, asked } = await askedByChrome();
  assert.deepEqual(await challenge({ requestId: 'a' }), signedIn);
  assert.deepEqual(asked(), [{ url: 'https://router.example/status' }]);
  // The site refused it: now Chrome asks.
  assert.deepEqual(await challenge({ requestId: 'a' }), {});
  assert.equal(asked().length, 1);
  assert.deepEqual(await challenge({ tabId: 2, frameId: 3, url: 'https://router.example/menu' }), signedIn);

  for (const error of ['locked', 'not-found', 'busy', 'app-not-running']) {
    app.signIn = async () => ({ error });
    assert.deepEqual(await challenge({ tabId: 3 }), {}, error);
  }
  // None of those was the user's own answer.
  app.signIn = async () => ({ login: { username: 'ada', password: 'secret' } });
  assert.deepEqual(await challenge({ tabId: 3 }), signedIn);
  assert.equal(chrome.webRequest.onErrorOccurred.listeners.length, 0);
});

test('Chrome asks by itself for anything but the page in front and its own frames', async () => {
  const { challenge, asked } = await askedByChrome();
  assert.deepEqual(await challenge({ isProxy: true }), {});
  assert.deepEqual(await challenge({ documentLifecycle: 'prerender' }), {});
  assert.deepEqual(await challenge({ tabId: -1 }), {});
  assert.deepEqual(await challenge({ frameId: 3, url: 'https://ads.example/' }), {});
  assert.deepEqual(asked(), []);
  const behind = await askedByChrome({ active: false });
  assert.deepEqual(await behind.challenge(), {});
  assert.deepEqual(behind.asked(), []);
  const elsewhere = await askedByChrome({ focused: false });
  assert.deepEqual(await elsewhere.challenge(), {});
  assert.deepEqual(elsewhere.asked(), []);
});

for (const [name, leave] of [
  ['Cancel', async ({ app, challenge }) => {
    const { signIn } = app;
    app.signIn = async () => ({});
    assert.deepEqual(await challenge(), {});
    app.signIn = signIn;
  }],
  ['a login that the site refused', async ({ challenge }) => {
    const requestId = crypto.randomUUID();
    assert.deepEqual(await challenge({ requestId }), signedIn);
    assert.deepEqual(await challenge({ requestId }), {});
  }],
]) {
  test(`after ${name}, a page that loads itself again is left to Chrome for five minutes`, async (t) => {
    t.mock.timers.enable({ apis: ['Date'], now: 1_000_000 });
    const worker = await askedByChrome(), { challenge, asked, send } = worker;
    await leave(worker);
    const before = asked().length;
    assert.deepEqual(await challenge(), {});
    assert.deepEqual(await challenge({ frameId: 3, url: 'https://router.example/menu' }), {});
    assert.equal(asked().length, before);
    // In that tab, for that address.
    assert.deepEqual(await challenge({ tabId: 2 }), signedIn);
    t.mock.timers.setTime(1_000_000 + 5 * 60_000 - 1);
    assert.deepEqual(await challenge(), {});
    t.mock.timers.setTime(1_000_000 + 5 * 60_000);
    assert.deepEqual(await challenge(), signedIn);

    // Turning it on in the popup asks for it now.
    await leave(worker);
    assert.deepEqual(await challenge(), {});
    await send({ type: 'sign-in', on: true });
    assert.deepEqual(await challenge(), signedIn);
  });
}

test('signing in for Chrome is off until the popup turns it on, and off again after that', async () => {
  const { send, challenge, asked, chrome } = await askedByChrome({ on: false });
  assert.deepEqual(await send({ type: 'sign-in' }), { ok: true, result: { on: false } });
  assert.deepEqual(await challenge(), {});
  await send({ type: 'sign-in', on: true });
  assert.deepEqual(await challenge(), signedIn);
  await send({ type: 'sign-in', on: false });
  assert.deepEqual(await challenge(), {});
  assert.equal(asked().length, 1);
  const page = { id: 'ext', tab: { id: 1, url: 'https://a.example/' }, frameId: 0, url: 'https://a.example/' };
  assert.equal(chrome.listener({ type: 'sign-in', on: true }, page, () => {}), false);
});

test('closing a tab that waits for a login takes the question in the app back', async () => {
  const { app, chrome, challenge } = await askedByChrome();
  app.signIn = () => new Promise(() => {});
  const answer = challenge({ requestId: 'a' });
  await settle();
  chrome.webRequest.onErrorOccurred.emit({ requestId: 'b' });
  assert.equal(chrome.runtime.native.disconnected, false);
  chrome.webRequest.onErrorOccurred.emit({ requestId: 'a' });
  assert.equal(chrome.runtime.native.disconnected, true);
  assert.deepEqual(await answer, {});
});

test('a login that signs in with an account elsewhere is listed, and never filled', async () => {
  const app = fakeApp();
  const url = 'https://club.example/login';
  app.logins = async () => [{ id: 'g', title: 'Club', username: 'ada', password: '', hasTOTP: false, provider: 'Google' }];
  app.addSite = async () => ({ result: 'added', login: { id: 'g', title: 'Club', username: 'ada', hasTOTP: false, provider: 'Google' } });
  const chrome = browser(app);
  const told = [];
  chrome.tabs = {
    get: async () => ({ id: 1, url, windowId: 2 }),
    query: async () => [{ id: 1, url }],
    sendMessage: async (_tab, message) => { told.push(message); return { ok: true }; },
  };
  const send = await startWorker(chrome);
  await connect(chrome);
  const page = { id: 'ext', tab: { id: 1, url }, frameId: 0, url };
  const summary = { id: 'g', title: 'Club', username: 'ada', hasTOTP: false, provider: 'Google' };
  assert.deepEqual(await send({ type: 'list' }, page), { ok: true, result: { logins: [summary] } });
  assert.deepEqual(await send({ type: 'credentials', id: 'g' }, page), { ok: false, error: 'not-found' });
  // The key and the menu open the popup, which says how to sign in.
  await chrome.commands.onCommand.press('fill-login', { id: 1, url, windowId: 2 });
  await chrome.contextMenus.onClicked.click({ menuItemId: 'password', frameId: 0, pageUrl: url }, { id: 1, url, windowId: 2 });
  assert.equal(chrome.action.opened.length, 2);
  assert.deepEqual(told, []);

  await send({ type: 'add-provider', tabId: 1 });
  assert.equal(app.seen.at(-1), 'add-provider');
  assert.deepEqual(app.payloads.at(-1), { url: 'https://club.example' });
  assert.deepEqual(await send({ type: 'add-site-answer', tabId: 1 }), { ok: true, result: { result: 'added', login: summary } });
  assert.equal(chrome.listener({ type: 'add-provider', tabId: 1 }, page, () => {}), false);
});
