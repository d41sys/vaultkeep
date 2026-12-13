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
  return (message, sender = { id: chrome.runtime.id }) => new Promise((resolve) => {
    assert.equal(listener(message, sender, resolve), true);
  });
}

function browser(app, local = area(), session = area(), extras = {}) {
  return {
    storage: { local, session },
    runtime: {
      id: 'ext',
      onInstalled: { addListener() {} },
      sendNativeMessage: (_host, request) => app.respond(request),
      ...(extras.runtime ?? {}),
    },
    ...(extras.tabs ? { tabs: extras.tabs } : {}),
    ...(extras.scripting ? { scripting: extras.scripting } : {}),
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

test('popup-fill checks top frame response.ok and falls back to same-origin iframes while rejecting cross-origin iframes', async () => {
  const app = fakeApp();
  const sentFrames = [];
  const injectedFrames = [];
  let frame7Injected = false;
  let allFramesCalls = 0;

  const chrome = browser(app, area(), area(), {
    tabs: {
      get: async (tabId) => ({ id: tabId, url: 'https://app.example.com/login' }),
      sendMessage: async (_tabId, message, { frameId }) => {
        sentFrames.push({ frameId, message });
        if (frameId === 0) return { ok: false, error: 'no-fields' };
        if (frameId === 7) {
          if (!frame7Injected) throw new Error('Receiving end does not exist.');
          return { ok: true };
        }
        throw new Error(`unexpected frame ${frameId}`);
      },
    },
    scripting: {
      executeScript: async ({ target, files, func }) => {
        if (target.allFrames && typeof func === 'function') {
          allFramesCalls++;
          return [
            { frameId: 0, result: 'https://app.example.com' },
            { frameId: 5, result: 'https://evil.other.example' },
            { frameId: 7, result: 'https://app.example.com' },
            { frameId: 9, result: 'http://app.example.com' }, // scheme mismatch -> different origin
          ];
        }
        if (files && target.frameIds) {
          injectedFrames.push(...target.frameIds);
          if (target.frameIds.includes(7)) frame7Injected = true;
          return [];
        }
        throw new Error('unexpected executeScript call');
      },
    },
  });

  const send = await startWorker(chrome);
  const res = await send({ type: 'popup-fill', tabId: 42, id: 'cred-1' });
  assert.deepEqual(res, { ok: true, result: {} });
  assert.equal(allFramesCalls, 1);
  assert.deepEqual(sentFrames.map((s) => s.frameId), [0, 7, 7]);
  assert.deepEqual(injectedFrames, [7]);
});

test('popup-fill never touches cross-origin iframes and returns no-fields when no same-origin frame matches', async () => {
  const app = fakeApp();
  const sentFrames = [];

  const chrome = browser(app, area(), area(), {
    tabs: {
      get: async (tabId) => ({ id: tabId, url: 'https://bank.example/signin' }),
      sendMessage: async (_tabId, _message, { frameId }) => {
        sentFrames.push(frameId);
        if (frameId === 0) return { ok: false, error: 'no-fields' };
        throw new Error(`cross-origin frame ${frameId} must never be messaged`);
      },
    },
    scripting: {
      executeScript: async ({ target, func }) => {
        if (target.allFrames && typeof func === 'function') {
          return [
            { frameId: 0, result: 'https://bank.example' },
            { frameId: 11, result: 'https://tracker.example' },
            { frameId: 12, result: 'https://sub.bank.example' },
          ];
        }
        throw new Error('should not inject into cross-origin frames');
      },
    },
  });

  const send = await startWorker(chrome);
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 10, id: 'cred-1' }), { ok: false, error: 'no-fields' });
  assert.deepEqual(sentFrames, [0]);
});

test('popup-fill returns immediately on top-frame ok and propagates non-empty errors or unsupported pages', async () => {
  const app = fakeApp();
  let allFramesCalled = false;

  const chromeOK = browser(app, area(), area(), {
    tabs: {
      get: async (tabId) => ({ id: tabId, url: 'https://example.com/' }),
      sendMessage: async () => ({ ok: true }),
    },
    scripting: {
      executeScript: async () => { allFramesCalled = true; return []; },
    },
  });
  let send = await startWorker(chromeOK);
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 1, id: 'cred-1' }), { ok: true, result: {} });
  assert.equal(allFramesCalled, false);

  const chromeLocked = browser(app, area(), area(), {
    tabs: {
      get: async (tabId) => ({ id: tabId, url: 'https://example.com/' }),
      sendMessage: async () => ({ ok: false, error: 'locked' }),
    },
    scripting: {
      executeScript: async () => [{ frameId: 0, result: 'https://example.com' }],
    },
  });
  send = await startWorker(chromeLocked);
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 1, id: 'cred-1' }), { ok: false, error: 'locked' });

  const chromeUnsupported = browser(app, area(), area(), {
    tabs: {
      get: async (tabId) => ({ id: tabId, url: 'chrome://settings' }),
      sendMessage: async () => { throw new Error('should not message unsupported tab'); },
    },
  });
  send = await startWorker(chromeUnsupported);
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 1, id: 'cred-1' }), { ok: false, error: 'unsupported-page' });
});

test('native messaging disconnects map to distinct host-not-installed, host-exited, and native-error codes', async () => {
  const cases = [
    ['Specified native messaging host not found.', 'host-not-installed'],
    ['Access to the specified native messaging host is forbidden.', 'host-not-installed'],
    ['Native host has exited.', 'host-exited'],
    ['Error when communicating with the native messaging host.', 'native-error'],
  ];

  for (const [message, expectedCode] of cases) {
    const app = fakeApp();
    const chrome = browser(app, area(), area(), {
      runtime: {
        sendNativeMessage: async () => { throw new Error(message); },
      },
    });
    const send = await startWorker(chrome);
    assert.deepEqual(await send({ type: 'associate' }), { ok: false, error: expectedCode });
  }
});
