import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  VaultKeepError, base64ToBytes, bytesToBase64, canonicalResponse, randomToken, signRequest, verifyResponse,
} from '../lib/protocol.js';

// Same vector as AuthenticationTests.macMatchesTheExtensionsSigningVector in Tests/VaultBrowserTests.
const key = base64ToBytes('AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=');
const nonce = 'AAAAAAAAAAAAAAAAAAAAAA';

async function hmac(text) {
  const k = await crypto.subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return bytesToBase64(new Uint8Array(await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(text))));
}

test('signs requests exactly like the app expects', async () => {
  const request = await signRequest(key, 'get-logins', 'client-1', { url: 'https://example.com' },
    { nonce, timestamp: 1700000000000 });
  assert.deepEqual(request, {
    action: 'get-logins',
    clientID: 'client-1',
    nonce,
    timestamp: 1700000000000,
    payload: '{"url":"https://example.com"}',
    mac: 'JH8T02rx9bisCJg+f31OybqC4+Czuaxv+kI9y/DSaVc=',
  });
});

test('accepts a response signed by the app for this nonce', async () => {
  const response = { payload: '{"state":"unlocked"}', mac: 'aZyLccsxWm9iGE0ABfNuMPsWt5U+jO3xzf4Q+e6SmXY=' };
  assert.deepEqual(await verifyResponse(key, nonce, response), { state: 'unlocked' });
});

test('rejects responses for another nonce, with a tampered payload, or a wrong key', async () => {
  const payload = '{"logins":[]}';
  const response = { payload, mac: await hmac(canonicalResponse(nonce, payload)) };
  assert.deepEqual(await verifyResponse(key, nonce, response), { logins: [] });
  await assert.rejects(verifyResponse(key, 'BBBBBBBBBBBBBBBBBBBBBB', response), { code: 'bad-mac' });
  await assert.rejects(verifyResponse(key, nonce, { ...response, payload: '{"logins":[{}]}' }), { code: 'bad-mac' });
  await assert.rejects(verifyResponse(new Uint8Array(32), nonce, response), { code: 'bad-mac' });
  await assert.rejects(verifyResponse(key, nonce, { ...response, mac: '***' }), { code: 'bad-mac' });
});

test('surfaces app errors as VaultKeepError codes', async () => {
  await assert.rejects(verifyResponse(key, nonce, { error: 'app-not-running' }),
    (e) => e instanceof VaultKeepError && e.code === 'app-not-running');
  await assert.rejects(verifyResponse(key, nonce, undefined), { code: 'bad-response' });
});

test('rejects malformed JSON payload even after a valid MAC as VaultKeepError bad-response', async () => {
  for (const payload of ['{not valid json', '', '{']) {
    const response = { payload, mac: await hmac(canonicalResponse(nonce, payload)) };
    await assert.rejects(verifyResponse(key, nonce, response),
      (e) => e instanceof VaultKeepError && e.code === 'bad-response');
  }
});

test('random tokens are base64url and satisfy the app length limits', () => {
  const a = randomToken(18);
  const b = randomToken(18);
  assert.match(a, /^[A-Za-z0-9_-]{24}$/);
  assert.notEqual(a, b);
  assert.match(randomToken(16), /^[A-Za-z0-9_-]{22}$/);
});
