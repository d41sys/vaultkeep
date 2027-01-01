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

const KEY_BYTE_LENGTH = 32;
const MAX_TOKEN_BYTES = 1024;
const FORBIDDEN_HEADER_CHARS = /[\r\n\0]/;
const BASE64_32_BYTES = /^[A-Za-z0-9+/]{43}=$/;

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isKeyBytes(keyBytes) {
  return keyBytes instanceof Uint8Array && keyBytes.byteLength === KEY_BYTE_LENGTH;
}

function assertKeyBytes(keyBytes) {
  if (!(keyBytes instanceof Uint8Array)) {
    throw new TypeError('keyBytes must be a Uint8Array');
  }
  if (keyBytes.byteLength !== KEY_BYTE_LENGTH) {
    throw new RangeError(`keyBytes must be ${KEY_BYTE_LENGTH} bytes`);
  }
}

function isValidHeaderField(value) {
  return typeof value === 'string' && value.length > 0 && !FORBIDDEN_HEADER_CHARS.test(value);
}

function assertHeaderField(value, name) {
  if (typeof value !== 'string') {
    throw new TypeError(`${name} must be a string`);
  }
  if (value.length === 0 || FORBIDDEN_HEADER_CHARS.test(value)) {
    throw new RangeError(`${name} must be a non-empty single-line string`);
  }
}

/** base64url without padding of `byteCount` random bytes. */
export function randomToken(byteCount) {
  if (!Number.isInteger(byteCount) || byteCount <= 0 || byteCount > MAX_TOKEN_BYTES) {
    throw new RangeError(`byteCount must be an integer between 1 and ${MAX_TOKEN_BYTES}`);
  }
  return bytesToBase64(crypto.getRandomValues(new Uint8Array(byteCount)))
    .replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

export function canonicalRequest(request) {
  if (!isPlainObject(request)) {
    throw new TypeError('request must be an object');
  }
  const { action, clientID, nonce, timestamp, payload } = request;
  assertHeaderField(action, 'action');
  assertHeaderField(clientID, 'clientID');
  assertHeaderField(nonce, 'nonce');
  if (typeof timestamp !== 'number') {
    throw new TypeError('timestamp must be a number');
  }
  if (!Number.isSafeInteger(timestamp)) {
    throw new RangeError('timestamp must be a safe integer');
  }
  if (typeof payload !== 'string') {
    throw new TypeError('payload must be a string');
  }
  return [PROTOCOL_TAG, 'request', action, clientID, nonce, String(timestamp), payload].join('\n');
}

export function canonicalResponse(nonce, payload) {
  assertHeaderField(nonce, 'nonce');
  if (typeof payload !== 'string') {
    throw new TypeError('payload must be a string');
  }
  return [PROTOCOL_TAG, 'response', nonce, payload].join('\n');
}

function importKey(keyBytes, usage) {
  return crypto.subtle.importKey('raw', keyBytes, { name: 'HMAC', hash: 'SHA-256' }, false, [usage]);
}

/**
 * The six digits shown here and in the app while this browser is being connected: the first four bytes of
 * HMAC-SHA256(new key, `tag \n "code" \n clientID`), as a big-endian number, modulo a million. Same as
 * `BrowserRequest.connectCode` in the app.
 */
export async function connectCode(keyBytes, clientID) {
  const key = await importKey(keyBytes, 'sign');
  const mac = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode([PROTOCOL_TAG, 'code', clientID].join('\n')));
  return String(new DataView(mac).getUint32(0) % 1_000_000).padStart(6, '0');
}

/**
 * Builds a signed request. `payload` is an object; it travels as JSON text so the MAC covers exact bytes.
 * `nonce` and `timestamp` (ms) are generated unless given.
 */
export async function signRequest(keyBytes, action, clientID, payload,
                                  { nonce = randomToken(18), timestamp = Date.now() } = {}) {
  assertKeyBytes(keyBytes);
  const request = { action, clientID, nonce, timestamp, payload: JSON.stringify(payload) };
  const canonical = canonicalRequest(request);
  const key = await importKey(keyBytes, 'sign');
  const mac = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(canonical));
  return { ...request, mac: bytesToBase64(new Uint8Array(mac)) };
}

/**
 * Returns the parsed result of a response to the request that carried `nonce`. Throws VaultKeepError with the
 * app's error code, or `bad-mac` / `bad-response` if the response is malformed or not signed with this client's key.
 */
export async function verifyResponse(keyBytes, nonce, response) {
  if (!isPlainObject(response)) throw new VaultKeepError('bad-response');
  if (!isValidHeaderField(nonce)) throw new VaultKeepError('bad-response');
  if (!isKeyBytes(keyBytes)) throw new VaultKeepError('bad-mac');
  if (response.error !== undefined) {
    if (typeof response.error !== 'string' || response.error.trim().length === 0) {
      throw new VaultKeepError('bad-response');
    }
    throw new VaultKeepError(response.error);
  }
  if (typeof response.payload !== 'string') throw new VaultKeepError('bad-response');
  if (typeof response.mac !== 'string' || !BASE64_32_BYTES.test(response.mac)) {
    throw new VaultKeepError('bad-mac');
  }
  let mac;
  try {
    mac = base64ToBytes(response.mac);
  } catch {
    throw new VaultKeepError('bad-mac');
  }
  if (mac.byteLength !== KEY_BYTE_LENGTH || bytesToBase64(mac) !== response.mac) {
    throw new VaultKeepError('bad-mac');
  }
  let ok;
  try {
    const key = await importKey(keyBytes, 'verify');
    ok = await crypto.subtle.verify('HMAC', key, mac,
      new TextEncoder().encode(canonicalResponse(nonce, response.payload)));
  } catch {
    throw new VaultKeepError('bad-mac');
  }
  if (!ok) throw new VaultKeepError('bad-mac');
  let parsed;
  try {
    parsed = JSON.parse(response.payload);
  } catch {
    throw new VaultKeepError('bad-response');
  }
  if (!isPlainObject(parsed)) throw new VaultKeepError('bad-response');
  return parsed;
}
