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
function fakeApp(responder) {
  const keys = new Map();
  const seen = [];
  const requests = [];
  async function respond(request) {
    seen.push(request.action);
    const payload = JSON.parse(request.payload);
    requests.push({ action: request.action, payload });
    if (request.action === 'associate') keys.set(request.clientID, payload.key);
    const stored = keys.get(request.clientID);
    if (!stored) return { error: 'unknown-client' };
    const key = base64ToBytes(stored);
    const expected = await signRequest(key, request.action, request.clientID, payload,
      { nonce: request.nonce, timestamp: request.timestamp });
    if (expected.mac !== request.mac) return { error: 'bad-mac' };
    const value = request.action === 'associate'
      ? { clientID: request.clientID }
      : (responder ? responder(request.action, payload) : { state: 'unlocked' });
    if (value?.error) return value;
    const result = JSON.stringify(value);
    const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(request.nonce, result)));
    return { payload: result, mac: bytesToBase64(new Uint8Array(mac)) };
  }
  return { keys, seen, requests, respond };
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
  send.listener = listener;
  return send;
}

function browser(app, local = area(), session = area(), tabs = new Map()) {
  return {
    storage: { local, session },
    tabs: { get: async (id) => tabs.get(id) },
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

test('popup routes list and copy through least-privilege native actions without touching browser clipboard', async () => {
  const id = '11111111-1111-4111-8111-111111111111';
  const app = fakeApp((action, payload) => {
    if (action === 'list-logins') {
      return { logins: [{ id, title: 'Bank', username: 'alice', hasTOTP: true }] };
    }
    if (action === 'copy-secret') {
      return { copied: true, clearAfterSeconds: 90 };
    }
    if (action === 'generate-password') {
      return { password: 'generated-strong-pw' };
    }
    if (action === 'get-login') {
      return { id: payload.id, title: 'Bank', username: 'alice', password: 'pw', hasTOTP: true };
    }
    return { state: 'unlocked' };
  });
  const tabs = new Map([[7, { id: 7, url: 'https://bank.example/login' }]]);
  const send = await startWorker(browser(app, area(), area(), tabs));
  assert.equal((await send({ type: 'associate' })).ok, true);

  const listed = await send({ type: 'popup-list', tabId: 7 });
  assert.deepEqual(listed, {
    ok: true,
    result: { url: 'https://bank.example/login', logins: [{ id, title: 'Bank', username: 'alice', hasTOTP: true }] },
  });
  assert.equal('password' in listed.result.logins[0], false);

  for (const field of ['username', 'password', 'totp']) {
    const copied = await send({ type: 'popup-copy', tabId: 7, id, field });
    assert.deepEqual(copied, { ok: true, result: { copied: true, clearAfterSeconds: 90 } });
  }
  assert.deepEqual(await send({ type: 'popup-copy', tabId: 7, id, field: 'notes' }), { ok: false, error: 'bad-request' });

  const generated = await send({ type: 'generate', copy: true });
  assert.deepEqual(generated, { ok: true, result: { password: 'generated-strong-pw' } });

  assert.deepEqual(app.requests.slice(1), [
    { action: 'list-logins', payload: { url: 'https://bank.example/login' } },
    { action: 'copy-secret', payload: { id, url: 'https://bank.example/login', field: 'username' } },
    { action: 'copy-secret', payload: { id, url: 'https://bank.example/login', field: 'password' } },
    { action: 'copy-secret', payload: { id, url: 'https://bank.example/login', field: 'totp' } },
    { action: 'generate-password', payload: { copy: true } },
  ]);
  assert.equal(app.seen.includes('get-logins'), false);
});

test('content scripts are blocked from popup-copy, popup-list, and clipboard writes via generate', async () => {
  const id = '22222222-2222-4222-8222-222222222222';
  const app = fakeApp((action, payload) => {
    if (action === 'list-logins') return { logins: [{ id, title: 'App', username: 'bob', hasTOTP: false }] };
    if (action === 'get-login') return { id: payload.id, title: 'App', username: 'bob', password: 'secret', hasTOTP: false };
    if (action === 'generate-password') return { password: 'generated-for-form' };
    return { state: 'unlocked' };
  });
  const tabs = new Map([[1, { id: 1, url: 'https://app.example/login' }]]);
  const send = await startWorker(browser(app, area(), area(), tabs));
  assert.equal((await send({ type: 'associate' })).ok, true);

  const page = { id: 'ext', tab: { id: 1, url: 'https://app.example/login' }, frameId: 0, url: 'https://app.example/login' };

  // Popup-only messages from a content script are ignored synchronously and never reach the native app.
  for (const blocked of [
    { type: 'popup-copy', tabId: 1, id, field: 'password' },
    { type: 'popup-list', tabId: 1 },
    { type: 'popup-fill', tabId: 1, id },
  ]) {
    let called = false;
    assert.equal(send.listener(blocked, page, () => { called = true; }), false);
    assert.equal(called, false);
  }
  assert.deepEqual(app.seen, ['associate']);

  // Content scripts may generate a password to fill a form, but `copy: true` is stripped so they cannot write the clipboard.
  const gen = await send({ type: 'generate', length: 24, copy: true }, page);
  assert.deepEqual(gen, { ok: true, result: { password: 'generated-for-form' } });

  // Content script list + credentials use least-privilege list-logins + get-login rather than bulk get-logins.
  const list = await send({ type: 'list' }, page);
  assert.deepEqual(list, { ok: true, result: { logins: [{ id, title: 'App', username: 'bob', hasTOTP: false }] } });
  const creds = await send({ type: 'credentials', id }, page);
  assert.deepEqual(creds, { ok: true, result: { username: 'bob', password: 'secret' } });

  assert.deepEqual(app.requests.slice(1), [
    { action: 'generate-password', payload: { length: 24 } },
    { action: 'list-logins', payload: { url: 'https://app.example/login' } },
    { action: 'get-login', payload: { id, url: 'https://app.example/login' } },
  ]);
  assert.equal(app.seen.includes('get-logins'), false);
});
