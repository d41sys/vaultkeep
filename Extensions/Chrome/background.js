// Service worker: owns the client identity, signs every native request, and decides which page may receive which
// secret. Content scripts never choose the URL a login is fetched for; it always comes from the sender's frame.

import {
  HOST_NAME, VaultKeepError, base64ToBytes, bytesToBase64, randomToken, signRequest, verifyResponse,
} from './lib/protocol.js';
import {
  BUILTIN_RULES, STORAGE_KEY as SITE_RULES_KEY, SiteRuleError,
  deleteRuleFromMap, exportRulesJSON, hostFromURL, importRulesJSON,
  normalizeHost, resolveRuleForHost, sanitizeRuleMap, serializeRuleMap, setRuleInMap,
} from './lib/site-rules.js';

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

/** Asks the tab's top frame to fill `id`; the content script fetches the secret for its own origin. */
async function fillTab(tabId, id) {
  const message = { type: 'fill-request', id };
  try {
    await chrome.tabs.sendMessage(tabId, message, { frameId: 0 });
  } catch {
    // Page loaded before the extension was installed or reloaded: inject and retry once.
    await chrome.scripting.executeScript({
      target: { tabId, frameIds: [0] }, files: ['lib/forms.js', 'lib/ui-guard.js', 'content.js'],
    });
    await chrome.tabs.sendMessage(tabId, message, { frameId: 0 });
  }
  return {};
}

async function loadUserSiteRules() {
  const stored = await chrome.storage.local.get(SITE_RULES_KEY);
  return sanitizeRuleMap(stored[SITE_RULES_KEY]);
}

async function persistUserSiteRules(rules) {
  const serialized = serializeRuleMap(rules);
  if (Object.keys(serialized).length === 0) {
    await chrome.storage.local.remove(SITE_RULES_KEY);
  } else {
    await chrome.storage.local.set({ [SITE_RULES_KEY]: serialized });
  }
  return serialized;
}

async function notifyTabsOfSiteRules(userRules, explicitTabId) {
  if (typeof chrome.tabs?.sendMessage !== 'function') return;
  const notified = new Set();

  if (typeof explicitTabId === 'number' && typeof chrome.tabs?.get === 'function') {
    try {
      const tab = await chrome.tabs.get(explicitTabId);
      const host = hostFromURL(tab?.url);
      if (host) {
        notified.add(explicitTabId);
        const rule = resolveRuleForHost(host, userRules, BUILTIN_RULES);
        chrome.tabs.sendMessage(explicitTabId, { type: 'site-rule-updated', rule }).catch(() => {});
      }
    } catch {
      // Tab may have closed or be a non-web page.
    }
  }

  if (typeof chrome.tabs?.query !== 'function') return;
  let tabs;
  try {
    tabs = await chrome.tabs.query({});
  } catch {
    return;
  }
  for (const tab of tabs) {
    if (typeof tab?.id !== 'number' || notified.has(tab.id)) continue;
    const host = hostFromURL(tab.url);
    if (!host) continue;
    notified.add(tab.id);
    const rule = resolveRuleForHost(host, userRules, BUILTIN_RULES);
    chrome.tabs.sendMessage(tab.id, { type: 'site-rule-updated', rule }).catch(() => {});
  }
}

function isExtensionPage(sender) {
  if (sender.id !== chrome.runtime.id) return false;
  if (!sender.tab) return true;
  return typeof sender.url === 'string' && sender.url.startsWith(`chrome-extension://${chrome.runtime.id}/`);
}

const handlers = {
  // From extension pages (popup & options).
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

  // Local per-site rule management (extension pages only; never requires VaultKeep connection).
  'site-rule-for-tab': async (m) => {
    const host = typeof m.tabId === 'number' ? hostFromURL(await tabURL(m.tabId)) : normalizeHost(m.host);
    if (!host) throw new VaultKeepError('unsupported-page');
    const userRules = await loadUserSiteRules();
    return { host, rule: resolveRuleForHost(host, userRules, BUILTIN_RULES) };
  },
  'site-rules-list': async () => {
    const userRules = await loadUserSiteRules();
    return { rules: serializeRuleMap(userRules) };
  },
  'site-rules-save': async (m) => {
    const userRules = await loadUserSiteRules();
    const { host, rule, rules } = setRuleInMap(userRules, m.host, m.rule, BUILTIN_RULES);
    const serialized = await persistUserSiteRules(rules);
    await notifyTabsOfSiteRules(rules, m.tabId);
    return { host, rule, resolved: resolveRuleForHost(host, rules, BUILTIN_RULES), rules: serialized };
  },
  'site-rules-delete': async (m) => {
    const userRules = await loadUserSiteRules();
    const { host, deleted, rules } = deleteRuleFromMap(userRules, m.host);
    const serialized = await persistUserSiteRules(rules);
    await notifyTabsOfSiteRules(rules, m.tabId);
    return { host, deleted, rules: serialized };
  },
  'site-rules-import': async (m) => {
    const rules = importRulesJSON(m.json);
    const serialized = await persistUserSiteRules(rules);
    await notifyTabsOfSiteRules(rules);
    return { count: Object.keys(serialized).length, rules: serialized };
  },
  'site-rules-export': async () => {
    const userRules = await loadUserSiteRules();
    return { json: exportRulesJSON(userRules) };
  },
  'site-rule-toggle-pause': async (m) => {
    const host = typeof m.tabId === 'number' ? hostFromURL(await tabURL(m.tabId)) : normalizeHost(m.host);
    if (!host) throw new SiteRuleError('invalid-host');
    const userRules = await loadUserSiteRules();
    const current = resolveRuleForHost(host, userRules, BUILTIN_RULES);
    const existing = Object.hasOwn(userRules, host) ? userRules[host] : {};
    const nextPaused = !current.paused;
    const { rules } = setRuleInMap(userRules, host, { ...existing, paused: nextPaused }, BUILTIN_RULES);
    const serialized = await persistUserSiteRules(rules);
    await notifyTabsOfSiteRules(rules, m.tabId);
    return { host, rule: resolveRuleForHost(host, rules, BUILTIN_RULES), rules: serialized };
  },

  // From content scripts; the URL is always the sender's frame.
  'get-site-rule': async (_m, sender) => {
    const host = hostFromURL(frameURL(sender));
    if (!host) throw new VaultKeepError('unsupported-page');
    const userRules = await loadUserSiteRules();
    return { rule: resolveRuleForHost(host, userRules, BUILTIN_RULES) };
  },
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

const extensionOnly = new Set([
  'status', 'associate', 'popup-list', 'popup-secret', 'popup-totp', 'popup-fill',
  'site-rule-for-tab', 'site-rules-list', 'site-rules-save', 'site-rules-delete',
  'site-rules-import', 'site-rules-export', 'site-rule-toggle-pause',
]);
const contentOnly = new Set(['get-site-rule', 'list', 'credentials', 'totp', 'save']);

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const handler = handlers[message?.type];
  if (sender.id !== chrome.runtime.id || !handler) return false;
  const fromExtension = isExtensionPage(sender);
  if (extensionOnly.has(message.type) && !fromExtension) return false;
  if (contentOnly.has(message.type) && (fromExtension || !sender.tab)) return false;
  handler(message, sender).then(
    (result) => sendResponse({ ok: true, result }),
    (error) => sendResponse({
      ok: false,
      error: (error instanceof VaultKeepError || error instanceof SiteRuleError) ? error.code : 'internal-error',
    }),
  );
  return true;
});
