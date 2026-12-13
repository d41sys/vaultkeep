// Wire protocol shared with the VaultKeep app (Sources/VaultBrowser/Messages.swift). Pure functions on top of
// WebCrypto, so they run unchanged in the service worker and under `node --test`.

export const HOST_NAME = 'dev.vaultkeep.browser';
export const PROTOCOL_TAG = 'vaultkeep-browser-v1';

/** Error carrying one of the app's error codes (`locked`, `app-not-running`, ...) or a local one. */
export class VaultKeepError extends Error {
  constructor(code) {
    super(code);
    this.name = 'VaultKeepError';
    this.code = code;
  }
}

export function bytesToBase64(bytes) {
  let binary = '';
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary);
}

export function base64ToBytes(text) {
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

/** base64url without padding of `byteCount` random bytes. */
export function randomToken(byteCount) {
  return bytesToBase64(crypto.getRandomValues(new Uint8Array(byteCount)))
    .replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

export function canonicalRequest({ action, clientID, nonce, timestamp, payload }) {
  return [PROTOCOL_TAG, 'request', action, clientID, nonce, String(timestamp), payload].join('\n');
}

export function canonicalResponse(nonce, payload) {
  return [PROTOCOL_TAG, 'response', nonce, payload].join('\n');
}

function importKey(keyBytes, usage) {
  return crypto.subtle.importKey('raw', keyBytes, { name: 'HMAC', hash: 'SHA-256' }, false, [usage]);
}

/**
 * Builds a signed request. `payload` is an object; it travels as JSON text so the MAC covers exact bytes.
 * `nonce` and `timestamp` (ms) are generated unless given.
 */
export async function signRequest(keyBytes, action, clientID, payload,
                                  { nonce = randomToken(18), timestamp = Date.now() } = {}) {
  const request = { action, clientID, nonce, timestamp, payload: JSON.stringify(payload) };
  const key = await importKey(keyBytes, 'sign');
  const mac = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(canonicalRequest(request)));
  return { ...request, mac: bytesToBase64(new Uint8Array(mac)) };
}

/**
 * Returns the parsed result of a response to the request that carried `nonce`. Throws VaultKeepError with the
 * app's error code, `bad-mac` if the response was not signed with this client's key for this request, or
 * `bad-response` if the response envelope or JSON payload is malformed.
 */
export async function verifyResponse(keyBytes, nonce, response) {
  if (!response || typeof response !== 'object') throw new VaultKeepError('bad-response');
  if (typeof response.error === 'string') throw new VaultKeepError(response.error);
  if (typeof response.payload !== 'string' || typeof response.mac !== 'string') throw new VaultKeepError('bad-response');
  let mac;
  try {
    mac = base64ToBytes(response.mac);
  } catch {
    throw new VaultKeepError('bad-mac');
  }
  const key = await importKey(keyBytes, 'verify');
  const ok = await crypto.subtle.verify('HMAC', key, mac,
    new TextEncoder().encode(canonicalResponse(nonce, response.payload)));
  if (!ok) throw new VaultKeepError('bad-mac');
  try {
    return JSON.parse(response.payload);
  } catch {
    throw new VaultKeepError('bad-response');
  }
}
