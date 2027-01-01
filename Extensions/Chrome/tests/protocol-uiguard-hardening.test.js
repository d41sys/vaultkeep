import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import {
  VaultKeepError,
  base64ToBytes,
  bytesToBase64,
  canonicalRequest,
  canonicalResponse,
  randomToken,
  signRequest,
  verifyResponse,
} from '../lib/protocol.js';
import guard from '../lib/ui-guard.js';

const validKey = base64ToBytes('AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=');
const validNonce = 'AAAAAAAAAAAAAAAAAAAAAA';

async function signPayload(payload, { key = validKey, nonce = validNonce } = {}) {
  const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const mac = await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(canonicalResponse(nonce, payload)));
  return { payload, mac: bytesToBase64(new Uint8Array(mac)) };
}

function assertVaultKeepError(code) {
  return (error) => error instanceof VaultKeepError && error.code === code;
}

// MARK: protocol.js hardening

test('randomToken rejects non-integer, non-positive, and oversized byte counts', () => {
  for (const bad of [0, -1, -16, 1025, 1.5, NaN, Infinity, -Infinity, '16', null, undefined, {}, true]) {
    assert.throws(() => randomToken(bad), RangeError, `expected RangeError for ${String(bad)}`);
  }
  assert.match(randomToken(1), /^[A-Za-z0-9_-]{2}$/);
  assert.match(randomToken(1024), /^[A-Za-z0-9_-]+$/);
});

test('canonicalRequest and canonicalResponse block HMAC delimiter smuggling and invalid field types', () => {
  const base = {
    action: 'get-logins',
    clientID: 'client-1',
    nonce: validNonce,
    timestamp: 1700000000000,
    payload: '{"url":"https://example.com"}',
  };

  for (const badReq of [null, undefined, [], 'req', 42]) {
    assert.throws(() => canonicalRequest(badReq), TypeError);
  }

  for (const field of ['action', 'clientID', 'nonce']) {
    for (const smuggled of ['a\nb', 'a\rb', 'a\0b', '\nleading', 'trailing\r', '']) {
      assert.throws(() => canonicalRequest({ ...base, [field]: smuggled }), RangeError,
        `${field} should reject ${JSON.stringify(smuggled)}`);
    }
    for (const wrongType of [null, undefined, 123, {}, []]) {
      assert.throws(() => canonicalRequest({ ...base, [field]: wrongType }), TypeError,
        `${field} should reject non-string`);
    }
  }

  // Exact delimiter-smuggling collision attempt: embedding `\n` in action to shift clientID/nonce boundaries.
  assert.throws(() => canonicalRequest({
    ...base,
    action: 'get-logins\nclient-1',
    clientID: 'other-client',
  }), RangeError);

  for (const badTs of [NaN, Infinity, -Infinity, 1.5, Number.MAX_SAFE_INTEGER + 1, Number.MIN_SAFE_INTEGER - 1]) {
    assert.throws(() => canonicalRequest({ ...base, timestamp: badTs }), RangeError);
  }
  for (const nonNumberTs of ['1700000000000', null, undefined, {}]) {
    assert.throws(() => canonicalRequest({ ...base, timestamp: nonNumberTs }), TypeError);
  }

  for (const badPayload of [undefined, null, {}, [], 42, new Uint8Array(4)]) {
    assert.throws(() => canonicalRequest({ ...base, payload: badPayload }), TypeError);
    assert.throws(() => canonicalResponse(validNonce, badPayload), TypeError);
  }

  for (const badNonce of ['a\nb', 'a\rb', 'a\0b', '']) {
    assert.throws(() => canonicalResponse(badNonce, '{}'), RangeError);
  }
  for (const wrongTypeNonce of [null, undefined, 123, {}]) {
    assert.throws(() => canonicalResponse(wrongTypeNonce, '{}'), TypeError);
  }
});

test('signRequest validates keyBytes, header fields, timestamp, and serializable payload', async () => {
  for (const nonUint8 of [null, undefined, new Array(32).fill(1), new ArrayBuffer(32), new Int8Array(32), 'x'.repeat(32)]) {
    await assert.rejects(signRequest(nonUint8, 'status', 'client-1', {}), TypeError);
  }
  for (const badLen of [0, 16, 31, 33, 64]) {
    await assert.rejects(signRequest(new Uint8Array(badLen), 'status', 'client-1', {}), RangeError);
  }

  // JSON.stringify(undefined) returns undefined; must reject with TypeError instead of signing "undefined".
  await assert.rejects(signRequest(validKey, 'status', 'client-1', undefined), TypeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', () => {}), TypeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', Symbol('s')), TypeError);

  await assert.rejects(signRequest(validKey, 'status\nextra', 'client-1', {}), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client\r1', {}), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { nonce: 'bad\0nonce' }), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { nonce: '' }), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { timestamp: NaN }), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { timestamp: Infinity }), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { timestamp: 1.25 }), RangeError);
  await assert.rejects(signRequest(validKey, 'status', 'client-1', {}, { timestamp: '1700000000000' }), TypeError);
});

test('verifyResponse throws VaultKeepError on every malformed response, nonce, key, error, MAC, and JSON path', async () => {
  const valid = await signPayload('{"state":"unlocked"}');

  // Non-object / array response -> bad-response.
  for (const badResp of [null, undefined, [], ['a'], 'string', 42, true]) {
    await assert.rejects(verifyResponse(validKey, validNonce, badResp), assertVaultKeepError('bad-response'));
  }

  // Invalid nonce argument -> bad-response.
  for (const badNonce of [undefined, null, 123, '', 'bad\nnonce', 'bad\rnonce', 'bad\0nonce']) {
    await assert.rejects(verifyResponse(validKey, badNonce, valid), assertVaultKeepError('bad-response'));
  }

  // Invalid keyBytes -> bad-mac.
  for (const badKey of [null, undefined, new Array(32).fill(1), new Int8Array(32), new Uint8Array(31), new Uint8Array(33)]) {
    await assert.rejects(verifyResponse(badKey, validNonce, valid), assertVaultKeepError('bad-mac'));
  }

  // response.error validation: non-string or empty/whitespace-only -> bad-response; valid string -> app error code.
  for (const badErr of ['', '   ', '\t\n', null, 42, true, {}, []]) {
    await assert.rejects(verifyResponse(validKey, validNonce, { error: badErr }), assertVaultKeepError('bad-response'));
  }
  await assert.rejects(verifyResponse(validKey, validNonce, { error: 'locked' }), assertVaultKeepError('locked'));

  // Missing/non-string payload -> bad-response.
  for (const badPayload of [undefined, null, 123, {}, []]) {
    await assert.rejects(verifyResponse(validKey, validNonce, { payload: badPayload, mac: valid.mac }),
      assertVaultKeepError('bad-response'));
  }

  // MAC length / encoding checks: must be canonical standard base64 decoding to exact 32 bytes.
  const mac31 = bytesToBase64(new Uint8Array(31));
  const mac33 = bytesToBase64(new Uint8Array(33));
  const unpaddedMac = valid.mac.slice(0, -1);
  const whitespaceMac = ` ${valid.mac}\n`;
  // Flip the ignored bottom 2 padding bits of the 43rd base64 character to test non-canonical encoding.
  const lastChar = valid.mac[42];
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const nonCanonicalChar = alphabet[alphabet.indexOf(lastChar) ^ 1];
  const nonCanonicalMac = valid.mac.slice(0, 42) + nonCanonicalChar + '=';

  for (const badMac of [undefined, null, 123, '', '***', mac31, mac33, unpaddedMac, whitespaceMac, nonCanonicalMac]) {
    await assert.rejects(verifyResponse(validKey, validNonce, { payload: valid.payload, mac: badMac }),
      assertVaultKeepError('bad-mac'), `expected bad-mac for ${String(badMac)}`);
  }

  // Signed malformed JSON -> bad-response.
  await assert.rejects(verifyResponse(validKey, validNonce, await signPayload('{malformed')),
    assertVaultKeepError('bad-response'));

  // Signed non-plain-object JSON values (primitives, null, arrays) -> bad-response.
  for (const nonObjectJson of ['null', '"ok"', '42', 'true', 'false', '[]', '[1,2]']) {
    await assert.rejects(verifyResponse(validKey, validNonce, await signPayload(nonObjectJson)),
      assertVaultKeepError('bad-response'), `expected bad-response for JSON ${nonObjectJson}`);
  }

  // Valid signed plain object succeeds.
  assert.deepEqual(await verifyResponse(validKey, validNonce, valid), { state: 'unlocked' });
});

// MARK: ui-guard.js hardening

const visibleStyle = {
  display: 'block',
  visibility: 'visible',
  opacity: '1',
  filter: 'none',
  clipPath: 'none',
  clip: 'auto',
  transform: 'none',
  translate: 'none',
  scale: 'none',
  rotate: 'none',
  maskImage: 'none',
  webkitMaskImage: 'none',
  mixBlendMode: 'normal',
  contentVisibility: 'visible',
  pointerEvents: 'auto',
};
const itemRect = { left: 100, top: 200, right: 340, bottom: 230, width: 240, height: 30 };
const menuRect = { left: 96, top: 196, right: 344, bottom: 300, width: 248, height: 104 };
const validViewport = { width: 1280, height: 800 };
const validClick = { x: 150, y: 215, time: 1000 };
const validShownAt = 1000 - guard.MIN_VISIBLE_MS;

function validState(overrides = {}) {
  return {
    connected: true,
    inTopLayer: true,
    topLayerChanged: false,
    styles: [visibleStyle, visibleStyle],
    rects: [itemRect, menuRect],
    viewport: validViewport,
    ...overrides,
  };
}

test('ui-guard preserves exact UMD wrapper and exported API keys', () => {
  const expectedKeys = ['MIN_VISIBLE_MS', 'MIN_SIZE', 'styleProblem', 'rectProblem', 'visibilityProblem', 'clickProblem'];
  assert.deepEqual(Object.keys(guard), expectedKeys);

  const source = fs.readFileSync(new URL('../lib/ui-guard.js', import.meta.url), 'utf8');
  const sandbox = {};
  sandbox.globalThis = sandbox;
  vm.runInNewContext(source, sandbox);
  assert.ok(sandbox.VaultKeepUIGuard);
  assert.deepEqual(Object.keys(sandbox.VaultKeepUIGuard), expectedKeys);
  assert.equal(sandbox.VaultKeepUIGuard.visibilityProblem(validState({ rects: [] })), 'no-rects');
});

test('ui-guard closes empty and non-array rects clickjacking bypass with no-rects', () => {
  for (const badRects of [[], null, undefined, {}, 'rects', 0]) {
    assert.equal(guard.visibilityProblem(validState({ rects: badRects })), 'no-rects');
    assert.equal(guard.clickProblem(validState({ rects: badRects }), validClick, validShownAt), 'no-rects');
  }
});

test('ui-guard rejects NaN, Infinity, non-number, and inverted rect and viewport coordinates', () => {
  for (const badVal of [NaN, Infinity, -Infinity, '100', null, undefined]) {
    for (const field of ['left', 'top', 'right', 'bottom', 'width', 'height']) {
      const badRect = { ...itemRect, [field]: badVal };
      assert.notEqual(guard.rectProblem(badRect, validViewport), null, `rect.${field}=${String(badVal)}`);
      assert.notEqual(guard.visibilityProblem(validState({ rects: [badRect] })), null);
    }
  }

  // Inverted or zero-area coordinates.
  const invertedRects = [
    { ...itemRect, left: 340, right: 100 },
    { ...itemRect, left: 100, right: 100 },
    { ...itemRect, top: 230, bottom: 200 },
    { ...itemRect, top: 200, bottom: 200 },
    { ...itemRect, width: 0 },
    { ...itemRect, width: -50 },
    { ...itemRect, height: 0 },
    { ...itemRect, height: -20 },
    { ...itemRect, right: itemRect.left + 4 }, // right - left < MIN_SIZE despite spoofed width
    { ...itemRect, bottom: itemRect.top + 4 }, // bottom - top < MIN_SIZE despite spoofed height
  ];
  for (const badRect of invertedRects) {
    assert.notEqual(guard.rectProblem(badRect, validViewport), null);
    assert.notEqual(guard.clickProblem(validState({ rects: [badRect] }), validClick, validShownAt), null);
  }

  // Invalid viewports.
  const badViewports = [
    null,
    undefined,
    [],
    { width: 0, height: 800 },
    { width: -10, height: 800 },
    { width: 1280, height: 0 },
    { width: 1280, height: -1 },
    { width: NaN, height: 800 },
    { width: 1280, height: NaN },
    { width: Infinity, height: 800 },
    { width: 1280, height: Infinity },
    { width: '1280', height: 800 },
  ];
  for (const viewport of badViewports) {
    assert.notEqual(guard.rectProblem(itemRect, viewport), null);
    assert.notEqual(guard.visibilityProblem(validState({ viewport })), null);
  }
});

test('ui-guard rejects non-finite click time, shownAt, and click coordinates', () => {
  for (const badTime of [NaN, Infinity, -Infinity, '1000', null, undefined, {}]) {
    assert.notEqual(guard.clickProblem(validState(), { ...validClick, time: badTime }, validShownAt), null);
    assert.notEqual(guard.clickProblem(validState(), validClick, badTime), null);
  }

  // Elapsed overflow to Infinity must fail closed.
  assert.notEqual(guard.clickProblem(validState(), { ...validClick, time: Number.MAX_VALUE }, -Number.MAX_VALUE), null);

  for (const badCoord of [NaN, Infinity, -Infinity, '150', null, undefined]) {
    assert.notEqual(guard.clickProblem(validState(), { ...validClick, x: badCoord }, validShownAt), null);
    assert.notEqual(guard.clickProblem(validState(), { ...validClick, y: badCoord }, validShownAt), null);
  }
});

test('ui-guard enforces strict opacity === 1 and rejects coerced or blank opacity values', () => {
  for (const accepted of ['1', '1.0', ' 1 ', 1]) {
    assert.equal(guard.styleProblem({ ...visibleStyle, opacity: accepted }), null, `should accept ${JSON.stringify(accepted)}`);
  }

  const rejected = [
    true,
    false,
    [1],
    ['1'],
    null,
    undefined,
    {},
    { valueOf: () => 1 },
    '',
    '   ',
    'NaN',
    'Infinity',
    '0x1',
    '0.999',
    '0.99',
    '0.5',
    '0',
    0.999,
    0,
    1.01,
    NaN,
    Infinity,
    -Infinity,
  ];
  for (const badOpacity of rejected) {
    assert.equal(guard.styleProblem({ ...visibleStyle, opacity: badOpacity }), 'opacity',
      `should reject ${String(badOpacity)}`);
  }
});

test('ui-guard fails closed without throwing on null, undefined, primitive, array, or sparse inputs', () => {
  for (const bad of [null, undefined, 0, false, 'bad', []]) {
    assert.notEqual(guard.styleProblem(bad), null);
    assert.notEqual(guard.rectProblem(bad, validViewport), null);
    assert.notEqual(guard.rectProblem(itemRect, bad), null);
    assert.notEqual(guard.visibilityProblem(bad), null);
    assert.notEqual(guard.clickProblem(bad, validClick, validShownAt), null);
    assert.notEqual(guard.clickProblem(validState(), bad, validShownAt), null);
  }

  // Non-boolean top-layer / connected flags fail closed.
  assert.equal(guard.visibilityProblem(validState({ connected: 1 })), 'detached');
  assert.equal(guard.visibilityProblem(validState({ inTopLayer: 'yes' })), 'not-top-layer');
  assert.equal(guard.visibilityProblem(validState({ topLayerChanged: undefined })), 'top-layer-changed');

  // Null / sparse elements inside styles and rects arrays fail closed without throwing.
  const sparseStyles = [visibleStyle, undefined, visibleStyle];
  delete sparseStyles[1];
  assert.notEqual(guard.visibilityProblem(validState({ styles: sparseStyles })), null);
  assert.notEqual(guard.visibilityProblem(validState({ styles: [null] })), null);
  assert.notEqual(guard.visibilityProblem(validState({ styles: null })), null);

  const sparseRects = [itemRect, undefined, menuRect];
  delete sparseRects[1];
  assert.notEqual(guard.visibilityProblem(validState({ rects: sparseRects })), null);
  assert.notEqual(guard.clickProblem(validState({ rects: sparseRects }), validClick, validShownAt), null);
  assert.notEqual(guard.visibilityProblem(validState({ rects: [itemRect, null] })), null);
});
