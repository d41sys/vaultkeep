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
function fakeApp(customHandler) {
  const keys = new Map();
  const seen = [];
  const payloads = [];
  async function respond(request) {
    seen.push(request.action);
    const payload = JSON.parse(request.payload);
    payloads.push({ action: request.action, payload });
    if (request.action === 'associate') keys.set(request.clientID, payload.key);
    const stored = keys.get(request.clientID);
    if (!stored) return { error: 'unknown-client' };
    const key = base64ToBytes(stored);
    const expected = await signRequest(key, request.action, request.clientID, payload,
      { nonce: request.nonce, timestamp: request.timestamp });
    if (expected.mac !== request.mac) return { error: 'bad-mac' };
    const body = request.action === 'associate'
      ? { clientID: request.clientID }
      : (customHandler ? customHandler(request.action, payload) : { state: 'unlocked' });
    const result = JSON.stringify(body);
    const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(request.nonce, result)));
    return { payload: result, mac: bytesToBase64(new Uint8Array(mac)) };
  }
  return { keys, seen, payloads, respond };
}

let launches = 0;

/** Loads a fresh service worker against `chrome`, as a browser launch or a worker restart does. */
async function startWorker(chrome) {
  let listener;
  chrome.runtime.onMessage = { addListener: (l) => { listener = l; } };
  globalThis.chrome = chrome;
  await import(`../background.js?launch=${++launches}`);
  return (message, sender = { id: chrome.runtime.id }) => new Promise((resolve) => {
    assert.equal(listener(message, sender, resolve), true);
  });
}

function browser(app, local = area(), session = area(), tabs = new Map()) {
  return {
    storage: { local, session },
    tabs: { get: async (id) => tabs.get(id) ?? {} },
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

test('popup-list and list forward domain warnings even when logins are empty', async () => {
  const warning = {
    kind: 'deceptive-subdomain',
    visitedHost: 'github.com.evil.io',
    similarToHost: 'github.com',
    message: 'This address includes github.com inside a different domain (evil.io).',
  };
  const app = fakeApp((action, payload) => {
    if (action === 'get-logins' && payload.url.includes('evil.io')) {
      return { logins: [], warnings: [warning] };
    }
    if (action === 'get-logins') {
      return { logins: [{ id: '1', title: 'GitHub', username: 'octo', password: 'secret', hasTOTP: false }] };
    }
    return { state: 'unlocked' };
  });
  const tabs = new Map([
    [1, { id: 1, url: 'https://github.com.evil.io/login' }],
    [2, { id: 2, url: 'https://github.com/login' }],
  ]);
  const send = await startWorker(browser(app, area(), area(), tabs));
  assert.equal((await send({ type: 'associate' })).ok, true);

  const popupPhish = await send({ type: 'popup-list', tabId: 1 });
  assert.deepEqual(popupPhish, {
    ok: true,
    result: { url: 'https://github.com.evil.io/login', logins: [], warnings: [warning] },
  });

  const phishPage = { id: 'ext', tab: { id: 1, url: 'https://github.com.evil.io/login' }, frameId: 0, url: 'https://github.com.evil.io/login' };
  assert.deepEqual(await send({ type: 'list' }, phishPage), {
    ok: true,
    result: { logins: [], warnings: [warning] },
  });

  const clean = await send({ type: 'popup-list', tabId: 2 });
  assert.deepEqual(clean, {
    ok: true,
    result: {
      url: 'https://github.com/login',
      logins: [{ id: '1', title: 'GitHub', username: 'octo', hasTOTP: false }],
      warnings: [],
    },
  });

  // Secret lookup still resolves cleanly through loginsResult.
  assert.deepEqual(await send({ type: 'popup-secret', tabId: 2, id: '1', field: 'password' }), {
    ok: true,
    result: { value: 'secret' },
  });
});

test('generate validates and forwards characters and passphrase options', async () => {
  const app = fakeApp((action) => (action === 'generate-password' ? { password: 'apple-bacon-cedar-daisy-eagle' } : { state: 'unlocked' }));
  const send = await startWorker(browser(app));
  assert.equal((await send({ type: 'associate' })).ok, true);

  assert.equal((await send({ type: 'generate', mode: 'passphrase', wordCount: 5 })).ok, true);
  assert.deepEqual(app.payloads.at(-1), { action: 'generate-password', payload: { mode: 'passphrase', wordCount: 5 } });

  assert.equal((await send({ type: 'generate', mode: 'characters', length: 24 })).ok, true);
  assert.deepEqual(app.payloads.at(-1), { action: 'generate-password', payload: { mode: 'characters', length: 24 } });

  assert.equal((await send({ type: 'generate', mode: 'invalid', length: Number.NaN, wordCount: 'bad' })).ok, true);
  assert.deepEqual(app.payloads.at(-1), { action: 'generate-password', payload: {} });
});
