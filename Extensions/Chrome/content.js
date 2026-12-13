// Content script: finds login, sign-up and one-time-code fields (including inside open shadow roots), offers an
// inline menu, fills with native input events, and offers submitted passwords to the app. Secrets are requested
// from the background only at fill time and are never logged or written into the page outside the target fields.

(() => {
  'use strict';

  // MARK: Pure & injectable helpers (exported in CommonJS for node --test before touching browser globals)

  const MIN_FIELD_SIZE = 4;
  const MAX_OFFERED = 64;

  function percentOf(token) {
    const match = /^(\d+(?:\.\d+)?)%$/.exec(token);
    return match ? Number(match[1]) : 0;
  }

  function isClippedHidden(style) {
    const clipPath = style.clipPath;
    if (clipPath && clipPath !== 'none') {
      const inset = /^inset\(\s*([^)]+)\)$/i.exec(clipPath.trim());
      if (inset) {
        const parts = inset[1].split(/\bround\b/i)[0].trim().split(/\s+/).filter(Boolean);
        if (parts.length >= 1 && parts.length <= 4) {
          const t = parts[0];
          const r = parts[1] ?? t;
          const b = parts[2] ?? t;
          const l = parts[3] ?? r;
          if (percentOf(t) + percentOf(b) >= 100 || percentOf(l) + percentOf(r) >= 100) return true;
        }
      }
      if (/^circle\(\s*0(?:[a-z%]+)?(?:\s|$|\))/i.test(clipPath.trim())) return true;
      if (/^ellipse\(\s*(?:0(?:[a-z%]+)?\s+|\S+\s+0(?:[a-z%]+)?(?:\s|$|\)))/i.test(clipPath.trim())) return true;
      if (/^polygon\(\s*(?:0(?:[a-z%]+)?\s+0(?:[a-z%]+)?(?:\s*,\s*)?)+\)$/i.test(clipPath.trim())) return true;
    }
    if (style.clip && /^rect\(\s*0(?:px)?\s*,?\s*0(?:px)?\s*,?\s*0(?:px)?\s*,?\s*0(?:px)?\s*\)$/i.test(style.clip.trim())) {
      return true;
    }
    return false;
  }

  /**
   * Discovery-time visibility check (used by scan, fillNewPassword, fillOTP).
   * Rejects display:none, visibility:hidden/collapse, opacity:0, tiny (< 4px) honeypots, zero-area clip-path/clip,
   * and negative off-screen coordinates, without requiring current viewport intersection so below-the-fold forms
   * are still discovered.
   */
  function isFieldVisible(el, env = {}) {
    if (!el || !el.isConnected) return false;
    if (typeof el.offsetWidth === 'number' && el.offsetWidth < MIN_FIELD_SIZE) return false;
    if (typeof el.offsetHeight === 'number' && el.offsetHeight < MIN_FIELD_SIZE) return false;
    const rect = el.getBoundingClientRect?.();
    if (!rect) return false;
    if (!(rect.width >= MIN_FIELD_SIZE && rect.height >= MIN_FIELD_SIZE)) return false;
    if (rect.right <= 0 || rect.bottom <= 0) return false;

    const getStyle = env.getComputedStyle ?? globalThis.getComputedStyle;
    let cur = el;
    let depth = 0;
    while (cur && depth++ < 512) {
      const style = getStyle(cur);
      if (!style) return false;
      if (style.display === 'none') return false;
      if (style.visibility === 'hidden' || style.visibility === 'collapse') return false;
      if (style.opacity !== undefined && style.opacity !== '' && Number(style.opacity) <= 0) return false;
      if (isClippedHidden(style)) return false;
      const next = cur.parentElement ?? cur.getRootNode?.()?.host ?? null;
      if (next === cur) break;
      cur = next;
    }
    return !cur;
  }

  /**
   * Fill-time check enforced right before setValue in fillLogin: requires isFieldVisible PLUS enabled/editable
   * state and current viewport intersection so a page cannot bait a user and hide/move the target field off-screen.
   */
  function isFieldFillable(el, env = {}) {
    if (!el || el.disabled || el.readOnly) return false;
    if (!isFieldVisible(el, env)) return false;
    const rect = el.getBoundingClientRect?.();
    if (!rect) return false;
    const vw = env.innerWidth ?? globalThis.innerWidth;
    const vh = env.innerHeight ?? globalThis.innerHeight;
    return rect.bottom > 0 && rect.top < vh && rect.right > 0 && rect.left < vw;
  }

  function fillLoginFields(group, { username, password }, { isFillable = isFieldFillable, setFieldValue } = {}) {
    let filledUsername = false;
    if (group.username && username && isFillable(group.username)) {
      setFieldValue(group.username, username);
      filledUsername = true;
    }
    let targets = group.passwords.filter((_, k) => !group.newPasswords[k]);
    if (!targets.length && group.passwords.length === 1) targets = group.passwords;
    const filledTargets = [];
    for (const el of targets) {
      if (isFillable(el)) {
        setFieldValue(el, password);
        filledTargets.push(el);
      }
    }
    return { filledUsername, filledTargets };
  }

  /**
   * Probes `elementsFromPoint(x, y)` to confirm `host` (or a descendant) is the topmost painted element.
   * For real `Document` instances, invokes `Document.prototype.elementsFromPoint` directly so DOM clobbering
   * (e.g. `<form name="elementsFromPoint">`) cannot shadow the method or fail open. For non-`Document` stubs,
   * returns `undefined` only when `elementsFromPoint` is absent, and fails closed (`false`) if clobbered or throwing.
   */
  function topHitMatchesHostAt(doc, host, x, y) {
    if (!doc) return undefined;
    const isRealDocument = typeof Document === 'function' && doc instanceof Document;
    let probe;
    if (isRealDocument) {
      probe = Document.prototype?.elementsFromPoint;
      if (typeof probe !== 'function') return false;
    } else if (doc.elementsFromPoint === undefined) {
      return undefined;
    } else if (typeof doc.elementsFromPoint !== 'function') {
      return false;
    } else {
      probe = doc.elementsFromPoint;
    }
    if (!Number.isFinite(x) || !Number.isFinite(y)) return false;
    let hits;
    try {
      hits = probe.call(doc, x, y);
    } catch {
      return false;
    }
    return Array.isArray(hits) && hits.length > 0 && (hits[0] === host || Boolean(host?.contains?.(hits[0])));
  }

  // Pure-JS FIPS 180-4 SHA-256 fallback for insecure origins (e.g. LAN http://) where crypto.subtle is absent.
  const SHA256_K = new Uint32Array([
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ]);

  function rotr32(x, n) {
    return (x >>> n) | (x << (32 - n));
  }

  function sha256Pure(bytes) {
    const input = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    const len = input.length;
    const totalLen = Math.ceil((len + 9) / 64) * 64;
    const padded = new Uint8Array(totalLen);
    padded.set(input);
    padded[len] = 0x80;
    const view = new DataView(padded.buffer);
    view.setUint32(totalLen - 8, Math.floor(len / 0x20000000), false);
    view.setUint32(totalLen - 4, (len << 3) >>> 0, false);

    let h0 = 0x6a09e667;
    let h1 = 0xbb67ae85;
    let h2 = 0x3c6ef372;
    let h3 = 0xa54ff53a;
    let h4 = 0x510e527f;
    let h5 = 0x9b05688c;
    let h6 = 0x1f83d9ab;
    let h7 = 0x5be0cd19;

    const w = new Uint32Array(64);
    for (let offset = 0; offset < totalLen; offset += 64) {
      for (let i = 0; i < 16; i++) w[i] = view.getUint32(offset + i * 4, false);
      for (let i = 16; i < 64; i++) {
        const s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        const s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 64; i++) {
        const S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        const ch = (e & f) ^ (~e & g);
        const temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) >>> 0;
        const S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        const maj = (a & b) ^ (a & c) ^ (b & c);
        const temp2 = (S0 + maj) >>> 0;
        h = g; g = f; f = e; e = (d + temp1) >>> 0;
        d = c; c = b; b = a; a = (temp1 + temp2) >>> 0;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
      h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
    }

    const out = new Uint8Array(32);
    const outView = new DataView(out.buffer);
    outView.setUint32(0, h0, false); outView.setUint32(4, h1, false);
    outView.setUint32(8, h2, false); outView.setUint32(12, h3, false);
    outView.setUint32(16, h4, false); outView.setUint32(20, h5, false);
    outView.setUint32(24, h6, false); outView.setUint32(28, h7, false);
    return out;
  }

  function bytesToHex(bytes) {
    let hex = '';
    for (const b of bytes) hex += b.toString(16).padStart(2, '0');
    return hex;
  }

  async function sha256Hex(bytes, cryptoObj = globalThis.crypto) {
    if (cryptoObj?.subtle && typeof cryptoObj.subtle.digest === 'function') {
      try {
        return bytesToHex(new Uint8Array(await cryptoObj.subtle.digest('SHA-256', bytes)));
      } catch {
        // Fall back to pure-JS SHA-256 if WebCrypto subtle is unavailable in this context.
      }
    }
    return bytesToHex(sha256Pure(bytes));
  }

  /**
   * Deduplicates save prompts per tab without retaining plaintext passwords in memory: stores only per-tab
   * randomly salted SHA-256 digests, caps the set at `maxEntries` with FIFO eviction, and re-checks membership
   * synchronously after the async digest to prevent duplicate prompts on simultaneous Enter + submit events.
   */
  function createOfferedStore({ maxEntries = MAX_OFFERED, cryptoObj = globalThis.crypto, salt } = {}) {
    const limit = Math.max(1, Number.isFinite(maxEntries) ? Math.floor(maxEntries) : MAX_OFFERED);
    const storeSalt = salt ?? (() => {
      const buf = new Uint8Array(16);
      if (cryptoObj && typeof cryptoObj.getRandomValues === 'function') {
        cryptoObj.getRandomValues(buf);
      } else {
        for (let i = 0; i < buf.length; i++) buf[i] = Math.floor(Math.random() * 256);
      }
      return buf;
    })();
    const entries = new Set();
    const encoder = new TextEncoder();

    async function keyFor(username, password) {
      const u = String(username ?? '');
      const p = String(password ?? '');
      const payload = encoder.encode(`${u.length}:${u}\u0000${p}`);
      const combined = new Uint8Array(storeSalt.length + payload.length);
      combined.set(storeSalt, 0);
      combined.set(payload, storeSalt.length);
      return sha256Hex(combined, cryptoObj);
    }

    async function claim(username, password) {
      const digest = await keyFor(username, password);
      if (entries.has(digest)) return false;
      while (entries.size >= limit) {
        const oldest = entries.values().next().value;
        entries.delete(oldest);
      }
      entries.add(digest);
      return true;
    }

    return {
      entries,
      get size() { return entries.size; },
      keyFor,
      has: (digest) => entries.has(digest),
      claim,
    };
  }

  if (typeof module === 'object' && module !== null && module.exports) {
    module.exports = {
      MIN_FIELD_SIZE,
      MAX_OFFERED,
      isClippedHidden,
      isFieldVisible,
      isFieldFillable,
      fillLoginFields,
      topHitMatchesHostAt,
      sha256Pure,
      bytesToHex,
      sha256Hex,
      createOfferedStore,
    };
    return;
  }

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
      visible: isFieldVisible(el),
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
      const c = F.classify(inputs.map(describe));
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

  function fillLogin(group, creds) {
    const { filledUsername, filledTargets } = fillLoginFields(group, creds, {
      isFillable: isFieldFillable,
      setFieldValue: setValue,
    });
    if (creds.username && !group.username && filledTargets.length) lastUsername = creds.username;
    (filledTargets[0] ?? (filledUsername ? group.username : null))?.focus({ preventScroll: true });
    return filledUsername || filledTargets.length > 0;
  }

  function fillNewPassword(group, password) {
    group.passwords.forEach((el, k) => {
      if (group.newPasswords[k] && isFieldVisible(el) && !el.disabled && !el.readOnly) setValue(el, password);
    });
  }

  function fillOTP(group, code) {
    const boxes = group.otp.filter((el) => isFieldVisible(el) && !el.disabled && !el.readOnly);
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
        .item:hover, .item:focus { background: #eef3ff; outline: none; }
        .title { display: block; font-weight: 600; }
        .sub { display: block; color: #6e6e73; font-size: 12px; }
        .note { padding: 6px 8px; color: #6e6e73; }
        @media (prefers-color-scheme: dark) {
          .menu { background: #2c2c2e; color: #f5f5f7; border-color: #3a3a3c; }
          .item:hover, .item:focus { background: #3a3a5c; }
          .sub, .note { color: #a1a1a6; }
        }
      </style>
      <button class="icon" hidden aria-label="VaultKeep"><svg viewBox="0 0 16 16"><path d="M8 1a4 4 0 0 0-4 4v2H3v8h10V7h-1V5a4 4 0 0 0-4-4zm-2 6V5a2 2 0 1 1 4 0v2z"/></svg></button>
      <ul class="menu" hidden role="listbox"></ul>`;
    const icon = shadow.querySelector('.icon');
    const menu = shadow.querySelector('.menu');
    // Keep focus in the page field while the user clicks our controls.
    shadow.addEventListener('mousedown', (e) => e.preventDefault());
    return { host, icon, menu };
  })();

  /** The field the icon belongs to, with its role. */
  let current = null;
  let lastUsername = '';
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

  function uiState(control, containers, point) {
    const styles = [];
    for (let el = control; el; el = el.parentElement ?? el.getRootNode().host ?? null) styles.push(getComputedStyle(el));
    const inTopLayer = supportsPopover && ui.host.isConnected && ui.host.matches(':popover-open');
    const topLayerChanged = topLayerEpoch !== topLayerEpochAtShow
      || [...topLayerElements()].some((el) => !topLayerSnapshot.has(el));
    const rects = [control, ...containers].map((el) => el.getBoundingClientRect());
    const probe = point ?? {
      x: (rects[0].left + rects[0].right) / 2,
      y: (rects[0].top + rects[0].bottom) / 2,
    };
    const state = {
      connected: ui.host.isConnected && control.isConnected,
      inTopLayer,
      topLayerChanged,
      styles,
      rects,
      viewport: { width: innerWidth, height: innerHeight },
    };
    const topHitMatchesHost = topHitMatchesHostAt(document, ui.host, probe.x, probe.y);
    if (topHitMatchesHost !== undefined) state.topHitMatchesHost = topHitMatchesHost;
    return state;
  }

  /** True if a trusted click on `control` may act; otherwise closes the UI. */
  function acceptClick(e, control, containers, shownAt) {
    const problem = e.isTrusted
      ? Guard.clickProblem(
        uiState(control, containers, { x: e.clientX, y: e.clientY }),
        { x: e.clientX, y: e.clientY, time: performance.now() },
        shownAt,
      )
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
    promote();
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

  function note(text) {
    const li = document.createElement('li');
    li.className = 'note';
    li.textContent = text;
    ui.menu.replaceChildren(li);
  }

  function item(title, subtitle, onPick) {
    const li = document.createElement('li');
    const button = document.createElement('button');
    button.className = 'item';
    button.type = 'button';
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
    return li;
  }

  function failure(response) {
    return MESSAGES[response.error] ?? 'VaultKeep is unavailable right now.';
  }

  async function openMenu() {
    const target = current;
    ui.menu.hidden = false;
    note('Loading…');
    const list = await ask({ type: 'list' });
    if (current !== target) return;
    const items = [];
    if (target.kind === 'new-password') {
      items.push(item('Generate strong password', 'Fills the new password fields', async (visible) => {
        const r = await ask({ type: 'generate' });
        if (!r.ok) return note(failure(r));
        if (!visible()) return;
        fillNewPassword(target.group, r.result.password);
        hide();
      }));
    }
    if (!list.ok) {
      if (!items.length) return note(failure(list));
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
        items.push(item(login.title, login.username, (visible) => fillFromVault(target.group, login.id, visible)));
      }
    }
    if (!items.length) return note(target.kind === 'otp' ? 'No one-time codes saved for this site.' : 'No saved logins for this site.');
    promote();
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
    if (e.key === 'Enter') {
      const role = roles.get(eventTarget(e));
      if (role) capture(role.group);
    }
  }, true);

  addEventListener('scroll', place, { capture: true, passive: true });
  addEventListener('resize', place, { passive: true });

  // MARK: Submission

  const offered = createOfferedStore();
  const SUBMIT_TEXT = /log.?in|sign.?in|sign.?up|register|continue|next|submit|save|create|change|update|join|anmelden|connexion|entrar|iniciar/i;

  async function capture(group) {
    if (group.username?.value) lastUsername = group.username.value;
    const password = F.submittedPassword(group.passwords.map((el, k) => ({ value: el.value, isNew: group.newPasswords[k] })));
    if (!password) return;
    const username = group.username?.value || lastUsername;
    if (!(await offered.claim(username, password))) return;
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

  // MARK: Popup fill

  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender.id !== chrome.runtime.id || sender.tab || message?.type !== 'fill-request') return false;
    scan();
    const focused = current && roles.get(current.el)?.group;
    const group = focused
      ?? groups.find((g) => g.passwords.some(isFieldFillable))
      ?? groups.find((g) => g.username && isFieldFillable(g.username));
    if (!group) {
      sendResponse({ ok: false, error: 'no-fields' });
      return false;
    }
    ask({ type: 'credentials', id: message.id }).then((r) => {
      if (!r.ok) return sendResponse({ ok: false, error: r.error });
      const filled = fillLogin(group, r.result);
      sendResponse(filled ? { ok: true } : { ok: false, error: 'no-fields' });
    });
    return true;
  });

  scan();
})();
