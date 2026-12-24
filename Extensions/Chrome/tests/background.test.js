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
  const payloads = [];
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
    const result = JSON.stringify(request.action === 'associate' ? { clientID: request.clientID } : { state: 'unlocked' });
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

test('a generated password is asked for with the page it is for, when there is a web page', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  const tabs = { 1: 'https://popup.example/signup', 2: 'chrome://newtab/' };
  chrome.tabs = { get: async (id) => ({ url: tabs[id] }) };
  const send = await startWorker(chrome);
  await send({ type: 'associate' });
  const page = { id: 'ext', tab: { id: 1, url: 'https://shop.example/' }, frameId: 3, url: 'https://pay.example/register' };

  await send({ type: 'generate' }, page);
  await send({ type: 'generate', tabId: 1 });
  assert.equal((await send({ type: 'generate', tabId: 2 })).ok, true);

  assert.deepEqual(app.payloads.slice(1),
    [{ url: 'https://pay.example/register' }, { url: 'https://popup.example/signup' }, {}]);
});

test('before the app approved this session, pages get unknown-client and nothing is sent to the app', async () => {
  const app = fakeApp();
  const send = await startWorker(browser(app));
  const page = { id: 'ext', tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login' };
  assert.deepEqual(await send({ type: 'list' }, page), { ok: false, error: 'unknown-client' });
  assert.deepEqual(await send({ type: 'save', username: 'u', password: 'p' }, page), { ok: true, result: { result: 'not-associated' } });
  assert.deepEqual(app.seen, []);
});

test('the popup copies through the app, for the address of its tab, and no secret comes back', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/login' }) };
  const send = await startWorker(chrome);
  await send({ type: 'associate' });

  assert.equal((await send({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password', url: 'https://evil.example/' })).ok, true);
  assert.deepEqual(app.seen.slice(1), ['copy']);
  assert.deepEqual(app.payloads.at(-1), { id: 'id-1', field: 'password', url: 'https://shop.example/login' });

  const generated = await send({ type: 'generate', tabId: 1, copy: true });
  assert.equal(app.payloads.at(-1).copy, true);
  assert.deepEqual(generated, { ok: true, result: {} });
});

test('a page cannot make the app copy', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  const send = await startWorker(chrome);
  await send({ type: 'associate' });
  const page = { id: 'ext', tab: { id: 1, url: 'https://shop.example/' }, frameId: 0, url: 'https://shop.example/' };

  await send({ type: 'generate', copy: true }, page);

  assert.equal(app.payloads.at(-1).copy, undefined);
  assert.deepEqual(app.seen.slice(1), ['generate-password']);
  let answered = false;
  assert.equal(chrome.listener({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password' }, page, () => { answered = true; }), false);
  assert.equal(answered, false);
});

test('copying while the app cannot be reached answers with an error', async () => {
  const app = fakeApp();
  const chrome = browser(app);
  chrome.tabs = { get: async () => ({ url: 'https://shop.example/' }) };
  const send = await startWorker(chrome);
  await send({ type: 'associate' });
  app.respond = async () => ({ error: 'app-not-running' });

  assert.deepEqual(await send({ type: 'popup-copy', tabId: 1, id: 'id-1', field: 'password' }),
    { ok: false, error: 'app-not-running' });
});
