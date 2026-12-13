// Pure, browser-global-free controller for the toolbar popup. Manages connection status,
// matching logins, search filtering, clipboard actions, live TOTP countdowns, and lifecycle teardown.

export const GENERIC_ERROR_MESSAGE = 'VaultKeep is unavailable. Please try again.';

export const MESSAGES = Object.freeze({
  'app-not-running': 'Open VaultKeep on this Mac to use your passwords.',
  'host-not-installed': 'The VaultKeep browser helper is not installed. See the extension README.',
  'locked': 'VaultKeep is locked. Unlock it in the app.',
  'denied': 'Connection was declined in VaultKeep.',
  'unknown-client': 'This browser is no longer connected to VaultKeep.',
  'unsupported-page': 'VaultKeep works on http and https pages only.',
  'no-fields': 'No login fields found on this page.',
  'not-found': 'That login could not be found.',
  'bad-mac': 'Could not verify the response from VaultKeep. Try reconnecting.',
  'stale-request': 'The request timed out. Please try again.',
  'replayed-nonce': 'The request could not be verified. Please try again.',
  'bad-request': 'VaultKeep could not process this request.',
  'message-too-large': 'This request is too large for VaultKeep to process.',
  'save-failed': 'VaultKeep could not save the login.',
  'cross-origin-frame': 'VaultKeep cannot fill credentials in a cross-origin frame.',
  'internal-error': 'VaultKeep encountered an unexpected error.',
  'extension-unavailable': 'The VaultKeep extension is unavailable. Try reopening the popup.',
});

class PopupError extends Error {
  constructor(code) {
    super(code);
    this.name = 'PopupError';
    this.code = code;
  }
}

/** Maps a known error code to user-facing copy without leaking raw errors or prototype properties. */
export function formatErrorMessage(code) {
  if (typeof code === 'string' && Object.hasOwn(MESSAGES, code)) {
    return MESSAGES[code];
  }
  return GENERIC_ERROR_MESSAGE;
}

function extractHost(url) {
  if (typeof url !== 'string' || !url) return '';
  try {
    return new URL(url).host;
  } catch {
    return '';
  }
}

function clampRemaining(value) {
  const seconds = Number(value);
  if (!Number.isFinite(seconds)) return 1;
  return Math.max(1, Math.min(300, Math.floor(seconds)));
}

function errorCodeFrom(error) {
  if (typeof error === 'string') return error;
  if (error instanceof PopupError && typeof error.code === 'string') return error.code;
  if (error && typeof error.code === 'string') return error.code;
  return 'internal-error';
}

/**
 * Creates a popup controller wired to injected DOM, messaging, clipboard, and timer dependencies.
 * Never touches browser globals (`window`, `document`, `chrome`, `navigator`) directly.
 */
export function createPopupController({
  doc,
  win,
  sendMessage,
  queryActiveTab,
  writeClipboard,
  setTimeout: scheduleTimeout = (...args) => globalThis.setTimeout(...args),
  clearTimeout: cancelTimeout = (id) => globalThis.clearTimeout(id),
  setInterval: scheduleInterval = (...args) => globalThis.setInterval(...args),
  clearInterval: cancelInterval = (id) => globalThis.clearInterval(id),
  now = () => Date.now(),
}) {
  const $ = (id) => doc.getElementById(id);

  let destroyed = false;
  let tabId;
  let logins = [];
  let loadSeq = 0;
  let renderSeq = 0;
  let toastTimer = null;
  const rowTimers = new Map();

  function cancelRowTimer(btn) {
    if (!rowTimers.has(btn)) return;
    cancelInterval(rowTimers.get(btn));
    rowTimers.delete(btn);
  }

  function clearRowTimers() {
    for (const timerId of rowTimers.values()) {
      cancelInterval(timerId);
    }
    rowTimers.clear();
  }

  function clearToastTimer() {
    if (toastTimer === null) return;
    cancelTimeout(toastTimer);
    toastTimer = null;
  }

  function clearLoginsState() {
    clearRowTimers();
    renderSeq += 1;
    logins = [];
    $('logins').replaceChildren();
    const searchEl = $('search');
    searchEl.value = '';
    searchEl.hidden = true;
  }

  async function ask(message) {
    let response;
    try {
      response = await sendMessage(message);
    } catch {
      throw new PopupError('extension-unavailable');
    }
    if (!response || typeof response !== 'object' || !response.ok) {
      const code = typeof response?.error === 'string' ? response.error : 'internal-error';
      throw new PopupError(code);
    }
    return response.result;
  }

  function showMessage(code) {
    const messageEl = $('message');
    messageEl.textContent = formatErrorMessage(code);
    messageEl.hidden = false;
  }

  function handleError(error) {
    if (destroyed) return;
    const code = errorCodeFrom(error);
    if (code === 'unknown-client' || code === 'locked') {
      clearLoginsState();
      $('connect').hidden = code !== 'unknown-client';
    }
    showMessage(code);
  }

  function toast(text) {
    if (destroyed) return;
    const toastEl = $('toast');
    toastEl.textContent = text;
    clearToastTimer();
    toastTimer = scheduleTimeout(() => {
      toastTimer = null;
      if (!destroyed) $('toast').textContent = '';
    }, 2000);
  }

  async function copy(text, what) {
    await writeClipboard(text);
    if (destroyed) return;
    toast(`${what} copied`);
  }

  function actionButton(label, onClick) {
    const btn = doc.createElement('button');
    btn.textContent = label;
    btn.addEventListener('click', () => {
      Promise.resolve(onClick(btn)).catch(handleError);
    });
    return btn;
  }

  async function showCode(login, btn, seq) {
    if (destroyed || btn.disabled) return;
    btn.disabled = true;
    let result;
    try {
      result = await ask({ type: 'popup-totp', tabId, id: login.id });
    } finally {
      if (!destroyed && seq === renderSeq) {
        btn.disabled = false;
      }
    }
    if (destroyed || seq !== renderSeq) return;

    if (typeof result?.code !== 'string' || !result.code) {
      throw new PopupError('internal-error');
    }
    const code = result.code;
    const initialRemaining = clampRemaining(result.remaining);
    const startedAt = now();
    let secondsLeft = initialRemaining;

    cancelRowTimer(btn);

    const renderCountdown = (secs) => {
      const span = doc.createElement('span');
      span.className = 'code';
      span.textContent = code;
      btn.replaceChildren(span, ` ${secs}s`);
    };

    renderCountdown(secondsLeft);

    const timerId = scheduleInterval(() => {
      if (destroyed || seq !== renderSeq) {
        cancelRowTimer(btn);
        return;
      }
      const elapsed = Math.max(0, Math.floor((now() - startedAt) / 1000));
      secondsLeft = Math.min(secondsLeft - 1, initialRemaining - elapsed);
      if (secondsLeft <= 0) {
        cancelRowTimer(btn);
        btn.textContent = 'Code';
        return;
      }
      renderCountdown(secondsLeft);
    }, 1000);
    rowTimers.set(btn, timerId);

    // Schedule countdown before clipboard write so clipboard failures never freeze an expired code.
    await copy(code, 'Code');
  }

  function render() {
    if (destroyed) return;
    clearRowTimers();
    renderSeq += 1;
    const seq = renderSeq;

    const searchEl = $('search');
    const query = (typeof searchEl.value === 'string' ? searchEl.value : '').trim().toLowerCase();
    const shown = logins.filter((login) => {
      if (!query) return true;
      const title = typeof login?.title === 'string' ? login.title.toLowerCase() : '';
      const username = typeof login?.username === 'string' ? login.username.toLowerCase() : '';
      return title.includes(query) || username.includes(query);
    });

    const items = shown.map((login) => {
      const li = doc.createElement('li');

      const title = doc.createElement('div');
      title.className = 'title';
      title.textContent = typeof login?.title === 'string' ? login.title : '';

      const user = doc.createElement('div');
      user.className = 'user';
      user.textContent = typeof login?.username === 'string' ? login.username : '';

      const actions = doc.createElement('div');
      actions.className = 'actions';
      actions.append(
        actionButton('Fill', async (btn) => {
          if (destroyed || btn.disabled) return;
          btn.disabled = true;
          try {
            await ask({ type: 'popup-fill', tabId, id: login.id });
            if (destroyed || seq !== renderSeq) return;
            win?.close?.();
          } finally {
            if (!destroyed && seq === renderSeq) btn.disabled = false;
          }
        }),
        actionButton('Copy username', async () => {
          const username = typeof login?.username === 'string' ? login.username : '';
          if (!username.trim()) {
            toast('No username to copy');
            return;
          }
          await copy(username, 'Username');
        }),
        actionButton('Copy password', async (btn) => {
          if (destroyed || btn.disabled) return;
          btn.disabled = true;
          try {
            const result = await ask({ type: 'popup-secret', tabId, id: login.id, field: 'password' });
            if (destroyed || seq !== renderSeq) return;
            if (typeof result?.value !== 'string' || !result.value) {
              throw new PopupError('internal-error');
            }
            await copy(result.value, 'Password');
          } finally {
            if (!destroyed && seq === renderSeq) btn.disabled = false;
          }
        }),
      );

      if (login?.hasTOTP) {
        actions.append(actionButton('Code', (btn) => showCode(login, btn, seq)));
      }

      li.append(title, user, actions);
      return li;
    });

    const listEl = $('logins');
    if (items.length) {
      listEl.replaceChildren(...items);
    } else {
      const empty = doc.createElement('li');
      empty.className = 'user';
      empty.textContent = logins.length ? 'No matches.' : 'No saved logins for this site.';
      listEl.replaceChildren(empty);
    }
  }

  async function load() {
    if (destroyed) return;
    const seq = ++loadSeq;
    const isStale = () => destroyed || seq !== loadSeq;

    const messageEl = $('message');
    const connectEl = $('connect');
    const searchEl = $('search');
    const siteEl = $('site');

    messageEl.hidden = true;

    let tab;
    try {
      const tabs = await queryActiveTab();
      tab = Array.isArray(tabs) ? tabs[0] : tabs;
    } catch {
      if (isStale()) return;
      tab = undefined;
    }
    if (isStale()) return;

    tabId = tab?.id;

    try {
      const status = await ask({ type: 'status' });
      if (isStale()) return;

      if (!status?.associated) {
        clearLoginsState();
        siteEl.textContent = '';
        messageEl.textContent = 'Connect this browser to VaultKeep. The app asks you to approve it each time the browser starts.';
        messageEl.hidden = false;
        connectEl.hidden = false;
        return;
      }

      connectEl.hidden = true;
      if (status.state === 'locked') {
        handleError(new PopupError('locked'));
        return;
      }

      if (tabId === undefined || tabId === null) {
        clearLoginsState();
        siteEl.textContent = '';
        showMessage('unsupported-page');
        return;
      }

      const result = await ask({ type: 'popup-list', tabId });
      if (isStale()) return;

      siteEl.textContent = extractHost(result?.url);
      logins = Array.isArray(result?.logins) ? result.logins : [];
      searchEl.hidden = false;
      render();
      if (typeof searchEl.focus === 'function') searchEl.focus();
    } catch (error) {
      if (isStale()) return;
      const code = errorCodeFrom(error);
      if (code !== 'unknown-client' && code !== 'locked') {
        clearLoginsState();
        siteEl.textContent = '';
      }
      handleError(error);
    }
  }

  async function onConnectClick() {
    const btn = $('connect');
    if (destroyed || btn.disabled) return;
    btn.disabled = true;
    const messageEl = $('message');
    messageEl.textContent = 'Approve the connection in VaultKeep…';
    messageEl.hidden = false;
    try {
      await ask({ type: 'associate' });
      if (destroyed) return;
      await load();
    } catch (error) {
      handleError(error);
    } finally {
      if (!destroyed) btn.disabled = false;
    }
  }

  function onSearchKeydown(event) {
    if (destroyed || event?.key !== 'Escape') return;
    const searchEl = $('search');
    if (searchEl.value) {
      event.preventDefault?.();
      searchEl.value = '';
      render();
    }
  }

  async function onGenerateClick() {
    const btn = $('generate');
    if (destroyed || btn.disabled) return;
    btn.disabled = true;
    try {
      const result = await ask({ type: 'generate' });
      if (destroyed) return;
      if (typeof result?.password !== 'string' || !result.password) {
        throw new PopupError('internal-error');
      }
      await copy(result.password, 'New password');
    } catch (error) {
      handleError(error);
    } finally {
      if (!destroyed) btn.disabled = false;
    }
  }

  const connectEl = $('connect');
  const searchEl = $('search');
  const generateEl = $('generate');

  connectEl.addEventListener('click', onConnectClick);
  searchEl.addEventListener('input', render);
  searchEl.addEventListener('keydown', onSearchKeydown);
  generateEl.addEventListener('click', onGenerateClick);

  function destroy() {
    if (destroyed) return;
    destroyed = true;
    loadSeq += 1;
    renderSeq += 1;
    clearRowTimers();
    clearToastTimer();
    connectEl.removeEventListener?.('click', onConnectClick);
    searchEl.removeEventListener?.('input', render);
    searchEl.removeEventListener?.('keydown', onSearchKeydown);
    generateEl.removeEventListener?.('click', onGenerateClick);
  }

  return { load, render, destroy };
}
