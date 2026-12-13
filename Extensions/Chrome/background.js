// Service worker: owns the client identity, signs every native request, and decides which page may receive which
// secret. Content scripts never choose the URL a login is fetched for; it always comes from the sender's frame.

import {
  HOST_NAME, VaultKeepError, base64ToBytes, bytesToBase64, randomToken, signRequest, verifyResponse,
} from './lib/protocol.js';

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

function classifyNativeError(error) {
  const message = (typeof error?.message === 'string' ? error.message : String(error ?? '')).toLowerCase();
  if (message.includes('not found') || message.includes('forbidden')) return 'host-not-installed';
  if (message.includes('exited')) return 'host-exited';
  return 'native-error';
}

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
  } catch (error) {
    throw new VaultKeepError(classifyNativeError(error));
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

function isWebURL(url) {
  try {
    const { protocol } = new URL(url);
    return protocol === 'https:' || protocol === 'http:';
  } catch {
    return false;
  }
}

/** URL of the frame a content-script message came from, refusing frames not same-origin with their tab. */
function frameURL(sender) {
  const url = sender.url;
  if (!sender.tab || !url || !isWebURL(url)) throw new VaultKeepError('unsupported-page');
  if (sender.frameId !== 0) {
    const top = sender.tab.url;
    if (!top || !isWebURL(top) || new URL(top).origin !== new URL(url).origin) throw new VaultKeepError('cross-origin-frame');
  }
  return url;
}

async function tabURL(tabId) {
  const tab = await chrome.tabs.get(tabId);
  if (!tab.url || !isWebURL(tab.url)) throw new VaultKeepError('unsupported-page');
  return tab.url;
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

async function sendFillToFrame(tabId, frameId, message) {
  try {
    return await chrome.tabs.sendMessage(tabId, message, { frameId });
  } catch {
    // Page loaded before the extension was installed or reloaded: inject and retry once.
    await chrome.scripting.executeScript({
      target: { tabId, frameIds: [frameId] }, files: ['lib/forms.js', 'lib/ui-guard.js', 'content.js'],
    });
    return await chrome.tabs.sendMessage(tabId, message, { frameId });
  }
}

/** Asks the tab's top frame (or a same-origin child frame) to fill `id`; the content script fetches the secret for its own origin. */
async function fillTab(tabId, id) {
  const topOrigin = new URL(await tabURL(tabId)).origin;
  const message = { type: 'fill-request', id };
  let lastError;

  const topResponse = await sendFillToFrame(tabId, 0, message);
  if (topResponse?.ok) return {};
  if (topResponse?.error) lastError = topResponse.error;

  let frames = [];
  try {
    frames = await chrome.scripting.executeScript({
      target: { tabId, allFrames: true }, func: () => location.origin,
    }) ?? [];
  } catch {
    frames = [];
  }

  const sameOriginFrames = frames.filter(
    (frame) => typeof frame?.frameId === 'number' && frame.frameId !== 0 && frame.result === topOrigin,
  );
  for (const { frameId } of sameOriginFrames) {
    try {
      const response = await sendFillToFrame(tabId, frameId, message);
      if (response?.ok) return {};
      if (response?.error && (response.error !== 'no-fields' || !lastError)) lastError = response.error;
    } catch {
      // Subframe may have navigated or closed while attempting to fill; try remaining same-origin frames.
    }
  }

  throw new VaultKeepError(lastError ?? 'no-fields');
}

const handlers = {
  // From the popup.
  'status': () => status(),
  'associate': () => associate(),
  'popup-list': async (m) => {
    const url = await tabURL(m.tabId);
    return { url, logins: (await logins(url)).map(summary) };
  },
  'popup-secret': async (m) => {
    const l = await login(await tabURL(m.tabId), m.id);
    return { value: m.field === 'username' ? l.username : l.password };
  },
  'popup-totp': async (m) => call('get-totp', { id: m.id, url: await tabURL(m.tabId) }),
  'popup-fill': (m) => fillTab(m.tabId, m.id),
  'generate': async (m) => call('generate-password', m.length ? { length: m.length } : {}),

  // From content scripts; the URL is the sender's frame.
  'list': async (_m, sender) => ({ logins: (await logins(frameURL(sender))).map(summary) }),
  'credentials': async (m, sender) => {
    const l = await login(frameURL(sender), m.id);
    return { username: l.username, password: l.password };
  },
  'totp': async (m, sender) => call('get-totp', { id: m.id, url: frameURL(sender) }),
  'save': async (m, sender) => {
    const url = frameURL(sender);
    if (typeof m.password !== 'string' || !m.password) throw new VaultKeepError('bad-request');
    if (!(await isAssociated())) return { result: 'not-associated' };
    return call('save-login', { url, username: typeof m.username === 'string' ? m.username : '', password: m.password });
  },
};

const popupOnly = new Set(['status', 'associate', 'popup-list', 'popup-secret', 'popup-totp', 'popup-fill']);

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const handler = handlers[message?.type];
  if (sender.id !== chrome.runtime.id || !handler) return false;
  // Extension pages have no tab; content scripts must not reach popup-only actions.
  if (popupOnly.has(message.type) && sender.tab) return false;
  if (!popupOnly.has(message.type) && message.type !== 'generate' && !sender.tab) return false;
  handler(message, sender).then(
    (result) => sendResponse({ ok: true, result }),
    (error) => sendResponse({ ok: false, error: error instanceof VaultKeepError ? error.code : 'internal-error' }),
  );
  return true;
});
