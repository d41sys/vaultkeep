// Service worker: owns the client identity, signs every native request, and decides which page may receive which
// secret. Content scripts never choose the URL a login is fetched for; it always comes from the sender's frame.

import {
  HOST_NAME, VaultKeepError, base64ToBytes, bytesToBase64, randomToken, signRequest, verifyResponse,
} from './lib/protocol.js';
import { parseWebURL, resolveFrameURL } from './lib/origin.js';

// The HMAC key and the "connected" flag live in chrome.storage.session: held in memory, never written to disk,
// readable only by this worker and extension pages, and gone when the browser quits or the extension reloads.
// Each browser launch therefore starts with a new key, which the user approves in the app. Only the client id,
// which is not a secret, is kept in chrome.storage.local so the app replaces its old entry for this browser.
let identityRequest;

/** Client id + this browser session's HMAC key. */
function identity() {
  identityRequest ??= loadIdentity().catch((error) => {
    identityRequest = undefined;
    throw error;
  });
  return identityRequest;
}

async function loadIdentity() {
  let { clientID } = await chrome.storage.local.get('clientID');
  if (!clientID) {
    clientID = randomToken(16);
    await chrome.storage.local.set({ clientID });
  }
  const { key: stored } = await chrome.storage.session.get('key');
  if (stored) return { clientID, key: base64ToBytes(stored) };
  const key = crypto.getRandomValues(new Uint8Array(32));
  await chrome.storage.session.set({ key: bytesToBase64(key), associated: false });
  return { clientID, key };
}

async function isAssociated() {
  return (await chrome.storage.session.get('associated')).associated === true;
}

// Earlier builds kept the key on disk.
chrome.runtime.onInstalled.addListener(() => { chrome.storage.local.remove(['key', 'associated']); });

/**
 * Sends one signed request to the app and returns its verified result. Throws VaultKeepError: `unknown-client`,
 * without contacting the app, when the app has not approved this session's key yet.
 */
async function call(action, payload) {
  const { clientID, key } = await identity();
  if (action !== 'associate' && !(await isAssociated())) throw new VaultKeepError('unknown-client');
  const request = await signRequest(key, action, clientID, payload);
  let response;
  try {
    response = await chrome.runtime.sendNativeMessage(HOST_NAME, request);
  } catch {
    throw new VaultKeepError('host-not-installed');
  }
  try {
    return await verifyResponse(key, request.nonce, response);
  } catch (error) {
    if (error.code === 'unknown-client') await chrome.storage.session.set({ associated: false });
    throw error;
  }
}

async function associate() {
  const { key } = await identity();
  const brand = navigator.userAgentData?.brands?.find((b) => !/not.?a.?brand|chromium/i.test(b.brand))?.brand ?? 'Chromium';
  const result = await call('associate', { key: bytesToBase64(key), name: `${brand} extension` });
  await chrome.storage.session.set({ associated: true });
  return { clientID: result.clientID };
}

async function status() {
  if (!(await isAssociated())) return { associated: false };
  const result = await call('status', {});
  return { associated: true, state: result.state };
}

function requireTabId(tabId) {
  if (!Number.isInteger(tabId) || tabId < 0) throw new VaultKeepError('bad-request');
  return tabId;
}

function requireId(id) {
  if (typeof id !== 'string' || id.trim().length === 0) throw new VaultKeepError('bad-request');
  return id;
}

/** URL of the frame a content-script message came from, refusing frames not same-origin with their tab. */
function frameURL(sender) {
  const resolved = resolveFrameURL(sender);
  if (!resolved.ok) throw new VaultKeepError(resolved.error);
  return resolved.url;
}

async function tabURL(tabId) {
  const validTabId = requireTabId(tabId);
  const tab = await chrome.tabs.get(validTabId);
  const parsed = parseWebURL(tab?.url);
  if (!parsed) throw new VaultKeepError('unsupported-page');
  return parsed.href;
}

async function logins(url) {
  return (await call('get-logins', { url })).logins;
}

function summary(login) {
  return { id: login.id, title: login.title, username: login.username, hasTOTP: login.hasTOTP };
}

async function login(url, id) {
  const found = (await logins(url)).find((l) => l.id === id);
  if (!found) throw new VaultKeepError('not-found');
  return found;
}

/** Asks the tab's top frame to fill `id`; the content script fetches the secret for its own origin. */
async function fillTab(tabId, id) {
  const validTabId = requireTabId(tabId);
  const validId = requireId(id);
  const message = { type: 'fill-request', id: validId };
  try {
    await chrome.tabs.sendMessage(validTabId, message, { frameId: 0 });
  } catch {
    // Page loaded before the extension was installed or reloaded: inject and retry once.
    await chrome.scripting.executeScript({
      target: { tabId: validTabId, frameIds: [0] }, files: ['lib/forms.js', 'lib/ui-guard.js', 'content.js'],
    });
    await chrome.tabs.sendMessage(validTabId, message, { frameId: 0 });
  }
  return {};
}

const handlers = Object.assign(Object.create(null), {
  // From the popup.
  'status': () => status(),
  'associate': () => associate(),
  'popup-list': async (m) => {
    const url = await tabURL(m.tabId);
    return { url, logins: (await logins(url)).map(summary) };
  },
  'popup-secret': async (m) => {
    if (m.field !== 'username' && m.field !== 'password') throw new VaultKeepError('bad-request');
    const id = requireId(m.id);
    const l = await login(await tabURL(m.tabId), id);
    return { value: m.field === 'username' ? l.username : l.password };
  },
  'popup-totp': async (m) => {
    const id = requireId(m.id);
    return call('get-totp', { id, url: await tabURL(m.tabId) });
  },
  'popup-fill': (m) => fillTab(m.tabId, m.id),
  'generate': async (m, sender) => {
    if (sender.tab) frameURL(sender);
    if (m.length !== undefined) {
      if (!Number.isInteger(m.length) || m.length < 8 || m.length > 128) throw new VaultKeepError('bad-request');
      return call('generate-password', { length: m.length });
    }
    return call('generate-password', {});
  },

  // From content scripts; the URL is the sender's frame.
  'list': async (_m, sender) => ({ logins: (await logins(frameURL(sender))).map(summary) }),
  'credentials': async (m, sender) => {
    const url = frameURL(sender);
    const id = requireId(m.id);
    const l = await login(url, id);
    return { username: l.username, password: l.password };
  },
  'totp': async (m, sender) => {
    const url = frameURL(sender);
    const id = requireId(m.id);
    return call('get-totp', { id, url });
  },
  'save': async (m, sender) => {
    const url = frameURL(sender);
    if (typeof m.password !== 'string' || !m.password) throw new VaultKeepError('bad-request');
    if (!(await isAssociated())) return { result: 'not-associated' };
    return call('save-login', { url, username: typeof m.username === 'string' ? m.username : '', password: m.password });
  },
});

const popupOnly = new Set(['status', 'associate', 'popup-list', 'popup-secret', 'popup-totp', 'popup-fill']);

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const type = message?.type;
  if (sender?.id !== chrome.runtime.id || typeof type !== 'string' || !Object.hasOwn(handlers, type)) return false;
  // Extension pages have no tab; content scripts must not reach popup-only actions.
  if (popupOnly.has(type) && sender.tab) return false;
  if (!popupOnly.has(type) && type !== 'generate' && !sender.tab) return false;
  handlers[type](message, sender).then(
    (result) => sendResponse({ ok: true, result }),
    (error) => sendResponse({ ok: false, error: error instanceof VaultKeepError ? error.code : 'internal-error' }),
  );
  return true;
});
