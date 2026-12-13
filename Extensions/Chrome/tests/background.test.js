import { test } from 'node:test';
import assert from 'node:assert/strict';
import { base64ToBytes, bytesToBase64, canonicalResponse, signRequest } from '../lib/protocol.js';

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
  async function respond(request) {
    seen.push(request.action);
    const payload = JSON.parse(request.payload);
    if (request.action === 'associate') keys.set(request.clientID, payload.key);
    const stored = keys.get(request.clientID);
    if (!stored) return { error: 'unknown-client' };
    const key = base64ToBytes(stored);
    const expected = await signRequest(key, request.action, request.clientID, payload,
      { nonce: request.nonce, timestamp: request.timestamp });
    if (expected.mac !== request.mac) return { error: 'bad-mac' };
    const result = JSON.stringify(request.action === 'associate' ? { clientID: request.clientID } : { state: 'unlocked' });
    const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(request.nonce, result)));
    return { payload: result, mac: bytesToBase64(new Uint8Array(mac)) };
  }
  return { keys, seen, respond };
}

let launches = 0;

/** Loads a fresh service worker against `chrome`, as a browser launch or a worker restart does. */
async function startWorker(chrome) {
  let listener;
  chrome.runtime.onMessage = { addListener: (l) => { listener = l; } };
  globalThis.chrome = chrome;
  await import(`../background.js?launch=${++launches}`);
  const send = (message, sender = { id: chrome.runtime.id }) => new Promise((resolve) => {
    assert.equal(listener(message, sender, resolve), true);
  });
  send.raw = (message, sender) => listener(message, sender, () => {
    throw new Error('sendResponse should not be called when listener returns false');
  });
  return send;
}

function browser(app, local = area(), session = area()) {
  return {
    storage: { local, session },
    runtime: { id: 'ext', onInstalled: { addListener() {} }, sendNativeMessage: (_host, request) => app.respond(request) },
  };
}

test('the signing key stays in session storage and each browser launch needs a new approval', async () => {
  const app = fakeApp();
  const local = area();
  const firstSession = area();
  let send = await startWorker(browser(app, local, firstSession));

  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: false } });
  assert.equal((await send({ type: 'associate' })).ok, true);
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
  send = await startWorker(browser(app, local, secondSession));
  assert.deepEqual(await send({ type: 'status' }), { ok: true, result: { associated: false } });
  assert.equal((await send({ type: 'associate' })).ok, true);
  assert.equal(local.data.clientID, clientID);
  assert.notEqual(secondSession.data.key, firstKey);
  assert.equal(app.keys.get(clientID), secondSession.data.key);
  assert.equal(app.keys.size, 1);
  assert.deepEqual(Object.keys(local.data), ['clientID']);
});

test('before the app approved this session, pages get unknown-client and nothing is sent to the app', async () => {
  const app = fakeApp();
  const send = await startWorker(browser(app));
  const page = { id: 'ext', tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login' };
  assert.deepEqual(await send({ type: 'list' }, page), { ok: false, error: 'unknown-client' });
  assert.deepEqual(await send({ type: 'save', username: 'u', password: 'p' }, page), { ok: true, result: { result: 'not-associated' } });
  assert.deepEqual(app.seen, []);
});

test('options page tab can manage site rules while web content scripts are strictly blocked from rule management', async () => {
  const app = fakeApp();
  const local = area();
  const send = await startWorker(browser(app, local));

  const optionsTab = {
    id: 'ext',
    tab: { id: 9, url: 'chrome-extension://ext/options.html' },
    url: 'chrome-extension://ext/options.html',
  };
  const webPage = {
    id: 'ext',
    tab: { id: 1, url: 'https://login.example.com/' },
    frameId: 0,
    url: 'https://login.example.com/sign-in',
  };
  const spoofedTab = {
    id: 'ext',
    tab: { id: 2, url: 'https://evil.example/' },
    frameId: 0,
    url: 'https://evil.example/chrome-extension://ext/options.html',
  };

  // Reading site rules never writes to chrome.storage.local.
  assert.deepEqual(await send({ type: 'site-rules-list' }, optionsTab), { ok: true, result: { rules: {} } });
  assert.deepEqual(Object.keys(local.data), []);

  // Web pages and spoofed URLs are rejected from every management action.
  for (const type of [
    'site-rules-list', 'site-rules-save', 'site-rules-delete',
    'site-rules-import', 'site-rules-export', 'site-rule-toggle-pause', 'site-rule-for-tab',
    'status', 'popup-list',
  ]) {
    assert.equal(send.raw({ type, host: 'example.com', rule: { paused: true } }, webPage), false, `${type} must reject web page`);
    assert.equal(send.raw({ type, host: 'example.com', rule: { paused: true } }, spoofedTab), false, `${type} must reject spoofed tab`);
  }

  // Options page saves rules for two distinct domains (works even when chrome.tabs is absent in mock).
  const saved = await send({
    type: 'site-rules-save',
    host: 'example.com',
    rule: { paused: true, usernameSelector: '#acct' },
  }, optionsTab);
  assert.equal(saved.ok, true);
  assert.equal(saved.result.host, 'example.com');
  await send({
    type: 'site-rules-save',
    host: 'secret.example.org',
    rule: { disableSavePrompt: true, passwordSelector: '#secret-pw' },
  }, optionsTab);

  // Export and re-import round-trip from options page.
  const exported = await send({ type: 'site-rules-export' }, optionsTab);
  assert.equal(exported.ok, true);
  const reimported = await send({ type: 'site-rules-import', json: exported.result.json }, optionsTab);
  assert.equal(reimported.ok, true);
  assert.equal(reimported.result.count, 2);

  // Content script can ONLY read the resolved rule for its own frame host — never other domains!
  const pageRule = await send({ type: 'get-site-rule', host: 'secret.example.org' }, webPage);
  assert.equal(pageRule.ok, true);
  assert.equal(pageRule.result.rule.host, 'login.example.com');
  assert.equal(pageRule.result.rule.matchedHost, 'example.com');
  assert.equal(pageRule.result.rule.paused, true);
  assert.equal(pageRule.result.rule.usernameSelector, '#acct');
  assert.equal(pageRule.result.rule.passwordSelector, '');
  assert.equal(JSON.stringify(pageRule.result).includes('secret.example.org'), false);

  // Cross-origin iframe is rejected on get-site-rule.
  const crossOriginFrame = {
    id: 'ext',
    tab: { id: 1, url: 'https://login.example.com/' },
    frameId: 2,
    url: 'https://other.example.net/embed',
  };
  assert.deepEqual(await send({ type: 'get-site-rule' }, crossOriginFrame), { ok: false, error: 'cross-origin-frame' });

  // Deleting both rules cleans up siteRules from chrome.storage.local.
  await send({ type: 'site-rules-delete', host: 'example.com' }, optionsTab);
  await send({ type: 'site-rules-delete', host: 'secret.example.org' }, optionsTab);
  assert.deepEqual(Object.keys(local.data), []);
  // Nothing was ever sent to the native app for local site rules.
  assert.deepEqual(app.seen, []);
});

test('toggling site pause broadcasts per-tab resolved rule updates without leaking other domains', async () => {
  const app = fakeApp();
  const local = area();
  const delivered = [];
  const tabsList = [
    { id: 10, url: 'https://login.example.com/sign-in' },
    { id: 20, url: 'https://other.example.org/' },
  ];
  const mockChrome = {
    ...browser(app, local),
    tabs: {
      get: async (id) => tabsList.find((t) => t.id === id),
      query: async () => tabsList,
      sendMessage: async (tabId, message) => { delivered.push({ tabId, message }); },
    },
  };
  const send = await startWorker(mockChrome);

  const toggled = await send({ type: 'site-rule-toggle-pause', tabId: 10 });
  assert.equal(toggled.ok, true);
  assert.equal(toggled.result.host, 'login.example.com');
  assert.equal(toggled.result.rule.paused, true);

  const tab10Msg = delivered.find((d) => d.tabId === 10);
  const tab20Msg = delivered.find((d) => d.tabId === 20);
  assert.equal(tab10Msg?.message.type, 'site-rule-updated');
  assert.equal(tab10Msg?.message.rule.host, 'login.example.com');
  assert.equal(tab10Msg?.message.rule.paused, true);
  assert.equal(tab20Msg?.message.type, 'site-rule-updated');
  assert.equal(tab20Msg?.message.rule.host, 'other.example.org');
  assert.equal(tab20Msg?.message.rule.paused, false);
  assert.equal(JSON.stringify(tab20Msg?.message).includes('login.example.com'), false);
});
