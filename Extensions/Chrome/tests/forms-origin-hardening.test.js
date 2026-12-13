import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import { parseWebURL, isWebURL, sameOrigin, resolveFrameURL } from '../lib/origin.js';
import { base64ToBytes, bytesToBase64, canonicalResponse, signRequest } from '../lib/protocol.js';
import forms from '../lib/forms.js';

const field = (props) => ({
  type: 'text', name: '', id: '', autocomplete: '', placeholder: '', ariaLabel: '', label: '',
  maxLength: -1, inputMode: '', visible: true, disabled: false, readOnly: false, ...props,
});

// MARK: lib/origin.js

test('parseWebURL and isWebURL accept valid web URLs including IPv6, ports, punycode, and path @', () => {
  const ipv6 = parseWebURL('https://[::1]:8443/login');
  assert.equal(ipv6?.origin, 'https://[::1]:8443');

  const puny = parseWebURL('https://xn--bcher-kva.example/auth');
  assert.equal(puny?.hostname, 'xn--bcher-kva.example');

  const withAtInPath = parseWebURL('https://bank.example/@alice?email=alice@example.com#section@1');
  assert.equal(withAtInPath?.origin, 'https://bank.example');

  assert.equal(isWebURL('http://localhost:3000/signin'), true);
  assert.equal(isWebURL('HTTPS://EXAMPLE.COM/'), true);
});

test('sameOrigin handles explicit vs default ports and distinct ports', () => {
  assert.equal(sameOrigin('https://example.com:443/a', 'https://example.com/b'), true);
  assert.equal(sameOrigin('http://example.com:80/a', 'http://example.com/b'), true);
  assert.equal(sameOrigin('https://example.com:8443/a', 'https://example.com/b'), false);
  assert.equal(sameOrigin('https://[::1]:8443/a', 'https://[::1]:8443/b'), true);
  assert.equal(sameOrigin('https://[::1]:8443/a', 'https://[::1]:9443/b'), false);
  assert.equal(sameOrigin('https://example.com/', 'http://example.com/'), false);
  assert.equal(sameOrigin('https://:@example.com/', 'https://example.com/'), false);
});

test('parseWebURL rejects raw userinfo, control chars, malformed authorities, and non-web schemes', () => {
  const rejected = [
    null,
    undefined,
    '',
    123,
    'https://:@bank.example/',
    'https://@bank.example/',
    'https://evil.com@bank.example/login',
    'https://user:pass@bank.example/login',
    'https:////:@bank.example/',
    'https::@bank.example/?x=://y',
    'https:@bank.example/?x=://y',
    'https:/:@bank.example/?x=://y',
    'https:\\:@bank.example/?x=://y',
    'https:https://bank.example/',
    ' https://bank.example/',
    'https://bank.example/ ',
    'https://evil.com\\@bank.example/',
    'https://bank.example\\login',
    'https://example.com/\r\nSet-Cookie: a=1',
    'https://example.com/login\n',
    'https://example.com/login\0',
    'https://example.com/\t',
    'https://example.com/\u007F',
    'file:///etc/passwd',
    'data:text/html,<input type=password>',
    'about:blank',
    'javascript:alert(1)',
    'blob:https://example.com/550e8400-e29b-41d4-a716-446655440000',
    'chrome://settings',
    'chrome-extension://abcdefghijklmnopabcdefghijklmnop/popup.html',
  ];
  for (const raw of rejected) {
    assert.equal(parseWebURL(raw), null, `expected parseWebURL(${JSON.stringify(raw)}) to return null`);
    assert.equal(isWebURL(raw), false, `expected isWebURL(${JSON.stringify(raw)}) to return false`);
  }
});

test('resolveFrameURL validates tab, URL, opaque/mismatched origin, frameId, and subframe top origin', () => {
  // Valid top frame with explicit origin.
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login', origin: 'https://example.com' }),
    { ok: true, url: 'https://example.com/login' },
  );

  // Valid top frame with omitted sender.origin (backwards-compatible fallback).
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login' }),
    { ok: true, url: 'https://example.com/login' },
  );

  // Valid same-origin subframe.
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com:443/app' }, frameId: 2, url: 'https://example.com/frame', origin: 'https://example.com' }),
    { ok: true, url: 'https://example.com/frame' },
  );

  // Missing tab or non-web URL -> unsupported-page.
  assert.deepEqual(resolveFrameURL(null), { ok: false, error: 'unsupported-page' });
  assert.deepEqual(resolveFrameURL({ frameId: 0, url: 'https://example.com/' }), { ok: false, error: 'unsupported-page' });
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'chrome://settings' }, frameId: 0, url: 'chrome://settings' }),
    { ok: false, error: 'unsupported-page' },
  );
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://bank.example/' }, frameId: 0, url: 'https://:@bank.example/' }),
    { ok: false, error: 'unsupported-page' },
  );

  // Opaque/sandboxed origin rejected on both top document and same-URL subframe.
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/', origin: 'null' }),
    { ok: false, error: 'cross-origin-frame' },
  );
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: 3, url: 'https://example.com/inner', origin: 'null' }),
    { ok: false, error: 'cross-origin-frame' },
  );
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/', origin: 'https://other.example' }),
    { ok: false, error: 'cross-origin-frame' },
  );

  // Fail-closed frameId validation.
  for (const badFrameId of [undefined, null, -1, 1.5, NaN, '0']) {
    assert.deepEqual(
      resolveFrameURL({ tab: { id: 1, url: 'https://example.com/' }, frameId: badFrameId, url: 'https://example.com/' }),
      { ok: false, error: 'cross-origin-frame' },
      `expected frameId=${String(badFrameId)} to fail closed`,
    );
  }

  // Cross-origin subframe and missing/non-web tab URL rejected.
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1, url: 'https://parent.example/' }, frameId: 1, url: 'https://child.example/login', origin: 'https://child.example' }),
    { ok: false, error: 'cross-origin-frame' },
  );
  assert.deepEqual(
    resolveFrameURL({ tab: { id: 1 }, frameId: 1, url: 'https://child.example/login', origin: 'https://child.example' }),
    { ok: false, error: 'cross-origin-frame' },
  );
});

// MARK: background.js IPC hardening

function area(initial = {}) {
  const data = { ...initial };
  const pick = (keys) => Object.fromEntries([keys].flat().filter((k) => k in data).map((k) => [k, data[k]]));
  return {
    data,
    get: async (keys) => pick(keys),
    set: async (items) => { Object.assign(data, items); },
    remove: async (keys) => { for (const k of [keys].flat()) delete data[k]; },
  };
}

function fakeApp() {
  const keys = new Map();
  const requests = [];
  async function respond(request) {
    const payload = JSON.parse(request.payload);
    requests.push({ action: request.action, payload });
    if (request.action === 'associate') keys.set(request.clientID, payload.key);
    const stored = keys.get(request.clientID);
    if (!stored) return { error: 'unknown-client' };
    const key = base64ToBytes(stored);
    const expected = await signRequest(key, request.action, request.clientID, payload,
      { nonce: request.nonce, timestamp: request.timestamp });
    if (expected.mac !== request.mac) return { error: 'bad-mac' };
    let body = { state: 'unlocked' };
    if (request.action === 'associate') body = { clientID: request.clientID };
    else if (request.action === 'get-logins') {
      body = { logins: [{ id: 'item-1', title: 'Example', username: 'alice', password: 'secret-value', hasTOTP: true }] };
    } else if (request.action === 'get-totp') body = { code: '123456', remaining: 25 };
    else if (request.action === 'generate-password') body = { password: 'x'.repeat(payload.length ?? 20) };
    const result = JSON.stringify(body);
    const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(request.nonce, result)));
    return { payload: result, mac: bytesToBase64(new Uint8Array(mac)) };
  }
  return { requests, respond };
}

let workerSeq = 0;

async function startAssociatedWorker({ tabs = new Map() } = {}) {
  const app = fakeApp();
  const tabCalls = [];
  let listener;
  const chromeMock = {
    storage: { local: area(), session: area() },
    tabs: {
      get: async (tabId) => {
        tabCalls.push({ op: 'get', tabId });
        const tab = tabs.get(tabId);
        if (!tab) throw new Error('no tab');
        return tab;
      },
      sendMessage: async (tabId, message, opts) => {
        tabCalls.push({ op: 'sendMessage', tabId, message, opts });
        return { ok: true };
      },
    },
    scripting: {
      executeScript: async () => {},
    },
    runtime: {
      id: 'ext',
      onInstalled: { addListener() {} },
      onMessage: { addListener: (l) => { listener = l; } },
      sendNativeMessage: (_host, request) => app.respond(request),
    },
  };
  globalThis.chrome = chromeMock;
  await import(`../background.js?hardening=${++workerSeq}`);

  const sendRaw = (message, sender = { id: 'ext' }) => {
    let response;
    const handled = listener(message, sender, (r) => { response = r; });
    return { handled, response };
  };
  const send = (message, sender = { id: 'ext' }) => new Promise((resolve) => {
    assert.equal(listener(message, sender, resolve), true);
  });

  assert.equal((await send({ type: 'associate' })).ok, true);
  app.requests.length = 0;
  return { app, tabCalls, send, sendRaw };
}

test('background ignores prototype-chain message types and non-string types', async () => {
  const { sendRaw } = await startAssociatedWorker();
  for (const type of ['toString', 'constructor', '__proto__', 'valueOf', 'hasOwnProperty', 42, null, undefined]) {
    assert.equal(sendRaw({ type }).handled, false, `expected type=${String(type)} to be ignored`);
  }
  assert.equal(sendRaw(null).handled, false);
});

test('popup-secret fails closed on omitted or invalid field and allows only username or password', async () => {
  const tabs = new Map([[7, { id: 7, url: 'https://example.com/login' }]]);
  const { app, send } = await startAssociatedWorker({ tabs });

  for (const badField of [undefined, null, '', 'totp', 'notes', 'PASSWORD']) {
    const res = await send({ type: 'popup-secret', tabId: 7, id: 'item-1', field: badField });
    assert.deepEqual(res, { ok: false, error: 'bad-request' }, `expected field=${String(badField)} to fail closed`);
  }
  assert.equal(app.requests.length, 0);

  assert.deepEqual(
    await send({ type: 'popup-secret', tabId: 7, id: 'item-1', field: 'username' }),
    { ok: true, result: { value: 'alice' } },
  );
  assert.deepEqual(
    await send({ type: 'popup-secret', tabId: 7, id: 'item-1', field: 'password' }),
    { ok: true, result: { value: 'secret-value' } },
  );
});

test('background validates tabId and id across popup and content handlers', async () => {
  const tabs = new Map([[5, { id: 5, url: 'https://example.com/' }]]);
  const { app, tabCalls, send } = await startAssociatedWorker({ tabs });
  const page = { id: 'ext', tab: { id: 5, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/login', origin: 'https://example.com' };

  for (const badTabId of [undefined, null, -1, 1.5, NaN, '5']) {
    assert.deepEqual(await send({ type: 'popup-list', tabId: badTabId }), { ok: false, error: 'bad-request' });
    assert.deepEqual(await send({ type: 'popup-fill', tabId: badTabId, id: 'item-1' }), { ok: false, error: 'bad-request' });
  }
  assert.equal(tabCalls.length, 0);

  for (const badId of [undefined, null, '', '   ', 123]) {
    assert.deepEqual(await send({ type: 'popup-secret', tabId: 5, id: badId, field: 'password' }), { ok: false, error: 'bad-request' });
    assert.deepEqual(await send({ type: 'popup-totp', tabId: 5, id: badId }), { ok: false, error: 'bad-request' });
    assert.deepEqual(await send({ type: 'popup-fill', tabId: 5, id: badId }), { ok: false, error: 'bad-request' });
    assert.deepEqual(await send({ type: 'credentials', id: badId }, page), { ok: false, error: 'bad-request' });
    assert.deepEqual(await send({ type: 'totp', id: badId }, page), { ok: false, error: 'bad-request' });
  }
  assert.equal(tabCalls.length, 0);
  assert.equal(app.requests.length, 0);

  // Valid popup-fill reaches chrome.tabs.sendMessage with frameId 0.
  assert.deepEqual(await send({ type: 'popup-fill', tabId: 5, id: 'item-1' }), { ok: true, result: {} });
  assert.equal(tabCalls.length, 1);
  assert.deepEqual(tabCalls[0], { op: 'sendMessage', tabId: 5, message: { type: 'fill-request', id: 'item-1' }, opts: { frameId: 0 } });
});

test('popup-list canonicalizes tab URL via parseWebURL().href and rejects malformed tab URLs', async () => {
  const tabs = new Map([
    [10, { id: 10, url: 'HTTPS://EXAMPLE.COM:443/login' }],
    [11, { id: 11, url: 'https://evil.com\\@bank.example/' }],
  ]);
  const { app, send } = await startAssociatedWorker({ tabs });

  const okRes = await send({ type: 'popup-list', tabId: 10 });
  assert.equal(okRes.ok, true);
  assert.equal(okRes.result.url, 'https://example.com/login');
  assert.equal(app.requests[0].payload.url, 'https://example.com/login');

  assert.deepEqual(await send({ type: 'popup-list', tabId: 11 }), { ok: false, error: 'unsupported-page' });
});

test('generate validates length bounds and enforces frameURL for content-script senders', async () => {
  const { app, send } = await startAssociatedWorker();

  // Popup: invalid lengths rejected.
  for (const badLen of [0, -8, 7, 129, 16.5, '24', null, NaN]) {
    assert.deepEqual(await send({ type: 'generate', length: badLen }), { ok: false, error: 'bad-request' });
  }
  assert.equal(app.requests.length, 0);

  // Popup: omitted length and valid boundary lengths succeed.
  assert.equal((await send({ type: 'generate' })).ok, true);
  assert.equal((await send({ type: 'generate', length: 8 })).ok, true);
  assert.equal((await send({ type: 'generate', length: 128 })).ok, true);

  // Content script from sandboxed / cross-origin / non-web frame is blocked.
  const sandboxed = { id: 'ext', tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/', origin: 'null' };
  assert.deepEqual(await send({ type: 'generate' }, sandboxed), { ok: false, error: 'cross-origin-frame' });

  const crossOrigin = { id: 'ext', tab: { id: 1, url: 'https://top.example/' }, frameId: 2, url: 'https://evil.example/', origin: 'https://evil.example' };
  assert.deepEqual(await send({ type: 'generate' }, crossOrigin), { ok: false, error: 'cross-origin-frame' });

  const nonWeb = { id: 'ext', tab: { id: 1, url: 'chrome://settings' }, frameId: 0, url: 'chrome://settings' };
  assert.deepEqual(await send({ type: 'generate' }, nonWeb), { ok: false, error: 'unsupported-page' });

  // Valid content script frame succeeds.
  const validPage = { id: 'ext', tab: { id: 1, url: 'https://example.com/' }, frameId: 0, url: 'https://example.com/signup', origin: 'https://example.com' };
  assert.equal((await send({ type: 'generate', length: 24 }, validPage)).ok, true);
});

// MARK: lib/forms.js hardening

test('OTP classifier rejects payment CVV/CSC and non-OTP autocomplete tokens while supporting camelCase and acronyms', () => {
  // Payment CVV / security code variants rejected.
  assert.equal(forms.otpScore(field({ name: 'security_code', autocomplete: 'cc-csc', maxLength: 4, inputMode: 'numeric' })), 0);
  assert.equal(forms.isOTPField(field({ name: 'security_code', autocomplete: 'cc-csc', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'cvv', label: 'Security code', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'cardCVC', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'card_security_code', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'csc', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'cvn', maxLength: 4, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'credit_card_code', maxLength: 6, inputMode: 'numeric' })), false);
  assert.equal(forms.isOTPField(field({ name: 'expiryCode', maxLength: 4, inputMode: 'numeric' })), false);

  // NON_OTP_AUTOCOMPLETE tokens return 0.
  for (const ac of ['cc-csc', 'cc-number', 'cc-exp', 'cc-exp-month', 'cc-exp-year', 'postal-code', 'tel', 'tel-national', 'street-address', 'bday-year', 'bday-day']) {
    assert.equal(forms.otpScore(field({ name: 'otp', autocomplete: ac, maxLength: 6, inputMode: 'numeric' })), 0, `expected autocomplete=${ac} to score 0`);
  }

  // CamelCase, acronyms, and pass code variants recognized.
  assert.equal(forms.isOTPField(field({ name: 'otpCode', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ name: 'mfaCode', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ name: 'totpInput', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ name: 'OTPToken', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ name: '2FACode', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ name: 'passCode', maxLength: 6 })), true);
  assert.equal(forms.isOTPField(field({ label: 'Pass code', maxLength: 6 })), true);
  // Word-bounded cvv/cvc/csc/cvn does not suppress unrelated tokens containing "csc".
  assert.equal(forms.isOTPField(field({ name: 'cascadeOtp', maxLength: 6 })), true);
});

test('usernameScore rejects payment/profile autocomplete and camelCase non-username fields while preserving autocomplete=username', () => {
  for (const ac of [
    'cc-number', 'cc-csc', 'cc-name', 'cc-exp',
    'given-name', 'family-name', 'additional-name',
    'street-address', 'address-line1', 'address-line2',
    'postal-code', 'organization', 'one-time-code',
  ]) {
    assert.equal(forms.usernameScore(field({ name: 'account', autocomplete: ac })), 0, `expected autocomplete=${ac} to score 0`);
  }

  // Explicit username token wins even if combined with section token.
  assert.equal(forms.usernameScore(field({ autocomplete: 'section-login username' })), 6);

  // CamelCase profile identifiers split cleanly and match NOT_USERNAME_HINT.
  assert.equal(forms.usernameScore(field({ name: 'firstName' })), 0);
  assert.equal(forms.usernameScore(field({ name: 'lastName' })), 0);
  assert.equal(forms.usernameScore(field({ name: 'postalCode' })), 0);

  // In a checkout-plus-login page, profile fields are not chosen as username.
  const c = forms.classify([
    field({ name: 'firstName', autocomplete: 'given-name' }),
    field({ name: 'cardNumber', autocomplete: 'cc-number' }),
    field({ type: 'password', name: 'password' }),
  ]);
  assert.equal(c.username, -1);
});

test('2-field password truth table distinguishes change-password from sign-up and splits camelCase old password', () => {
  // [Password, New password] -> [false, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', label: 'Password' }),
      field({ type: 'password', label: 'New password' }),
    ]).newPasswords,
    [false, true],
  );

  // [Password, autocomplete="new-password"] -> [false, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', name: 'password' }),
      field({ type: 'password', autocomplete: 'new-password' }),
    ]).newPasswords,
    [false, true],
  );

  // [Password, Confirm password] -> [true, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', label: 'Password' }),
      field({ type: 'password', label: 'Confirm password' }),
    ]).newPasswords,
    [true, true],
  );

  // [Password, Confirm new password] -> [true, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', label: 'Password' }),
      field({ type: 'password', label: 'Confirm new password' }),
    ]).newPasswords,
    [true, true],
  );

  // [Password, Re enter password] -> [true, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', label: 'Password' }),
      field({ type: 'password', label: 'Re enter password' }),
    ]).newPasswords,
    [true, true],
  );

  // CamelCase userOldPassword recognized as current password -> [false, true]
  assert.deepEqual(
    forms.classify([
      field({ type: 'password', name: 'userOldPassword' }),
      field({ type: 'password', name: 'userPassword' }),
    ]).newPasswords,
    [false, true],
  );
});

test('submittedPassword returns null when filled new-password fields disagree', () => {
  assert.equal(forms.submittedPassword([
    { value: 'new-one', isNew: true },
    { value: 'new-two', isNew: true },
  ]), null);
  assert.equal(forms.submittedPassword([
    { value: 'old', isNew: false },
    { value: 'new-one', isNew: true },
    { value: 'new-two', isNew: true },
  ]), null);
  assert.equal(forms.submittedPassword([
    { value: 'new-one', isNew: true },
    { value: 'new-one', isNew: true },
  ]), 'new-one');
  assert.equal(forms.submittedPassword([
    { value: 'new-one', isNew: true },
    { value: '', isNew: true },
  ]), 'new-one');
});

test('classify skips disabled and readOnly fields while keeping active field indices', () => {
  const c = forms.classify([
    field({ type: 'email', name: 'email', disabled: true }),
    field({ type: 'email', name: 'login_email', readOnly: true }),
    field({ type: 'email', name: 'active_email' }),
    field({ type: 'password', name: 'disabled_pw', disabled: true }),
    field({ type: 'password', name: 'readonly_pw', readOnly: true }),
    field({ type: 'password', name: 'active_pw' }),
    field({ name: 'otpCode', maxLength: 6, disabled: true }),
    field({ name: 'otpCode', maxLength: 6, readOnly: true }),
    field({ name: 'otpCode', maxLength: 6 }),
  ]);
  assert.deepEqual(c, {
    username: 2,
    passwords: [5],
    otp: [8],
    newPasswords: [false],
    isNewPassword: false,
  });
});

// MARK: content.js isolation and opaque-origin guard

test('content.js stays self-contained (no origin.js import) and aborts on opaque null origin', () => {
  const source = fs.readFileSync(new URL('../content.js', import.meta.url), 'utf8');
  assert.equal(source.includes('origin.js'), false);

  let touchedDocument = false;
  const sandbox = {
    globalThis: {},
    location: { origin: 'null', protocol: 'https:' },
    document: new Proxy({}, {
      get() {
        touchedDocument = true;
        throw new Error('content.js must not touch document on opaque origin');
      },
    }),
    chrome: { runtime: { onMessage: { addListener() { touchedDocument = true; } } } },
  };
  sandbox.window = sandbox;
  sandbox.window.top = sandbox;
  sandbox.globalThis = sandbox;

  vm.runInNewContext(source, sandbox);
  assert.equal(touchedDocument, false);
});
