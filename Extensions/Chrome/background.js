// Service worker: owns the client identity, signs every native request, and decides which page may receive which
// secret. Content scripts never choose the URL a login is fetched for; it always comes from the sender's frame.

import {
  HOST_NAME, VaultKeepError, base64ToBytes, bytesToBase64, connectCode, randomToken, signRequest, verifyResponse,
} from './lib/protocol.js';
import { choicesRequest, storedChoices } from './lib/password-choices.js';
import { siteList } from './lib/site-list.js';
import { unsavedLogins } from './lib/unsaved-logins.js';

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

/** Hands one request to the browser host. */
const send = (request) => chrome.runtime.sendNativeMessage(HOST_NAME, request);

/** `send` over a native port of its own, so that aborting `signal` takes the request back. */
function sendUntil(signal, request) {
  return new Promise((resolve, reject) => {
    const failed = () => reject(new VaultKeepError('host-not-installed'));
    if (signal.aborted) return failed();
    const native = chrome.runtime.connectNative(HOST_NAME);
    signal.addEventListener('abort', () => { native.disconnect(); failed(); });
    native.onMessage.addListener((response) => { native.disconnect(); resolve(response); });
    native.onDisconnect.addListener(failed);
    native.postMessage(request);
  });
}

/**
 * Sends one signed request to the app and returns its verified result. Throws VaultKeepError: `unknown-client`,
 * without contacting the app, when the app has not approved this session's key yet.
 */
async function call(action, payload, deliver = send) {
  const { clientID, key } = await identity();
  if (!(await isAssociated())) throw new VaultKeepError('unknown-client');
  const request = await signRequest(key, action, clientID, payload);
  let response;
  try {
    response = await deliver(request);
  } catch {
    throw new VaultKeepError('host-not-installed');
  }
  try {
    return await verifyResponse(key, request.nonce, response);
  } catch (error) {
    if (error.code === 'unknown-client' || error.code === 'bad-mac') await chrome.storage.session.set({ associated: false });
    throw error;
  }
}

/**
 * Asks the app to approve this browser session's key, for the connect window at the other end of `page`. Closing the
 * window takes the request back.
 */
async function connect(page) {
  const closing = new AbortController();
  page.onDisconnect.addListener(() => closing.abort());
  const tell = (message) => { if (!closing.signal.aborted) page.postMessage(message); };
  try {
    const { clientID, key } = await identity();
    tell({ code: await connectCode(key, clientID) });
    const brand = navigator.userAgentData?.brands?.find((b) => !/not.?a.?brand|chromium/i.test(b.brand))?.brand ?? 'Chromium';
    const request = await signRequest(key, 'associate', clientID, { key: bytesToBase64(key), name: `${brand} extension` });
    const response = await sendUntil(closing.signal, request);
    await verifyResponse(key, request.nonce, response);
    if (closing.signal.aborted) return;
    await chrome.storage.session.set({ associated: true });
    tell({ connected: true });
  } catch (error) {
    tell({ error: error instanceof VaultKeepError ? error.code : 'internal-error' });
  }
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
  // A sandboxed page has the address of its host and none of its rights.
  if (!sender.tab || !url || !isWebURL(url) || sender.origin === 'null') throw new VaultKeepError('unsupported-page');
  if (sender.frameId !== 0) {
    const top = sender.tab.url;
    if (!top || !isWebURL(top) || new URL(top).origin !== new URL(url).origin) throw new VaultKeepError('cross-origin-frame');
  }
  return url;
}

/** `frameURL` for a card, which only goes to a page nobody on the way can read or change. */
function cardURL(sender) {
  const url = frameURL(sender);
  if (new URL(url).protocol !== 'https:') throw new VaultKeepError('unsupported-page');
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

const unsaved = unsavedLogins({
  storage: chrome.storage.session,
  showCount: async (count) => {
    await chrome.action.setBadgeBackgroundColor({ color: '#c4321f' });
    await chrome.action.setBadgeText({ text: count ? String(count) : '' });
  },
});
unsaved.resume();

const never = siteList(chrome.storage.local, 'neverSave');
const trusted = siteList(chrome.storage.local, 'trustedSites');
const choices = storedChoices(chrome.storage.local);

/** Logins the app has not answered for yet, so that sending one again does not open or report a second prompt. */
const saving = new Map();

async function saveLogin(url, username, password) {
  if (await never.has(url)) return { result: 'never' };
  const host = new URL(url).host;
  // A page can put the password where the username is expected, and the list must never hold it.
  const id = await unsaved.started(host, username === password ? '' : username);
  try {
    let result = (await isAssociated())
      ? await call('save-login', { url, username, password, offersNever: true })
      : { result: 'not-associated' };
    if (result.result === 'never') {
      try {
        await never.add(url);
      } catch {
        result = { result: 'never-failed' };
      }
    }
    await unsaved.finished(id, result.result);
    return result;
  } catch (error) {
    await unsaved.finished(id, error instanceof VaultKeepError ? error.code : 'internal-error');
    throw error;
  }
}

/** Asked again for something the app has a window open for: it brings that window forward. */
function showPrompt() {
  call('show-prompt', {}).catch(() => {}); // The first request is the one that reports.
}

/** Requests to save the site of a page in the vault that the app has not answered yet, by site. */
const adding = new Map();
const addedKey = (site) => `added:${site}`;

/**
 * Has the app ask which login gets the site of `url`, or with `action` "add-provider" how the user signs in there. The app's window takes the focus, which closes the popup, so the
 * answer is kept until the popup has shown it.
 */
function addSite(url, action = 'add-site') {
  const site = new URL(url).origin;
  let answered = adding.get(site);
  if (answered) {
    showPrompt();
  } else {
    answered = (async () => {
      await chrome.storage.session.remove(addedKey(site));
      let answer;
      try {
        answer = await call(action, { url: site });
      } catch (error) {
        answer = { result: error instanceof VaultKeepError ? error.code : 'internal-error' };
      }
      await chrome.storage.session.set({ [addedKey(site)]: answer });
    })().finally(() => adding.delete(site));
    adding.set(site, answered);
  }
  return answered;
}

/** What became of the last request for the site of `url`, once; null when there is nothing to say. */
async function addSiteAnswer(url) {
  const site = new URL(url).origin;
  if (adding.has(site)) return { result: 'pending' };
  const key = addedKey(site);
  const { [key]: answer } = await chrome.storage.session.get(key);
  // An answer that names a login is kept until the vault is open again.
  if (answer?.login && (await status().catch(() => undefined))?.state !== 'unlocked') return null;
  if (answer) await chrome.storage.session.remove(key);
  return answer ?? null;
}

function summary(login) {
  return { id: login.id, title: login.title, username: login.username, hasTOTP: login.hasTOTP, provider: login.provider };
}

async function login(url, id) {
  const found = (await logins(url)).find((l) => l.id === id && !l.provider);
  if (!found) throw new VaultKeepError('not-found');
  return found;
}

/** Asks the content script of one frame to fill something; it fetches the secret for its own origin. */
async function tellFrame(tabId, frameId, message) {
  let response;
  try {
    response = await chrome.tabs.sendMessage(tabId, message, { frameId });
  } catch {
    // Page loaded before the extension was installed or reloaded: inject and retry once.
    await chrome.scripting.executeScript({
      target: { tabId, frameIds: [frameId] }, files: ['lib/forms.js', 'lib/cards.js', 'lib/ui-guard.js', 'lib/save-offer.js', 'content.js'],
    });
    response = await chrome.tabs.sendMessage(tabId, message, { frameId });
  }
  if (!response?.ok) throw new VaultKeepError(response?.error ?? 'internal-error');
  return {};
}

const fillTab = (tabId, id) => tellFrame(tabId, 0, { type: 'fill-request', id });

/** Fills `id` into the field that was right-clicked and no other. */
const fillField = (tabId, { frameId, url, kind }, id) => tellFrame(tabId, frameId, { type: 'field-request', kind, id, url });

/**
 * What the popup is opened with, until it has read it: `notice`, a reason to show, and `field`, the right-clicked field
 * ({ frameId, url, kind }) that the chosen login goes into. Both are for the page at `url` of the tab.
 */
let opening;

/** The popup finds these out itself. Kept, they would still be shown once they are settled. */
const KNOWN_TO_POPUP = new Set(['locked', 'unknown-client', 'bad-mac', 'app-not-running', 'host-not-installed', 'folder-unreachable']);

async function openPopup(tab, url, { notice, field }) {
  opening = { notice: KNOWN_TO_POPUP.has(notice) ? undefined : notice, field, tabId: tab.id, url };
  try {
    await chrome.action.openPopup({ windowId: tab.windowId });
  } catch {
    // A window without a toolbar has no place for it.
    opening = undefined;
  }
}

/** Whether the user still has the page in front that the key or the menu was used on. */
async function isInFront(tab, url) {
  const [active] = await chrome.tabs.query({ active: true, windowId: tab.windowId });
  return active?.id === tab.id && active.url === url;
}

/** Fills the page's only login. Anything else is for the popup to show, or to settle with a choice. */
async function fillByShortcut(tab) {
  let url;
  let notice;
  try {
    url = await tabURL(tab.id);
    const found = await logins(url);
    if (found.length === 1 && !found[0].provider) {
      // The answer is for the page the key was pressed on: a tab that has moved on, or gone behind, is left alone.
      if (await isInFront(tab, url)) await fillTab(tab.id, found[0].id);
      return;
    }
  } catch (error) {
    if (error.code === 'no-fields') notice = error.code;
  }
  await openPopup(tab, url, { notice });
}

// Only Chrome raises a command, from a key the user pressed: no message reaches this.
chrome.commands.onCommand.addListener((command, tab) => {
  if (command === 'fill-login' && tab) return fillByShortcut(tab);
});

const MENU = new Map([
  ['username', 'Fill Username'], ['password', 'Fill Password'], ['code', 'Fill One-Time Code'], ['new-password', 'Generate Password'],
]);

// Chrome keeps the menu, under the extension's name, until the next install or update.
chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    for (const [id, title] of MENU) {
      chrome.contextMenus.create({ id, title, contexts: ['editable'], documentUrlPatterns: ['https://*/*', 'http://*/*'] });
    }
  });
});

/** Fills the right-clicked field from the site's only login. With several, the popup asks which. */
async function fillByMenu(kind, { frameId, frameUrl, pageUrl }, tab) {
  const top = tab.url ?? pageUrl;
  try {
    const url = frameURL({ tab: { url: top }, frameId, url: frameId === 0 ? top : frameUrl });
    const field = { frameId, url, kind };
    if (kind === 'new-password') return await fillField(tab.id, field);
    const found = await logins(url);
    const fitting = found.filter((l) => (kind === 'code' ? l.hasTOTP : !l.provider));
    if (fitting.length !== 1) {
      await openPopup(tab, top, fitting.length ? { field } : { notice: found.length && kind === 'code' ? 'no-code' : undefined });
    } else if (await isInFront(tab, top)) {
      await fillField(tab.id, field, fitting[0].id);
    }
  } catch (error) {
    await openPopup(tab, top, { notice: error instanceof VaultKeepError ? error.code : 'internal-error' });
  }
}

// Only Chrome raises this, from a menu item the user chose: no message reaches it.
chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (MENU.has(info.menuItemId) && tab) return fillByMenu(info.menuItemId, { frameId: 0, ...info }, tab);
});

/** The requests it is about: a page or a frame, and never a picture or a script. */
const PAGES = { urls: ['https://*/*', 'http://*/*'], types: ['main_frame', 'sub_frame'] };

/** Off until the user turns it on. */
const isSignInOn = async () => (await chrome.storage.local.get('signIn')).signIn === true;

/**
 * The addresses that Chrome asks about for a while, each in its tab: after Cancel, or after a site refused a login. A page
 * that loads itself again would bring VaultKeep to the front each time. They outlive this worker, and end with Chrome.
 */
const LEFT_TO_CHROME = 'leftToChrome';
const LEFT_FOR = 5 * 60_000;
const leftToChrome = async () => {
  const left = (await chrome.storage.session.get(LEFT_TO_CHROME))[LEFT_TO_CHROME] ?? {};
  return Object.fromEntries(Object.entries(left).filter(([, until]) => until > Date.now()));
};
const leaveToChrome = async (place) => chrome.storage.session.set({
  [LEFT_TO_CHROME]: { ...await leftToChrome(), [place]: Date.now() + LEFT_FOR },
});

/** The requests that were answered once. A site that asks again about one has refused the login. */
const signedIn = new Set();

/**
 * Has the app ask which login goes to a page or frame that Chrome itself would ask about. An empty answer leaves it to
 * Chrome, at once whenever the app cannot help.
 */
async function signIn({ requestId, url, frameId, tabId, isProxy, documentLifecycle }) {
  if (isProxy || documentLifecycle === 'prerender') return {};
  const place = `${tabId} ${new URL(url).origin}`;
  if (signedIn.has(requestId)) {
    await leaveToChrome(place).catch(() => {});
    return {};
  }
  signedIn.add(requestId);
  const ended = new AbortController();
  const end = (request) => { if (request.requestId === requestId) ended.abort(); };
  // Closing the tab or stopping the page takes the window in the app down.
  chrome.webRequest.onErrorOccurred.addListener(end, { ...PAGES, tabId });
  try {
    if (!await isSignInOn()) return {};
    const tab = await chrome.tabs.get(tabId);
    // Nothing comes to the front for a page that is not there itself.
    if (!tab.active || !(await chrome.windows.get(tab.windowId)).focused) return {};
    if (place in await leftToChrome()) return {};
    const { login: chosen } = await call('sign-in', { url: frameURL({ tab, frameId, url }) },
      (request) => sendUntil(ended.signal, request));
    if (chosen) return { authCredentials: { username: chosen.username, password: chosen.password } };
    await leaveToChrome(place);
    return {};
  } catch {
    return {};
  } finally {
    chrome.webRequest.onErrorOccurred.removeListener(end);
  }
}

chrome.webRequest.onAuthRequired.addListener((details, answer) => { signIn(details).then(answer); }, PAGES, ['asyncBlocking']);

const handlers = {
  // From the popup.
  'status': () => status(),
  'popup-list': async (m) => {
    const url = await tabURL(m.tabId);
    const { notice, field } = opening?.tabId === m.tabId && opening.url === url ? opening : {};
    opening = undefined;
    const found = (await logins(field?.url ?? url)).map(summary);
    return { url, logins: field?.kind === 'code' ? found.filter((l) => l.hasTOTP) : found, notice, field };
  },
  // The app writes the clipboard, so the copy is cleared later and stays on this Mac.
  'popup-copy': async (m) => call('copy', { id: m.id, field: m.field, url: await tabURL(m.tabId) }),
  'popup-fill': (m) => (m.field ? fillField(m.tabId, m.field, m.id) : fillTab(m.tabId, m.id)),
  // The saved site that this one only looks like, or the user's word that it is no imitation.
  'lookalike': async (m) => {
    const url = await tabURL(m.tabId), site = new URL(url).origin;
    return await trusted.has(url) ? { site, trusted: true } : { site, ...await call('check-site', { url }) };
  },
  // `m.site` is what the popup showed. The tab may have gone elsewhere since.
  'trust-site': async (m) => {
    if (new URL(await tabURL(m.tabId)).origin !== m.site) throw new VaultKeepError('page-changed');
    await trusted.add(m.site);
  },
  'trust-remove': (m) => trusted.remove(m.site),
  'add-site': async (m) => addSite(await tabURL(m.tabId)),
  'add-provider': async (m) => addSite(await tabURL(m.tabId), 'add-provider'),
  'add-site-answer': async (m) => addSiteAnswer(await tabURL(m.tabId)),
  'unsaved-list': () => unsaved.list(),
  'unsaved-dismiss': (m) => unsaved.dismiss(m.id),
  'never-state': async (m) => {
    const url = await tabURL(m.tabId);
    return { site: new URL(url).origin, off: await never.has(url) };
  },
  'never-remove': async (m) => {
    const url = await tabURL(m.tabId);
    try {
      await never.remove(url);
    } catch {
      throw new VaultKeepError('storage-failed');
    }
  },
  /** Whether Chrome's own question for a password comes to VaultKeep first, after turning that on or off as `m.on` says. */
  'sign-in': async (m) => {
    if (typeof m.on === 'boolean') {
      await chrome.storage.local.set({ signIn: m.on });
      await chrome.storage.session.remove(LEFT_TO_CHROME);
    }
    return { on: await isSignInOn() };
  },
  // From the popup and content scripts. The app stores the password with the page it is for, if that is a web page.
  'generate': async (m, sender) => {
    const url = sender.tab ? sender.url : await tabURL(m.tabId).catch(() => undefined);
    // Only the popup can have the app copy the new password; the app then does not send it back.
    if (m.copy && sender.tab) throw new VaultKeepError('bad-request');
    // The page's rules go to the app as the content script bounded them; the popup has no field to read any from.
    const rules = sender.tab ? m.rules : undefined;
    const wanted = m.copy ? choicesRequest(await choices.load()) : { length: m.length };
    const result = await call('generate-password', { ...wanted, url: url && isWebURL(url) ? url : undefined, copy: m.copy, rules });
    // An app from before the choices says nothing about them.
    return wanted.choices && result.choicesKept === undefined ? { ...result, outdated: true } : result;
  },
  /** What the popup's passwords are like, after changing it to `m.choices` if there are any. */
  'password-choices': (m) => (m.choices ? choices.save(m.choices) : choices.load()),

  // From content scripts; the URL is the sender's frame.
  'list': async (_m, sender) => ({ logins: (await logins(frameURL(sender))).map(summary) }),
  'credentials': async (m, sender) => {
    const url = frameURL(sender);
    const l = await login(url, m.id);
    // For the app's list of what was used last. An older app does not know this, and the fill does not wait for it.
    call('used-login', { id: m.id, url }).catch(() => {});
    return { username: l.username, password: l.password };
  },
  // What tells the cards apart. The app never sends a number for this.
  'list-cards': async (_m, sender) => ({
    cards: (await call('get-cards', { url: cardURL(sender) })).cards
      .map(({ id, title, lastDigits }) => ({ id, title, lastDigits })),
  }),
  // The app asks its user each time, also about the security code.
  'fill-card': (m, sender) => call('fill-card', { id: m.id, url: cardURL(sender), asksForCode: m.asksForCode === true }),
  'totp': async (m, sender) => call('get-totp', { id: m.id, url: frameURL(sender) }),
  'save': (m, sender) => {
    const url = frameURL(sender);
    if (typeof m.password !== 'string' || !m.password) throw new VaultKeepError('bad-request');
    const username = typeof m.username === 'string' ? m.username : '';
    const key = JSON.stringify([new URL(url).origin, username, m.password]);
    let answer = saving.get(key);
    if (answer) {
      showPrompt();
    } else {
      answer = saveLogin(url, username, m.password).finally(() => saving.delete(key));
      saving.set(key, answer);
    }
    return answer;
  },
};

const popupOnly = new Set(['status', 'popup-list', 'popup-copy', 'popup-fill', 'unsaved-list', 'unsaved-dismiss',
  'never-state', 'never-remove', 'add-site', 'add-provider', 'add-site-answer', 'password-choices', 'sign-in',
  'lookalike', 'trust-site', 'trust-remove']);

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  const handler = handlers[message?.type];
  if (sender.id !== chrome.runtime.id || !handler) return false;
  // Extension pages have no tab; content scripts must not reach popup-only actions.
  if (popupOnly.has(message.type) && sender.tab) return false;
  if (!popupOnly.has(message.type) && message.type !== 'generate' && !sender.tab) return false;
  new Promise((resolve) => resolve(handler(message, sender))).then(
    (result) => sendResponse({ ok: true, result }),
    (error) => sendResponse({ ok: false, error: error instanceof VaultKeepError ? error.code : 'internal-error' }),
  );
  return true;
});

chrome.runtime.onConnect.addListener((port) => {
  // Only our own connect window: content scripts have the URL of their page.
  if (port.name === 'connect' && port.sender?.url === chrome.runtime.getURL('connect.html')) connect(port);
});
