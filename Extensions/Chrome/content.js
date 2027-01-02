// Content script: finds login, sign-up, one-time-code and card fields (including inside open shadow roots), offers an
// inline menu, fills with native input events, and offers submitted passwords to the app. Secrets are requested
// from the background only at fill time and are never logged or written into the page outside the target fields.

(() => {
  if (globalThis.__vaultkeepContent) return;
  globalThis.__vaultkeepContent = true;

  const F = globalThis.VaultKeepForms;
  const Cards = globalThis.VaultKeepCards;
  const Guard = globalThis.VaultKeepUIGuard;

  function sameOriginAsTop() {
    try {
      return window.top === window || window.top.location.origin === location.origin;
    } catch {
      return false;
    }
  }

  // Never operate inside cross-origin iframes (the background checks again) or on non-web pages. A sandboxed page is not
  // of the site in its address, and its origin says so.
  if (self.origin === 'null' || !sameOriginAsTop() || !['https:', 'http:'].includes(location.protocol)) return;

  const FILLABLE_TYPES = new Set(['', 'text', 'email', 'tel', 'number', 'password']);
  /** Fields that only a card goes into. */
  const CARD_ONLY_TYPES = new Set(['month', 'select-one']);

  // MARK: Field discovery

  /** Group of related inputs (one form, or the formless inputs of one document or shadow root). */
  let groups = [];
  /** input -> { group, kind: 'username' | 'password' | 'new-password' | 'otp' | 'card' } */
  let roles = new WeakMap();
  const observedRoots = new WeakSet();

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
      for (const el of r.querySelectorAll('input, select')) {
        if ((FILLABLE_TYPES.has(el.type) || CARD_ONLY_TYPES.has(el.type)) && !el.disabled && !el.readOnly) out.push(el);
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

  const typeOf = F.passwordMemory();

  function describe(el) {
    return {
      type: typeOf(el),
      name: el.name,
      id: el.id,
      autocomplete: el.getAttribute('autocomplete') || '',
      placeholder: el.placeholder,
      ariaLabel: el.getAttribute('aria-label') || '',
      label: labelOf(el),
      maxLength: el.maxLength,
      inputMode: el.inputMode || el.getAttribute('inputmode') || '',
      visible: isVisible(el),
      // Read only if the form turns out to be one for a card: a list of countries is long.
      get options() {
        return el.options && Array.from(el.options, (o) => ({ text: o.text, value: o.value }));
      },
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
    for (const [owner, fields] of byOwner) {
      const described = fields.map(describe);
      const card = Cards.classify(described);
      // A security code is neither a password to save nor a one-time code, also where no card is offered.
      const isOfCard = new Set(Object.values(card ?? {}));
      if (card && location.protocol === 'https:') {
        const group = { owner, username: null, passwords: [], newPasswords: [], otp: [], card, fields };
        for (const i of isOfCard) {
          if (i >= 0 && !CARD_ONLY_TYPES.has(fields[i].type)) roles.set(fields[i], { group, kind: 'card' });
        }
      }
      const isForLogin = (_, i) => !isOfCard.has(i) && !CARD_ONLY_TYPES.has(fields[i].type);
      const inputs = fields.filter(isForLogin);
      const c = F.classify(described.filter(isForLogin));
      if (c.username < 0 && !c.passwords.length && !c.otp.length) continue;
      const group = {
        owner,
        username: c.username >= 0 ? inputs[c.username] : null,
        passwords: c.passwords.map((i) => inputs[i]),
        newPasswords: c.newPasswords,
        asksForCurrent: c.asksForCurrent,
        isGuess: c.isGuess,
        otp: c.otp.map((i) => inputs[i]),
      };
      groups.push(group);
      if (group.username) roles.set(group.username, { group, kind: 'username' });
      group.passwords.forEach((el, k) => roles.set(el, { group, kind: group.newPasswords[k] ? 'new-password' : 'password' }));
      for (const el of group.otp) roles.set(el, { group, kind: 'otp' });
    }
  }

  // Throttled rather than debounced, so pages that mutate constantly still get rescanned.
  let scanTimer = 0;
  function scheduleScan() {
    if (scanTimer) return;
    scanTimer = setTimeout(() => { scanTimer = 0; scan(); }, 300);
  }

  // `submit` does not cross shadow boundaries, and from outside a closed shadow root a click or key shows only
  // its host, so every root gets its own listeners.
  function observeRoot(root) {
    if (observedRoots.has(root)) return;
    observedRoots.add(root);
    root.addEventListener('submit', onSubmit, true);
    root.addEventListener('click', onClick, true);
    root.addEventListener('keydown', onEnter, true);
    root.addEventListener('pointerdown', onRightPress, true);
    root.addEventListener('contextmenu', onRightClick, true);
    new MutationObserver(scheduleScan).observe(root, {
      childList: true, subtree: true, attributes: true, attributeFilter: ['type', 'autocomplete', 'style', 'class', 'hidden', 'open'],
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

  /** Whether anything was written. */
  function fillLogin(group, login) {
    const values = F.loginValues(group, login);
    for (const [el, value] of values) setValue(el, value);
    usernames.signedIn(login.username);
    (F.loginPasswords(group)[0] ?? group.username)?.focus({ preventScroll: true });
    return values.length > 0;
  }

  function newPasswordFields(group) {
    return group.passwords.filter((_, k) => group.newPasswords[k]);
  }

  function fillNewPassword(group, password) {
    for (const el of newPasswordFields(group)) setValue(el, password);
  }

  function fillOTP(group, code) {
    const boxes = group.otp.filter(isVisible);
    if (boxes.length > 1 && boxes.every((el) => el.maxLength === 1)) {
      [...code].forEach((ch, i) => { if (boxes[i]) setValue(boxes[i], ch); });
    } else if (boxes[0]) {
      setValue(boxes[0], code);
    }
  }

  function choose(list, index) {
    list.focus({ preventScroll: true });
    list.selectedIndex = index;
    for (const type of ['input', 'change']) list.dispatchEvent(new Event(type, { bubbles: true, composed: true }));
  }

  function fillCard({ card: found, fields }, card) {
    const language = document.documentElement.lang || 'en';
    for (const [i, { option, value }] of Cards.values(fields.map(describe), found, card, language)) {
      if (option === undefined) setValue(fields[i], value); else choose(fields[i], option);
    }
    // What is left to type, if anything.
    (fields[card.code ? found.number : found.code] ?? fields[found.number]).focus({ preventScroll: true });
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
    'folder-unreachable': 'macOS refused Chrome’s helper access to VaultKeep’s folder.',
    'app-not-running': 'Open VaultKeep to fill passwords.',
    'locked': 'Unlock VaultKeep to fill passwords.',
    'unknown-client': 'Connect VaultKeep from the toolbar button.',
    'host-not-installed': 'Click Connect Chrome in VaultKeep’s Settings, Browser.',
    'not-found': 'That login is no longer available.',
    'save-failed': 'VaultKeep could not save the password, so none was generated.',
    'no-field': 'VaultKeep cannot fill this field.',
    'empty': 'This login has nothing for this field.',
  };

  const CARD_MESSAGES = {
    ...MESSAGES,
    'app-not-running': 'Open VaultKeep to fill a card.',
    'locked': 'Unlock VaultKeep to fill a card.',
    'not-found': 'That card is no longer available.',
    'busy': 'Answer the window that is open in VaultKeep first.',
    // An app that does not know the request.
    'bad-request': 'Update VaultKeep to fill cards.',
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
                background: #fff; color: #1d1d1f; border: 1px solid #d0d0d5; border-radius: 11px;
                box-shadow: 0 6px 24px rgba(0,0,0,.18); font: 13px -apple-system, system-ui, sans-serif; list-style: none; }
        .menu[hidden], .icon[hidden] { display: none; }
        .item { display: block; width: 100%; text-align: left; padding: 6px 8px; border: 0; border-radius: 6px;
                background: none; font: inherit; color: inherit; cursor: pointer; }
        .item:hover, .item:focus { background: #eef3ff; outline: none; }
        .title, .sub { display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .title { font-weight: 600; }
        .sub { color: #6e6e73; font-size: 12px; }
        .note, .reminder { padding: 6px 8px; }
        .note { color: #6e6e73; }
        /* There is nothing to press for more, so it is read here as a whole. */
        .reminder .title, .reminder .sub { white-space: normal; overflow-wrap: anywhere; }
        @media (prefers-color-scheme: dark) {
          .menu { background: #2c2c2e; color: #f5f5f7; border-color: #3a3a3c; }
          .item:hover, .item:focus { background: #3a3a5c; }
          .sub, .note { color: #a1a1a6; }
        }
      </style>
      <button class="icon" hidden aria-label="VaultKeep"><svg viewBox="0 0 16 16"><path d="M8 1a4 4 0 0 0-4 4v2H3v8h10V7h-1V5a4 4 0 0 0-4-4zm-2 6V5a2 2 0 1 1 4 0v2z"/></svg></button>
      <ul class="menu" hidden></ul>`;
    const icon = shadow.querySelector('.icon');
    const menu = shadow.querySelector('.menu');
    // Keep focus in the page field while the user clicks our controls.
    shadow.addEventListener('mousedown', (e) => e.preventDefault());
    return { host, icon, menu };
  })();

  /** The field the icon belongs to, with its role. */
  let current = null;
  const usernames = F.usernameMemory();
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
    const opened = eventTarget(e);
    if (e.newState !== 'open' || opened === ui.host) return;
    topLayerEpoch++;
    // A dialog gives its first field the cursor before its fields count as visible, and before this event.
    const el = focusedField();
    if (!el || opened.localName !== 'dialog' || layerOf(el) !== opened) return;
    scan();
    const role = roles.get(el);
    if (role) show(el, role);
  }, true);
  document.addEventListener('fullscreenchange', () => { topLayerEpoch++; }, true);

  /** The open modal dialog that `el` is in, else the document: outside such a dialog nothing takes clicks, not even a popover. */
  function layerOf(el) {
    for (let node = el; node; node = node.assignedSlot ?? node.parentNode ?? node.host) {
      if (node.localName === 'dialog' && node.matches(':modal')) return node;
    }
    return document.documentElement;
  }

  /** Moves the host to the top of the top layer, for a control at the field `el`, and records what else is there. */
  function promote(el) {
    const layer = layerOf(el);
    if (ui.host.parentNode !== layer) layer.append(ui.host);
    if (!supportsPopover) return;
    if (ui.host.matches(':popover-open')) ui.host.hidePopover();
    ui.host.showPopover();
    topLayerSnapshot = topLayerElements();
    topLayerEpochAtShow = topLayerEpoch;
  }

  function uiState(control, containers) {
    const styles = [];
    for (let el = control; el; el = el.parentElement ?? el.getRootNode().host ?? null) {
      styles.push(getComputedStyle(el));
      // The top layer is drawn apart from what the host is in: a dialog's transform or opacity does not reach it.
      if (el === ui.host) break;
    }
    styles.push(getComputedStyle(document.documentElement));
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

  function show(el, role) {
    promote(el);
    current = { el, ...role };
    ui.icon.hidden = false;
    ui.menu.hidden = true;
    iconShownAt = performance.now();
    place();
  }

  function hide() {
    current = null;
    ui.icon.hidden = true;
    ui.menu.hidden = true;
    if (supportsPopover && ui.host.isConnected && ui.host.matches(':popover-open')) ui.host.hidePopover();
  }

  function noteItem(text) {
    const li = document.createElement('li');
    li.className = 'note';
    li.textContent = text;
    return li;
  }

  function note(text) {
    ui.menu.replaceChildren(noteItem(text));
  }

  /** `note` for something that stays until it is clicked away: it lies over the form, often over its submit button. */
  function stayingNote(text) {
    ui.menu.hidden = false;
    note(text);
    ui.menu.firstChild.addEventListener('click', hide);
    place();
  }

  function lines(title, subtitle) {
    return [['title', title], ['sub', subtitle]].filter(([, text]) => text).map(([className, text]) => {
      const line = document.createElement('span');
      line.className = className;
      line.textContent = text;
      return line;
    });
  }

  /** A login without a password: says how the user signs in here. The button for it is the page's. */
  function reminder({ title, provider, username }) {
    const li = document.createElement('li');
    li.className = 'reminder';
    li.append(...lines(title, `Sign in with ${provider}${username ? ` (${username})` : ''}`));
    return li;
  }

  function item(title, subtitle, onPick) {
    const li = document.createElement('li');
    const button = document.createElement('button');
    button.className = 'item';
    button.type = 'button';
    button.append(...lines(title, subtitle));
    button.addEventListener('click', (e) => {
      if (acceptClick(e, button, [ui.menu], menuShownAt)) onPick(() => stillVisible(button, [ui.menu]));
    });
    li.append(button);
    return li;
  }

  function failure(response, messages = MESSAGES) {
    return messages[response.error] ?? 'VaultKeep is unavailable right now.';
  }

  /** Has the app make a password for `fields`: { password, said }, or only what to say if there is none to fill. */
  async function newPassword(fields) {
    const rules = F.pageRules(fields.map((el) => ({
      passwordRules: el.getAttribute('passwordrules'), minLength: el.minLength, maxLength: el.maxLength,
    })));
    const r = await ask({ type: 'generate', rules });
    if (!r.ok) return { said: failure(r) };
    const { password, rulesIgnored } = r.result;
    // An older app makes its usual password, which the form may cut short or refuse.
    // Only a minimum length can be seen to hold without the app.
    const met = () => Object.keys(rules).join() === 'minLength' && password.length >= rules.minLength;
    if (rules && rulesIgnored === undefined && !met()) {
      return {
        said: 'Nothing filled: this VaultKeep app cannot read the form’s password rules. Update VaultKeep. '
          + 'The unused password is in Generated Passwords.',
      };
    }
    return { password, said: F.generatedNote(r.result) };
  }

  async function openMenu() {
    const target = current;
    ui.menu.hidden = false;
    note('Loading…');
    const list = await ask({ type: target.kind === 'card' ? 'list-cards' : 'list' });
    if (current !== target) return;
    const items = [];
    if (target.kind === 'new-password') {
      items.push(item('Generate strong password', 'Fills the new password fields', async (visible) => {
        const { password, said } = await newPassword(newPasswordFields(target.group));
        if (!password) return note(said);
        if (!visible()) return;
        fillNewPassword(target.group, password);
        // Filling moved the focus, which closed the menu.
        if (said && current) stayingNote(said); else hide();
      }));
    }
    if (!list.ok) {
      if (!items.length) return note(failure(list, target.kind === 'card' ? CARD_MESSAGES : MESSAGES));
    } else if (target.kind === 'card') {
      for (const { id, title, lastDigits } of list.result.cards) {
        items.push(item(title, lastDigits && `•••• ${lastDigits}`, () => fillCardFromVault(target.group, id)));
      }
    } else if (target.kind === 'otp') {
      for (const login of list.result.logins.filter((l) => l.hasTOTP)) {
        items.push(item(login.title, login.username, async (visible) => {
          const r = await ask({ type: 'totp', id: login.id });
          if (!r.ok) return note(failure(r));
          if (!visible()) return;
          fillOTP(target.group, r.result.code);
          hide();
        }));
      }
    } else {
      for (const login of list.result.logins) {
        items.push(login.provider ? reminder(login) : item(login.title, login.username, (visible) => fillFromVault(target.group, login.id, visible)));
      }
    }
    if (!items.length) {
      return note({ otp: 'No one-time codes saved for this site.', card: 'No saved cards.' }[target.kind] ?? 'No saved logins for this site.');
    }
    promote(target.el);
    ui.menu.replaceChildren(...items);
    menuShownAt = performance.now();
  }

  async function fillFromVault(group, id, visible) {
    const r = await ask({ type: 'credentials', id });
    if (!r.ok) return note(failure(r));
    if (!visible()) return;
    fillLogin(group, r.result);
    hide();
  }

  /**
   * The user's yes to this site in the app's own window stands in for the second look at our menu that a login gets:
   * that window takes the focus from Chrome, which closes the menu.
   */
  async function fillCardFromVault(group, id) {
    note('Answer in VaultKeep.');
    const code = group.fields[group.card.code];
    const r = await ask({ type: 'fill-card', id, asksForCode: Boolean(code && isVisible(code)) });
    if (!r.ok) return note(failure(r, CARD_MESSAGES));
    if (r.result.card && isVisible(group.fields[group.card.number])) fillCard(group, r.result.card);
    hide();
  }

  ui.icon.addEventListener('click', (e) => {
    if (!current || !acceptClick(e, ui.icon, [], iconShownAt)) return;
    if (ui.menu.hidden) openMenu();
    else ui.menu.hidden = true;
  });

  function eventTarget(e) {
    return e.composedPath()[0];
  }

  document.addEventListener('focusin', (e) => {
    const el = eventTarget(e);
    // Back from the toolbar popup, which took the focus: what we say at this field stays.
    if (current?.el === el && current.kind === 'picked' && !ui.menu.hidden) return;
    const role = roles.get(el);
    if (role) show(el, role);
  }, true);

  document.addEventListener('focusout', (e) => {
    if (current && eventTarget(e) === current.el) setTimeout(() => {
      if (current && document.activeElement !== current.el && !current.el.matches(':focus')) hide();
    }, 150);
  }, true);

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && current && !ui.menu.hidden) ui.menu.hidden = true;
  }, true);

  addEventListener('scroll', place, { capture: true, passive: true });
  addEventListener('resize', place, { passive: true });

  // MARK: Submission

  const offers = globalThis.VaultKeepSaveOffer.create({ now: () => performance.now() });
  const SUBMIT_TEXT = /log.?in|sign.?in|sign.?up|register|continue|next|submit|save|create|change|update|join|anmelden|connexion|entrar|iniciar/i;

  async function capture(group, event) {
    usernames.typed(group.username?.value);
    const typed = group.passwords.map((el, k) => ({ value: el.value, isNew: group.newPasswords[k] }));
    const password = F.submittedPassword(typed, group.isGuess);
    if (!password) return;
    const username = group.username?.value || usernames.of(group);
    usernames.signedIn(username);
    const key = offers.offer(event, group.owner, username, password);
    if (key === null) return;
    offers.answered(key, await ask({ type: 'save', username, password }));
  }

  function onSubmit(e) {
    const form = eventTarget(e);
    const group = groups.find((g) => g.owner === form);
    if (group) capture(group, e);
  }

  function onEnter(e) {
    if (e.key !== 'Enter') return;
    offers.act(e, e.composedPath());
    const role = roles.get(eventTarget(e));
    if (role) capture(role.group, e);
  }

  function onClick(e) {
    const button = offers.act(e, e.composedPath());
    if (!button || !button.isConnected) return;
    const isSubmit = (button.type === 'submit' && button.form) || SUBMIT_TEXT.test(button.textContent || button.value || button.getAttribute('aria-label') || '');
    if (!isSubmit) return;
    const group = groups.find((g) => g.owner === button.form)
      ?? groups.find((g) => g.owner === button.getRootNode() && (g.passwords.some((p) => p.value) || g.username?.value));
    if (group) capture(group, e);
  }

  // MARK: Popup and right-click fill

  /** The field with the cursor, also when it got it before this script ran or inside a shadow root. */
  function focusedField() {
    let el = document.activeElement;
    for (let root; el && (root = shadowRootOf(el))?.activeElement;) el = root.activeElement;
    return el;
  }

  const PICKABLE_TYPES = new Set([...FILLABLE_TYPES, 'search', 'url', 'textarea']);
  /**
   * What the user right-clicked last. Not the field with the cursor: the page can move that while Chrome's menu, the
   * toolbar popup or the app is in front.
   */
  let clicked = null;

  function onRightClick(e) {
    // The listener inside a closed shadow root comes last, and is the one that sees the field.
    if (e.isTrusted) clicked = eventTarget(e);
  }

  /** A page can keep `contextmenu` from us, and the field of an earlier right click must not be filled then. */
  function onRightPress(e) {
    if (e.button === 2 || e.ctrlKey) onRightClick(e);
  }
  addEventListener('pointerdown', onRightPress, true);

  function takesText(el) {
    return el.isConnected && PICKABLE_TYPES.has(el.type) && !el.disabled && !el.readOnly;
  }

  /** Whether `el` shows dots for what is typed. */
  function isMasked(el) {
    return el.type === 'password' || !['', 'none', undefined].includes(getComputedStyle(el).webkitTextSecurity);
  }

  /** Opens our menu at a field, which need not be one we recognise, so without the icon. */
  function openAt(el) {
    promote(el);
    current = { el, kind: 'picked' };
    ui.icon.hidden = true;
    ui.menu.hidden = false;
    place();
  }

  /**
   * Fills the field that was right-clicked. No other field changes, unless each digit of a code has a box of its own.
   * `mayFill` is asked once more when the app has answered.
   */
  async function fillPicked(el, kind, id, mayFill) {
    let value;
    let said;
    let username;
    if (kind === 'new-password') {
      ({ password: value, said } = await newPassword([el]));
      if (!value) {
        openAt(el);
        stayingNote(said);
        return { ok: true };
      }
    } else {
      const r = await ask(kind === 'code' ? { type: 'totp', id } : { type: 'credentials', id });
      if (!r.ok) return r;
      value = kind === 'code' ? r.result.code : r.result[kind];
      username = r.result.username;
      if (!value) return { ok: false, error: 'empty' };
    }
    if (!takesText(el) || !mayFill()) return { ok: false, error: 'no-field' };
    const role = roles.get(el);
    if (kind === 'code' && role?.kind === 'otp' && el.maxLength === 1) fillOTP(role.group, value);
    else setValue(el, value);
    usernames.signedIn(username);
    hide();
    if (said) {
      openAt(el);
      stayingNote(said);
    }
    return { ok: true };
  }

  const withoutFragment = (url) => url.split('#')[0];

  async function fieldRequest({ kind, id, url }) {
    // The click was on a page that is gone, or before this script was here.
    if (!clicked || withoutFragment(location.href) !== withoutFragment(url)) return { ok: false, error: 'click-again' };
    scan();
    const el = clicked;
    if (!takesText(el)) return { ok: false, error: 'no-field' };
    if (kind === 'username' || kind === 'code') return fillPicked(el, kind, id, () => true);
    if (isMasked(el)) return fillPicked(el, kind, id, () => isMasked(el));
    openAt(el);
    ui.menu.replaceChildren(
      noteItem('This field shows what is in it. Anyone who sees your screen could read the password.'),
      item('Fill it anyway', undefined, async (visible) => {
        const r = await fillPicked(el, kind, id, visible);
        if (!r.ok) note(failure(r));
      }),
      item('Do not fill', undefined, hide),
    );
    place();
    menuShownAt = performance.now();
    return { ok: true };
  }

  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender.id !== chrome.runtime.id || sender.tab) return false;
    if (message?.type === 'field-request') {
      fieldRequest(message).then(sendResponse);
      return true;
    }
    if (message?.type !== 'fill-request') return false;
    scan();
    const group = F.loginGroup(groups, roles.get(focusedField())?.group, isVisible);
    if (!group) {
      sendResponse({ ok: false, error: 'no-fields' });
      return false;
    }
    ask({ type: 'credentials', id: message.id }).then((r) => {
      if (!r.ok) return sendResponse({ ok: false, error: r.error });
      sendResponse(fillLogin(group, r.result) ? { ok: true } : { ok: false, error: 'no-fields' });
    });
    return true;
  });

  scan();
})();
