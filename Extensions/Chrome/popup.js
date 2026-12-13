// Toolbar popup: connection status, the active tab's matching logins, search, copy, fill and one-time codes.

const MESSAGES = {
  'app-not-running': 'Open VaultKeep on this Mac to use your passwords.',
  'host-not-installed': 'The VaultKeep browser helper is not installed. See the extension README.',
  'locked': 'VaultKeep is locked. Unlock it in the app.',
  'denied': 'Connection was declined in VaultKeep.',
  'unknown-client': 'This browser is no longer connected to VaultKeep.',
  'unsupported-page': 'VaultKeep works on http and https pages only.',
  'no-fields': 'No login fields found on this page.',
};

const $ = (id) => document.getElementById(id);
let tabId;
let logins = [];
let warnings = [];
let generateMode = 'characters';
let toastTimer = 0;

async function ask(message) {
  const response = await chrome.runtime.sendMessage(message);
  if (!response?.ok) throw new Error(response?.error ?? 'internal-error');
  return response.result;
}

function say(code) {
  $('message').textContent = MESSAGES[code] ?? `VaultKeep is unavailable (${code}).`;
  $('message').hidden = false;
}

function toast(text) {
  $('toast').textContent = text;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $('toast').textContent = ''; }, 2000);
}

async function copy(text, what) {
  await navigator.clipboard.writeText(text);
  toast(`${what} copied`);
}

function button(label, onClick) {
  const b = document.createElement('button');
  b.textContent = label;
  b.addEventListener('click', () => onClick(b).catch((e) => say(e.message)));
  return b;
}

async function showCode(login, b) {
  const { code, remaining } = await ask({ type: 'popup-totp', tabId, id: login.id });
  b.textContent = '';
  const span = document.createElement('span');
  span.className = 'code';
  span.textContent = code;
  b.append(span, ` ${remaining}s`);
  await copy(code, 'Code');
  // Clicking again fetches and copies the current code.
  setTimeout(() => { b.textContent = 'Code'; }, remaining * 1000);
}

function renderWarnings() {
  const container = $('warnings');
  if (!warnings.length) {
    container.hidden = true;
    container.replaceChildren();
    return;
  }
  const nodes = warnings.map((warning) => {
    const li = document.createElement('li');
    li.className = 'warning';
    const title = document.createElement('div');
    title.className = 'warning-title';
    title.textContent = warning.similarToHost ? `Look-alike domain (${warning.similarToHost})` : 'Look-alike domain warning';
    const body = document.createElement('div');
    body.className = 'warning-body';
    body.textContent = typeof warning.message === 'string' && warning.message
      ? warning.message
      : 'This address resembles one of your saved sites.';
    li.append(title, body);
    return li;
  });
  container.replaceChildren(...nodes);
  container.hidden = false;
}

function render() {
  const query = $('search').value.trim().toLowerCase();
  const shown = logins.filter((l) => !query || l.title.toLowerCase().includes(query) || l.username.toLowerCase().includes(query));
  const items = shown.map((login) => {
    const li = document.createElement('li');
    const title = document.createElement('div');
    title.className = 'title';
    title.textContent = login.title;
    const user = document.createElement('div');
    user.className = 'user';
    user.textContent = login.username;
    const actions = document.createElement('div');
    actions.className = 'actions';
    actions.append(
      button('Fill', async () => {
        await ask({ type: 'popup-fill', tabId, id: login.id });
        window.close();
      }),
      button('Copy username', () => copy(login.username, 'Username')),
      button('Copy password', async () => {
        const { value } = await ask({ type: 'popup-secret', tabId, id: login.id, field: 'password' });
        await copy(value, 'Password');
      }),
    );
    if (login.hasTOTP) actions.append(button('Code', (b) => showCode(login, b)));
    li.append(title, user, actions);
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

async function load() {
  $('message').hidden = true;
  warnings = [];
  renderWarnings();
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  tabId = tab?.id;
  try {
    const status = await ask({ type: 'status' });
    if (!status.associated) {
      $('message').textContent = 'Connect this browser to VaultKeep. The app asks you to approve it each time the browser starts.';
      $('message').hidden = false;
      $('connect').hidden = false;
      return;
    }
    $('connect').hidden = true;
    if (status.state === 'locked') return say('locked');
    const result = await ask({ type: 'popup-list', tabId });
    $('site').textContent = new URL(result.url).host;
    logins = result.logins;
    warnings = Array.isArray(result.warnings) ? result.warnings : [];
    renderWarnings();
    $('search').hidden = false;
    render();
    $('search').focus();
  } catch (e) {
    say(e.message);
  }
}

$('connect').addEventListener('click', async () => {
  $('connect').disabled = true;
  $('message').textContent = 'Approve the connection in VaultKeep…';
  try {
    await ask({ type: 'associate' });
    await load();
  } catch (e) {
    say(e.message);
  } finally {
    $('connect').disabled = false;
  }
});

$('search').addEventListener('input', render);

function setGenerateMode(mode) {
  generateMode = mode;
  const isPassphrase = mode === 'passphrase';
  $('mode-characters').classList.toggle('active', !isPassphrase);
  $('mode-characters').setAttribute('aria-pressed', String(!isPassphrase));
  $('mode-passphrase').classList.toggle('active', isPassphrase);
  $('mode-passphrase').setAttribute('aria-pressed', String(isPassphrase));
}

$('mode-characters').addEventListener('click', () => setGenerateMode('characters'));
$('mode-passphrase').addEventListener('click', () => setGenerateMode('passphrase'));

$('generate').addEventListener('click', async () => {
  try {
    const message = generateMode === 'passphrase'
      ? { type: 'generate', mode: 'passphrase', wordCount: 5 }
      : { type: 'generate', mode: 'characters' };
    const { password } = await ask(message);
    await copy(password, generateMode === 'passphrase' ? 'Passphrase' : 'New password');
  } catch (e) {
    say(e.message);
  }
});

load();
