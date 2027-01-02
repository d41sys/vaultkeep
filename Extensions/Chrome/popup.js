// Toolbar popup: connection status, the active tab's matching logins, search, copy, fill and one-time codes.

import { matches, searchWords } from './lib/search.js';

const MESSAGES = {
  'folder-unreachable': 'macOS refused Chrome’s helper access to VaultKeep’s folder.',
  'app-not-running': 'Open VaultKeep on this Mac to use your passwords.',
  'host-not-installed': 'Chrome is not set up for VaultKeep. In VaultKeep, open Settings, Browser, and click Connect Chrome.',
  'locked': 'VaultKeep is locked. Unlock it in the app.',
  'unknown-client': 'Connect this browser to VaultKeep. The app asks you to approve it each time the browser or VaultKeep restarts.',
  'bad-mac': 'VaultKeep did not recognise this browser. Connect it again.',
  'unsupported-page': 'VaultKeep works on http and https pages only.',
  'no-fields': 'No login fields found on this page.',
  'no-field': 'VaultKeep cannot fill this field.',
  'click-again': 'Right-click the field again, then choose from the VaultKeep menu.',
  'empty': 'This login has nothing for this field.',
  'no-code': 'No login for this site has a one-time code.',
  'cross-origin-frame': 'This field belongs to another site inside the page, so VaultKeep does not fill it.',
  'choose-login': 'Choose the login for the field you right-clicked.',
  'save-failed': 'VaultKeep could not save the password, so none was generated.',
  'copy-failed': 'VaultKeep could not put it on the clipboard. Copy it in the app.',
  'not-found': 'That login is no longer saved for this site.',
  'storage-failed': 'Chrome could not change this setting. Saving is still off for this site.',
  'sign-in-failed': 'Chrome could not change this setting.',
  'page-changed': 'Nothing was changed: the tab shows another site now. Open this window again.',
};

const UNSAVED_REASONS = {
  // For these the app never compared it with the vault, so it may be saved already.
  'locked': 'Not checked: VaultKeep was locked.',
  'not-associated': 'Not checked: this browser was not connected.',
  'unknown-client': 'Not checked: this browser was not connected.',
  'bad-mac': 'Not checked: this browser was not connected.',
  'busy': 'Another VaultKeep prompt was open.',
  'app-not-running': 'Not checked: VaultKeep was not running.',
  'host-not-installed': 'The browser helper was not installed.',
  'save-failed': 'VaultKeep could not write it to disk.',
  'interrupted': 'No answer came back from VaultKeep.',
  'never-failed': 'Chrome could not remember “Never for this site”, so VaultKeep will ask again.',
};

const $ = (id) => document.getElementById(id);
let tabId;
let logins = [];
/** The right-clicked field the popup was opened for, if any; its `kind` is 'username', 'password' or 'code'. */
let field;
let toastTimer = 0;

async function ask(message) {
  const response = await chrome.runtime.sendMessage(message);
  if (!response?.ok) throw new Error(response?.error ?? 'internal-error');
  return response.result;
}

const describe = (code) => MESSAGES[code] ?? 'VaultKeep could not do that. Try again.';

function say(code) {
  $('message').textContent = describe(code);
  $('message').hidden = false;
  $('toast').textContent = '';
  if (code === 'unknown-client' || code === 'bad-mac') $('connect').hidden = false;
}

function toast(text) {
  $('message').hidden = true;
  $('toast').textContent = text;
  clearTimeout(toastTimer);
  // A sentence takes longer to read than a word or two.
  toastTimer = setTimeout(() => { $('toast').textContent = ''; }, text.length > 40 ? 8000 : 2000);
}

/** Has the app copy one field; the popup never puts anything on the clipboard itself. */
async function copy(login, field, what) {
  const result = await ask({ type: 'popup-copy', tabId, id: login.id, field });
  toast(`${what} copied`);
  return result;
}

function button(label, onClick) {
  const b = document.createElement('button');
  b.textContent = label;
  b.addEventListener('click', () => onClick(b).catch((e) => say(e.message)));
  return b;
}

async function showCode(login, b) {
  const { code, remaining } = await copy(login, 'totp', 'Code');
  b.textContent = '';
  const span = document.createElement('span');
  span.className = 'code';
  span.textContent = code;
  b.append(span, ` ${remaining}s`);
  // Clicking again fetches and copies the current code.
  setTimeout(() => { b.textContent = 'Code'; }, remaining * 1000);
}

/** "Sign in with Google (ada@example.com)", for a login that has no password of its own. */
const signsInWith = ({ provider, username }) => `Sign in with ${provider}${username ? ` (${username})` : ''}`;

function render() {
  const words = searchWords($('search').value);
  const shown = logins.filter((l) => matches(words, [l.title, l.username]));
  const items = shown.map((login) => {
    const li = document.createElement('li');
    const title = document.createElement('div');
    title.className = 'title';
    title.textContent = login.title;
    const user = document.createElement('div');
    user.className = 'user';
    user.textContent = user.title = login.provider ? signsInWith(login) : login.username;
    const actions = document.createElement('div');
    actions.className = 'actions';
    // Nothing to press for a provider: the page has that button.
    const hasPassword = !login.provider;
    actions.append(
      ...(hasPassword || field?.kind === 'code' ? [button(field ? `Fill ${field.kind}` : 'Fill', async () => {
        await ask({ type: 'popup-fill', tabId, id: login.id, field });
        window.close();
      })] : []),
      ...(login.username ? [button('Copy username', () => copy(login, 'username', 'Username'))] : []),
      ...(hasPassword ? [button('Copy password', () => copy(login, 'password', 'Password'))] : []),
    );
    if (login.hasTOTP) actions.append(button('Code', (b) => showCode(login, b)));
    li.append(title, user, ...(actions.children.length ? [actions] : []));
    return li;
  });
  $('logins').replaceChildren(...items);
  if (!shown.length) {
    const li = document.createElement('li');
    li.className = 'user';
    li.textContent = logins.length ? 'No matches.' : 'No saved logins for this site.';
    $('logins').append(li);
  }
}

/** Submitted logins that could not be saved. Shown whatever state the app is in. */
async function showUnsaved() {
  const entries = await ask({ type: 'unsaved-list' });
  $('unsaved').hidden = !entries.length;
  $('unsaved-list').replaceChildren(...entries.map(({ id, host, username, reason }) => {
    const li = document.createElement('li');
    const text = document.createElement('div');
    const title = document.createElement('div');
    title.className = 'title';
    title.textContent = host;
    title.title = host;
    const user = document.createElement('div');
    user.className = 'user';
    user.textContent = username;
    user.title = username;
    const why = document.createElement('div');
    why.className = 'reason';
    why.textContent = UNSAVED_REASONS[reason] ?? 'VaultKeep could not save it.';
    text.append(title, ...(username ? [user] : []), why);
    const dismiss = button('Dismiss', async () => {
      await ask({ type: 'unsaved-dismiss', id });
      await showUnsaved();
    });
    dismiss.setAttribute('aria-label', `Dismiss ${username} ${host}`);
    li.append(text, dismiss);
    return li;
  }));
}

/** Whether saving is off on the tab's site. It is the browser's own setting, so it is shown whatever the app does. */
async function showNever() {
  let state;
  try {
    state = await ask({ type: 'never-state', tabId });
  } catch {
    return; // Not a web page.
  }
  if (!state.off) return;
  $('never-text').textContent = `VaultKeep does not offer to save logins on ${state.site}.`;
  $('never').hidden = false;
}

const ADD_ANSWERS = {
  'pending': 'Answer in VaultKeep.',
  'declined': 'Nothing was saved for this site.',
  'locked': 'Not added: VaultKeep is locked.',
  'busy': 'Not added: another VaultKeep window is open. Answer it first.',
  'not-found': 'Not added: that login is no longer in VaultKeep.',
  'save-failed': 'VaultKeep could not save the change. Open VaultKeep to see why.',
  'unknown-client': 'Not added: this browser is not connected to VaultKeep.',
  'bad-mac': 'Not added: connect this browser to VaultKeep again.',
  'host-not-installed': 'Not added: Chrome is not set up for VaultKeep. In VaultKeep, open Settings, Browser, and click Connect Chrome.',
  'app-not-running': 'Not added: VaultKeep is not running.',
  // An app from before this request does not know it.
  'bad-request': 'Not added: update VaultKeep on this Mac, then try again.',
};

function sayAdded(text) {
  $('added-text').textContent = text;
  $('added').hidden = false;
}

/** Shows what became of "Add this site to a login" or "I sign in here with…", which may have been asked in an earlier popup. */
async function showAdded() {
  let answer;
  try {
    answer = await ask({ type: 'add-site-answer', tabId });
  } catch {
    return; // Not a web page.
  }
  if (!answer) return;
  const { result, login } = answer;
  if (result !== 'added') return sayAdded(ADD_ANSWERS[result] ?? 'Not added: VaultKeep could not do that. Try again.');
  if (login.provider) return sayAdded(`Saved. On this site VaultKeep now says: ${signsInWith(login)}.`);
  const who = login.username ? ` (${login.username})` : '';
  sayAdded(`Added this site to “${login.title}”${who}. Chrome can fill it here now.`);
}

async function list() {
  const result = await ask({ type: 'popup-list', tabId });
  $('site').textContent = new URL(result.url).host;
  logins = result.logins;
  field = result.field;
  $('search').hidden = false;
  render();
  // Offered where there is nothing to fill; otherwise it is in the menu.
  $('add').hidden = $('add-provider').hidden = logins.length > 0;
  $('more').hidden = !logins.length;
  $('lookalike').hidden = $('trusted').hidden = true;
  // An app from before this does not know the question.
  if (!logins.length) await warnOfLookalike().catch(() => {});
  return result;
}

/** The site that the warning, or the word that there is none, is about. */
let comparedSite;

/** Says why there is nothing to fill where the address only looks like that of a saved site. */
async function warnOfLookalike() {
  const { site, original, trusted } = await ask({ type: 'lookalike', tabId });
  if (logins.length) return;
  comparedSite = site;
  if (trusted) return showTrusted();
  $('trusted').hidden = true;
  if (!original) return;
  $('lookalike-title').textContent = `This is not ${original}, where you have a login.`;
  $('lookalike').hidden = false;
}

function showTrusted() {
  $('lookalike').hidden = true;
  $('trusted-text').textContent = `You trust ${comparedSite}, so its address is not compared with your saved sites.`;
  $('trusted').hidden = false;
}

async function addSite(type) {
  const buttons = ['add', 'add-item', 'add-provider'].map($);
  $('menu').hidePopover?.();
  for (const b of buttons) b.disabled = true;
  sayAdded(ADD_ANSWERS.pending);
  try {
    await ask({ type, tabId });
    await showAdded();
    await list();
  } catch (e) {
    $('added').hidden = true;
    say(e.message);
  }
  for (const b of buttons) b.disabled = false;
}

async function load() {
  $('message').hidden = true;
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  tabId = tab?.id;
  await showNever();
  await showAdded();
  try {
    const status = await ask({ type: 'status' });
    if (!status.associated) return say('unknown-client');
    if (status.state === 'locked') return say('locked');
    // Only now: before this the app could not generate anything.
    $('footer').hidden = false;
    await Promise.all([showShortcut(), showSignIn()]);
    const result = await list();
    if (result.notice ?? field) say(result.notice ?? 'choose-login');
  } catch (e) {
    say(e.message);
  }
}

/** The key that fills, as the user has it set in Chrome. */
async function showShortcut() {
  const commands = await chrome.commands.getAll();
  const key = commands.find((c) => c.name === 'fill-login')?.shortcut;
  $('shortcut').textContent = key
    ? `Press ${key} to fill the login for a page.`
    : 'No shortcut is set for filling. To set one, open chrome://extensions/shortcuts.';
  $('shortcut').hidden = false;
}

/** Chrome's setting, not the app's: without an answer there is no switch, and the popup works as ever. */
async function showSignIn() {
  const setting = await ask({ type: 'sign-in' }).catch(() => undefined);
  if (!setting) return;
  $('sign-in-on').checked = setting.on === true;
  $('sign-in').hidden = false;
}

$('sign-in-on').addEventListener('change', async () => {
  const wanted = $('sign-in-on').checked;
  try {
    await ask({ type: 'sign-in', on: wanted });
  } catch {
    $('sign-in-on').checked = !wanted;
    say('sign-in-failed');
  }
});

// Approving happens in the app, which takes the focus and would close this popup: a small window of its own stays.
$('connect').addEventListener('click', async () => {
  // Two quick clicks would open two windows before the first can be found.
  $('connect').disabled = true;
  try {
    const url = chrome.runtime.getURL('connect.html');
    const [open] = await chrome.runtime.getContexts({ documentUrls: [url] });
    if (open) await chrome.windows.update(open.windowId, { focused: true });
    else await chrome.windows.create({ url, type: 'popup', width: 380, height: 300 });
    window.close();
  } catch (e) {
    $('connect').disabled = false;
    say(e.message);
  }
});

$('trust').addEventListener('click', async () => {
  try {
    await ask({ type: 'trust-site', tabId, site: comparedSite });
    showTrusted();
  } catch (e) {
    say(e.message);
  }
});
$('warn-again').addEventListener('click', async () => {
  try {
    await ask({ type: 'trust-remove', site: comparedSite });
    await warnOfLookalike();
  } catch (e) {
    say(e.message);
  }
});

$('search').addEventListener('input', render);
$('add').addEventListener('click', () => addSite('add-site'));
$('add-item').addEventListener('click', () => addSite('add-site'));
$('add-provider').addEventListener('click', () => addSite('add-provider'));

// It answers in its own place: the message below may still say that VaultKeep is locked.
$('never-off').addEventListener('click', async () => {
  try {
    await ask({ type: 'never-remove', tabId });
    $('never-text').textContent = 'VaultKeep will offer to save here again.';
    $('never-off').hidden = true;
  } catch (e) {
    $('never-text').textContent = describe(e.message);
  }
});

/** The last change of a choice, which has to be stored before a password is made. */
let changing = Promise.resolve();

/** Why a new password is not what was asked for; the app gives a length only when the site's rules made it another. */
function changedByRules({ length, choicesKept, outdated }) {
  if (outdated) return 'Update VaultKeep on this Mac to choose more than the length.';
  if (length < 8) return `This site allows only ${length} characters.`;
  if (choicesKept === false) return `The rules of this site changed what you chose${length ? `: it has ${length} characters` : ''}.`;
  return length ? `The rules of this site made it ${length} characters long.` : '';
}

$('generate').addEventListener('click', async () => {
  try {
    await changing;
    const why = changedByRules(await ask({ type: 'generate', tabId, copy: true }));
    toast(why ? `New password copied. ${why}` : 'New password copied');
  } catch (e) {
    say(e.message);
  }
});

function showChoices({ kind, length, symbols, lookAlikes, words }) {
  $('kind-characters').checked = kind === 'characters';
  $('kind-words').checked = kind === 'words';
  $('characters').hidden = kind !== 'characters';
  $('of-words').hidden = kind !== 'words';
  $('length').value = length;
  $('symbols').checked = symbols;
  $('no-look-alikes').checked = !lookAlikes;
  $('words').value = words;
}

$('choose').addEventListener('click', async () => {
  const opens = $('choices').hidden;
  try {
    if (opens) showChoices(await ask({ type: 'password-choices' }));
    $('choices').hidden = !opens;
    $('choose').setAttribute('aria-expanded', String(opens));
  } catch (e) {
    say(e.message);
  }
});

$('choices').addEventListener('change', () => {
  const choices = {
    kind: $('kind-words').checked ? 'words' : 'characters',
    length: $('length').valueAsNumber,
    symbols: $('symbols').checked,
    lookAlikes: !$('no-look-alikes').checked,
    words: $('words').valueAsNumber,
  };
  // Shown again as stored: a number out of range becomes the nearest one in it.
  changing = ask({ type: 'password-choices', choices }).then(showChoices).catch((e) => say(e.message));
});
// Return in a number field would load the popup again.
$('choices').addEventListener('submit', (e) => e.preventDefault());

// An app that hangs takes the question and never answers it.
const waiting = setTimeout(() => { $('waiting').textContent = 'Waiting for VaultKeep…'; }, 1000);
// All parts at once: one that came later would push the others away from under a click, which could then fill a login.
Promise.all([showUnsaved().catch((e) => say(e.message)), load()]).finally(() => {
  clearTimeout(waiting);
  $('waiting').textContent = '';
  $('parts').hidden = false;
  if (!$('search').hidden) $('search').focus();
});
