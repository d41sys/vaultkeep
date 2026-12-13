// Content script: finds login, sign-up and one-time-code fields (including inside open shadow roots), offers an
// inline menu, fills with native input events, and offers submitted passwords to the app. Secrets are requested
// from the background only at fill time and are never logged or written into the page outside the target fields.

(() => {
  if (globalThis.__vaultkeepContent) return;
  globalThis.__vaultkeepContent = true;

  const F = globalThis.VaultKeepForms;
  const Guard = globalThis.VaultKeepUIGuard;

  function sameOriginAsTop() {
    try {
      return window.top === window || window.top.location.origin === location.origin;
    } catch {
      return false;
    }
  }

  // Never operate inside cross-origin iframes (the background checks again) or on non-web pages.
  if (!sameOriginAsTop() || !['https:', 'http:'].includes(location.protocol)) return;

  const FILLABLE_TYPES = new Set(['', 'text', 'email', 'tel', 'number', 'password']);

  // MARK: Field discovery

  /** Group of related inputs (one form, or the formless inputs of one document or shadow root). */
  let groups = [];
  /** input -> { group, kind: 'username' | 'password' | 'new-password' | 'otp' } */
  let roles = new WeakMap();
  const observedRoots = new WeakSet();
  /** Resolved per-site rule for this frame's host (fetched from background.js before initial scan). */
  let siteRule = null;

  function isPaused() {
    return siteRule?.paused === true;
  }

  function isSavePromptDisabled() {
    return isPaused() || siteRule?.disableSavePrompt === true;
  }

  function deepActiveElement() {
    let el = document.activeElement;
    while (el) {
      const shadow = shadowRootOf(el);
      if (!shadow || !shadow.activeElement) break;
      el = shadow.activeElement;
    }
    return el;
  }

  function shadowRootOf(el) {
    return chrome.dom?.openOrClosedShadowRoot ? chrome.dom.openOrClosedShadowRoot(el) : el.shadowRoot;
  }

  /** Calls `fn` on `root` and on every shadow root below it, skipping our own UI. */
  function forEachRoot(root, fn) {
    fn(root);
    for (const el of root.querySelectorAll('*')) {
      if (el === ui.host) continue;
      const shadow = shadowRootOf(el);
      if (shadow) forEachRoot(shadow, fn);
    }
  }

  function collectInputs(root, out) {
    forEachRoot(root, (r) => {
      observeRoot(r);
      for (const el of r.querySelectorAll('input')) {
        if (FILLABLE_TYPES.has(el.type) && !el.disabled && !el.readOnly) out.push(el);
      }
    });
    return out;
  }

  function labelOf(el) {
    const label = el.labels?.[0]?.textContent;
    if (label) return label.trim();
    const ids = el.getAttribute('aria-labelledby');
    if (!ids) return '';
    const root = el.getRootNode();
    return ids.split(/\s+/).map((id) => root.getElementById?.(id)?.textContent ?? '').join(' ').trim();
  }

  function isVisible(el) {
    if (!el.isConnected || el.offsetWidth === 0 || el.offsetHeight === 0) return false;
    const style = getComputedStyle(el);
    return style.visibility !== 'hidden' && style.display !== 'none';
  }

  function describe(el) {
    return {
      type: el.type,
      name: el.name,
      id: el.id,
      autocomplete: el.getAttribute('autocomplete') || '',
      placeholder: el.placeholder,
      ariaLabel: el.getAttribute('aria-label') || '',
      label: labelOf(el),
      maxLength: el.maxLength,
      inputMode: el.inputMode || el.getAttribute('inputmode') || '',
      visible: isVisible(el),
    };
  }

  function scan() {
    const byOwner = new Map();
    for (const el of collectInputs(document, [])) {
      const owner = el.form || el.getRootNode();
      if (!byOwner.has(owner)) byOwner.set(owner, []);
      byOwner.get(owner).push(el);
    }
    groups = [];
    roles = new WeakMap();
    for (const [owner, inputs] of byOwner) {
      const overrides = siteRule ? F.matchRuleSelectors(owner, inputs, siteRule) : undefined;
      const c = F.classify(inputs.map(describe), overrides);
      if (c.username < 0 && !c.passwords.length && !c.otp.length) continue;
      const group = {
        owner,
        username: c.username >= 0 ? inputs[c.username] : null,
        passwords: c.passwords.map((i) => inputs[i]),
        newPasswords: c.newPasswords,
        otp: c.otp.map((i) => inputs[i]),
      };
      groups.push(group);
      if (group.username) roles.set(group.username, { group, kind: 'username' });
      group.passwords.forEach((el, k) => roles.set(el, { group, kind: group.newPasswords[k] ? 'new-password' : 'password' }));
      for (const el of group.otp) roles.set(el, { group, kind: 'otp' });
    }
    if (isPaused() && current) hide();
  }

  // Throttled rather than debounced, so pages that mutate constantly still get rescanned.
  let scanTimer = 0;
  function scheduleScan() {
    if (scanTimer) return;
    scanTimer = setTimeout(() => { scanTimer = 0; scan(); }, 300);
  }

  // `submit` does not cross shadow boundaries, so every root gets its own listener.
  function observeRoot(root) {
    if (observedRoots.has(root)) return;
    observedRoots.add(root);
    root.addEventListener('submit', onSubmit, true);
    new MutationObserver(scheduleScan).observe(root, {
      childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'autocomplete', 'style', 'class', 'hidden'],
    });
  }

  // MARK: Filling

  function setValue(el, value) {
    el.focus({ preventScroll: true });
    const proto = Object.getPrototypeOf(el) === HTMLTextAreaElement.prototype ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    // The prototype setter bypasses React's per-instance value tracker, so React sees the input event as a change.
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
    el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertReplacementText', data: value }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
  }

  function fillLogin(group, { username, password }) {
    if (group.username && username) setValue(group.username, username);
    let targets = group.passwords.filter((_, k) => !group.newPasswords[k]);
    if (!targets.length && group.passwords.length === 1) targets = group.passwords;
    for (const el of targets) setValue(el, password);
    if (username && !group.username) lastUsername = username;
    (targets[0] ?? group.username)?.focus({ preventScroll: true });
  }

  function fillNewPassword(group, password) {
    group.passwords.forEach((el, k) => { if (group.newPasswords[k]) setValue(el, password); });
  }

  function fillOTP(group, code) {
    const boxes = group.otp.filter(isVisible);
    if (boxes.length > 1 && boxes.every((el) => el.maxLength === 1)) {
      [...code].forEach((ch, i) => { if (boxes[i]) setValue(boxes[i], ch); });
    } else if (boxes[0]) {
      setValue(boxes[0], code);
    }
  }

  async function ask(message) {
    try {
      return (await chrome.runtime.sendMessage(message)) ?? { ok: false, error: 'extension-unavailable' };
    } catch {
      return { ok: false, error: 'extension-unavailable' };
    }
  }

  // MARK: Inline menu

  const MESSAGES = {
    'app-not-running': 'Open VaultKeep to fill passwords.',
    'locked': 'Unlock VaultKeep to fill passwords.',
    'unknown-client': 'Connect VaultKeep from the toolbar button.',
    'host-not-installed': 'The VaultKeep browser helper is not installed.',
    'not-found': 'That login is no longer available.',
  };

  const supportsPopover = typeof HTMLElement.prototype.showPopover === 'function';

  const ui = (() => {
    const host = document.createElement('vaultkeep-ui');
    // Inline !important beats any page stylesheet; changes made by page script are caught by the guard instead.
    host.style.cssText = [
      'all: initial', 'display: block', 'position: fixed', 'inset: 0 auto auto 0', 'width: 0', 'height: 0',
      'margin: 0', 'padding: 0', 'border: 0', 'overflow: visible', 'background: transparent',
      'opacity: 1', 'visibility: visible', 'z-index: 2147483647',
    ].map((d) => `${d} !important;`).join(' ');
    // A manual popover lives in the top layer, above everything the page draws.
    if (supportsPopover) host.setAttribute('popover', 'manual');
    const shadow = host.attachShadow({ mode: 'closed' });
    shadow.innerHTML = `
      <style>
        :host { all: initial; }
        .icon { position: fixed; width: 20px; height: 20px; padding: 0; border: 0; border-radius: 4px; cursor: pointer;
                background: #2f6fed; display: flex; align-items: center; justify-content: center; }
        .icon svg { width: 12px; height: 12px; fill: #fff; }
        .menu { position: fixed; min-width: 240px; max-width: 360px; max-height: 280px; overflow: auto; margin: 0; padding: 4px;
                background: #fff; color: #1d1d1f; border: 1px solid #d0d0d5; border-radius: 8px;
                box-shadow: 0 6px 24px rgba(0,0,0,.18); font: 13px -apple-system, system-ui, sans-serif; list-style: none; }
        .menu[hidden], .icon[hidden] { display: none; }
        .item { display: block; width: 100%; text-align: left; padding: 6px 8px; border: 0; border-radius: 6px;
                background: none; font: inherit; color: inherit; cursor: pointer; }
        .item:hover, .item:focus, .item[aria-selected="true"] { background: #eef3ff; outline: 2px solid #2f6fed; outline-offset: -2px; }
        .title { display: block; font-weight: 600; }
        .sub { display: block; color: #6e6e73; font-size: 12px; }
        .note { padding: 6px 8px; color: #6e6e73; }
        @media (prefers-color-scheme: dark) {
          .menu { background: #2c2c2e; color: #f5f5f7; border-color: #3a3a3c; }
          .item:hover, .item:focus, .item[aria-selected="true"] { background: #3a3a5c; outline-color: #6ea0ff; }
          .sub, .note { color: #a1a1a6; }
        }
        @media (prefers-contrast: more) {
          .icon { outline: 2px solid #1d1d1f; }
          .menu { border-width: 2px; border-color: #1d1d1f; }
          .item:hover, .item:focus, .item[aria-selected="true"] { background: #dce8ff; outline: 2px solid #1d1d1f; }
          .sub, .note { color: #1d1d1f; }
          @media (prefers-color-scheme: dark) {
            .icon { outline-color: #ffffff; }
            .menu { border-color: #ffffff; background: #1c1c1e; color: #ffffff; }
            .item:hover, .item:focus, .item[aria-selected="true"] { background: #26488a; outline-color: #ffffff; }
            .sub, .note { color: #e5e5ea; }
          }
        }
      </style>
      <button class="icon" hidden aria-label="VaultKeep"><svg viewBox="0 0 16 16"><path d="M8 1a4 4 0 0 0-4 4v2H3v8h10V7h-1V5a4 4 0 0 0-4-4zm-2 6V5a2 2 0 1 1 4 0v2z"/></svg></button>
      <ul class="menu" hidden role="listbox" aria-label="VaultKeep suggestions"></ul>`;
    const icon = shadow.querySelector('.icon');
    const menu = shadow.querySelector('.menu');
    // Keep focus in the page field while the user clicks our controls.
    shadow.addEventListener('mousedown', (e) => e.preventDefault());
    return { host, icon, menu };
  })();

  /** The field the icon belongs to, with its role. */
  let current = null;
  let lastUsername = '';
  /** Keyboard-navigable menu entries ({ button, onPick }) and currently highlighted index. */
  let menuEntries = [];
  let activeIndex = -1;
  /** performance.now() when the icon / the menu items last appeared or moved. */
  let iconShownAt = 0;
  let menuShownAt = 0;
  /** Top-layer state when our host was last put on top; anything entering the top layer later could cover it. */
  let topLayerSnapshot = new Set();
  let topLayerEpoch = 0;
  let topLayerEpochAtShow = 0;

  function topLayerElements() {
    const found = new Set();
    if (document.fullscreenElement) found.add(document.fullscreenElement);
    forEachRoot(document, (r) => {
      for (const el of r.querySelectorAll(':popover-open, dialog:modal')) if (el !== ui.host) found.add(el);
    });
    return found;
  }

  document.addEventListener('toggle', (e) => {
    if (e.newState === 'open' && eventTarget(e) !== ui.host) topLayerEpoch++;
  }, true);
  document.addEventListener('fullscreenchange', () => { topLayerEpoch++; }, true);

  /** Moves the host to the top of the top layer and records what else is there. */
  function promote() {
    if (!ui.host.isConnected) document.documentElement.append(ui.host);
    if (!supportsPopover) return;
    if (ui.host.matches(':popover-open')) ui.host.hidePopover();
    ui.host.showPopover();
    topLayerSnapshot = topLayerElements();
    topLayerEpochAtShow = topLayerEpoch;
  }

  function uiState(control, containers) {
    const styles = [];
    for (let el = control; el; el = el.parentElement ?? el.getRootNode().host ?? null) styles.push(getComputedStyle(el));
    const inTopLayer = supportsPopover && ui.host.isConnected && ui.host.matches(':popover-open');
    const topLayerChanged = topLayerEpoch !== topLayerEpochAtShow
      || [...topLayerElements()].some((el) => !topLayerSnapshot.has(el));
    return {
      connected: ui.host.isConnected && control.isConnected,
      inTopLayer,
      topLayerChanged,
      styles,
      rects: [control, ...containers].map((el) => el.getBoundingClientRect()),
      viewport: { width: innerWidth, height: innerHeight },
    };
  }

  /** True if a trusted click on `control` may act; otherwise closes the UI. */
  function acceptClick(e, control, containers, shownAt) {
    const problem = e.isTrusted
      ? Guard.clickProblem(uiState(control, containers), { x: e.clientX, y: e.clientY, time: performance.now() }, shownAt)
      : 'untrusted';
    if (problem) hide();
    return !problem;
  }

  /** Re-checked right before a fill, after the round trip to the app. Closes the UI if it no longer holds. */
  function stillVisible(control, containers) {
    const problem = Guard.visibilityProblem(uiState(control, containers));
    if (problem) hide();
    return !problem;
  }

  function place() {
    if (!current || !current.el.isConnected) return hide();
    const r = current.el.getBoundingClientRect();
    if (r.width === 0 || r.bottom < 0 || r.top > innerHeight) return hide();
    const now = performance.now();
    const iconLeft = `${r.right - 26}px`;
    const iconTop = `${r.top + (r.height - 20) / 2}px`;
    // Moving a control under the pointer restarts its visibility clock, so a page cannot scroll it under a click.
    if (ui.icon.style.left !== iconLeft || ui.icon.style.top !== iconTop) iconShownAt = now;
    ui.icon.style.left = iconLeft;
    ui.icon.style.top = iconTop;

    // Keep the whole menu inside the viewport: below the field if there is room, else above it.
    const width = Math.min(Math.max(r.width, 240), 360, innerWidth - 8);
    const below = innerHeight - r.bottom - 8;
    const above = r.top - 8;
    const menu = {
      left: `${Math.max(4, Math.min(r.left, innerWidth - width - 4))}px`,
      width: `${width}px`,
      top: below >= above ? `${r.bottom + 4}px` : 'auto',
      bottom: below >= above ? 'auto' : `${innerHeight - r.top + 4}px`,
      maxHeight: `${Math.max(0, Math.min(280, Math.max(below, above) - 4))}px`,
    };
    if (Object.entries(menu).some(([k, v]) => ui.menu.style[k] !== v)) menuShownAt = now;
    Object.assign(ui.menu.style, menu);
  }

  function setActiveIndex(index) {
    activeIndex = index >= 0 && index < menuEntries.length ? index : -1;
    menuEntries.forEach((entry, idx) => {
      entry.button.setAttribute('aria-selected', idx === activeIndex ? 'true' : 'false');
    });
    if (activeIndex >= 0) menuEntries[activeIndex].button.scrollIntoView?.({ block: 'nearest' });
  }

  function closeMenu() {
    ui.menu.hidden = true;
    menuEntries = [];
    activeIndex = -1;
  }

  function show(el, role) {
    if (isPaused()) return;
    promote();
    current = { el, ...role };
    ui.icon.hidden = false;
    closeMenu();
    iconShownAt = performance.now();
    place();
  }

  function hide() {
    current = null;
    ui.icon.hidden = true;
    closeMenu();
    if (supportsPopover && ui.host.isConnected && ui.host.matches(':popover-open')) ui.host.hidePopover();
  }

  function note(text) {
    menuEntries = [];
    activeIndex = -1;
    const li = document.createElement('li');
    li.className = 'note';
    li.setAttribute('role', 'status');
    li.textContent = text;
    ui.menu.replaceChildren(li);
  }

  function item(title, subtitle, onPick) {
    const li = document.createElement('li');
    li.setAttribute('role', 'presentation');
    const button = document.createElement('button');
    button.className = 'item';
    button.type = 'button';
    button.setAttribute('role', 'option');
    button.setAttribute('aria-selected', 'false');
    const t = document.createElement('span');
    t.className = 'title';
    t.textContent = title;
    button.append(t);
    if (subtitle) {
      const s = document.createElement('span');
      s.className = 'sub';
      s.textContent = subtitle;
      button.append(s);
    }
    button.addEventListener('click', (e) => {
      if (acceptClick(e, button, [ui.menu], menuShownAt)) onPick(() => stillVisible(button, [ui.menu]));
    });
    li.append(button);
    return { li, button, onPick };
  }

  function failure(response) {
    return MESSAGES[response.error] ?? 'VaultKeep is unavailable right now.';
  }

  async function openMenu() {
    if (isPaused() || !current) return;
    const target = current;
    ui.menu.hidden = false;
    note('Loading…');
    const list = await ask({ type: 'list' });
    if (current !== target || isPaused()) return;
    const entries = [];
    if (target.kind === 'new-password') {
      entries.push(item('Generate strong password', 'Fills the new password fields', async (visible) => {
        const r = await ask({ type: 'generate' });
        if (!r.ok) return note(failure(r));
        if (!visible()) return;
        fillNewPassword(target.group, r.result.password);
        hide();
      }));
    }
    if (!list.ok) {
      if (!entries.length) return note(failure(list));
    } else if (target.kind === 'otp') {
      for (const login of list.result.logins.filter((l) => l.hasTOTP)) {
        entries.push(item(login.title, login.username, async (visible) => {
          const r = await ask({ type: 'totp', id: login.id });
          if (!r.ok) return note(failure(r));
          if (!visible()) return;
          fillOTP(target.group, r.result.code);
          hide();
        }));
      }
    } else {
      for (const login of list.result.logins) {
        entries.push(item(login.title, login.username, (visible) => fillFromVault(target.group, login.id, visible)));
      }
    }
    if (!entries.length) return note(target.kind === 'otp' ? 'No one-time codes saved for this site.' : 'No saved logins for this site.');
    promote();
    entries.forEach((entry, idx) => {
      entry.button.addEventListener('pointerenter', () => setActiveIndex(idx));
    });
    menuEntries = entries;
    activeIndex = -1;
    ui.menu.replaceChildren(...entries.map((entry) => entry.li));
    menuShownAt = performance.now();
  }

  async function fillFromVault(group, id, visible) {
    const r = await ask({ type: 'credentials', id });
    if (!r.ok) return note(failure(r));
    if (!visible()) return;
    fillLogin(group, r.result);
    hide();
  }

  ui.icon.addEventListener('click', (e) => {
    if (isPaused() || !current || !acceptClick(e, ui.icon, [], iconShownAt)) return;
    if (ui.menu.hidden) openMenu();
    else closeMenu();
  });

  function eventTarget(e) {
    return e.composedPath()[0];
  }

  document.addEventListener('focusin', (e) => {
    if (isPaused()) return;
    const el = eventTarget(e);
    const role = roles.get(el);
    if (role) show(el, role);
  }, true);

  document.addEventListener('focusout', (e) => {
    if (current && eventTarget(e) === current.el) setTimeout(() => {
      if (current && document.activeElement !== current.el && !current.el.matches(':focus')) hide();
    }, 150);
  }, true);

  document.addEventListener('keydown', (e) => {
    if (current && !ui.menu.hidden) {
      if (!e.isTrusted) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        closeMenu();
        return;
      }
      if (menuEntries.length) {
        if (e.key === 'ArrowDown') {
          e.preventDefault();
          e.stopPropagation();
          setActiveIndex(activeIndex < 0 ? 0 : (activeIndex + 1) % menuEntries.length);
          return;
        }
        if (e.key === 'ArrowUp') {
          e.preventDefault();
          e.stopPropagation();
          setActiveIndex(activeIndex < 0 ? menuEntries.length - 1 : (activeIndex - 1 + menuEntries.length) % menuEntries.length);
          return;
        }
        if (e.key === 'Home') {
          e.preventDefault();
          e.stopPropagation();
          setActiveIndex(0);
          return;
        }
        if (e.key === 'End') {
          e.preventDefault();
          e.stopPropagation();
          setActiveIndex(menuEntries.length - 1);
          return;
        }
        if (e.key === 'Enter' && activeIndex >= 0 && activeIndex < menuEntries.length) {
          e.preventDefault();
          e.stopPropagation();
          const entry = menuEntries[activeIndex];
          if (performance.now() - menuShownAt < Guard.MIN_VISIBLE_MS || !stillVisible(entry.button, [ui.menu])) {
            hide();
            return;
          }
          entry.onPick(() => stillVisible(entry.button, [ui.menu]));
          return;
        }
      }
    }
    if (e.key === 'Enter' && e.isTrusted) {
      const role = roles.get(eventTarget(e));
      if (role) capture(role.group);
    }
  }, true);

  addEventListener('scroll', place, { capture: true, passive: true });
  addEventListener('resize', place, { passive: true });

  // MARK: Submission

  const offered = new Set();
  const SUBMIT_TEXT = /log.?in|sign.?in|sign.?up|register|continue|next|submit|save|create|change|update|join|anmelden|connexion|entrar|iniciar/i;

  function capture(group) {
    if (isSavePromptDisabled()) return;
    if (group.username?.value) lastUsername = group.username.value;
    const password = F.submittedPassword(group.passwords.map((el, k) => ({ value: el.value, isNew: group.newPasswords[k] })));
    if (!password) return;
    const username = group.username?.value || lastUsername;
    const key = `${username}\u0000${password}`;
    if (offered.has(key)) return;
    offered.add(key);
    ask({ type: 'save', username, password });
  }

  function onSubmit(e) {
    const form = eventTarget(e);
    const group = groups.find((g) => g.owner === form);
    if (group) capture(group);
  }

  document.addEventListener('click', (e) => {
    if (!e.isTrusted) return;
    const button = eventTarget(e)?.closest?.('button, input[type=submit], input[type=button], input[type=image], [role=button], a');
    if (!button || !button.isConnected) return;
    const isSubmit = (button.type === 'submit' && button.form) || SUBMIT_TEXT.test(button.textContent || button.value || button.getAttribute('aria-label') || '');
    if (!isSubmit) return;
    const group = groups.find((g) => g.owner === button.form)
      ?? groups.find((g) => g.owner === button.getRootNode() && (g.passwords.some((p) => p.value) || g.username?.value));
    if (group) capture(group);
  }, true);

  // MARK: Popup fill & live site-rule updates

  async function loadSiteRule() {
    const res = await ask({ type: 'get-site-rule' });
    if (res.ok && res.result?.rule) siteRule = res.result.rule;
  }

  const ruleReady = loadSiteRule().then(() => {
    scan();
    if (!isPaused()) {
      const active = deepActiveElement();
      const role = active && roles.get(active);
      if (role) show(active, role);
    }
  });

  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender.id !== chrome.runtime.id || sender.tab) return false;
    if (message?.type === 'site-rule-updated') {
      siteRule = message.rule && typeof message.rule === 'object' ? message.rule : null;
      if (isPaused()) hide();
      scan();
      if (!isPaused()) {
        const active = deepActiveElement();
        const role = active && roles.get(active);
        if (role) show(active, role);
      }
      sendResponse({ ok: true });
      return false;
    }
    if (message?.type !== 'fill-request') return false;
    // Explicit popup fill continues to work even when inline autofill is paused on this site.
    ruleReady.then(() => {
      scan();
      const active = deepActiveElement();
      const focused = (current && roles.get(current.el)?.group) ?? (active && roles.get(active)?.group);
      const group = focused
        ?? groups.find((g) => g.passwords.some(isVisible))
        ?? groups.find((g) => g.username && isVisible(g.username));
      if (!group) {
        sendResponse({ ok: false, error: 'no-fields' });
        return;
      }
      ask({ type: 'credentials', id: message.id }).then((r) => {
        if (r.ok) fillLogin(group, r.result);
        sendResponse(r.ok ? { ok: true } : { ok: false, error: r.error });
      });
    });
    return true;
  });
})();
