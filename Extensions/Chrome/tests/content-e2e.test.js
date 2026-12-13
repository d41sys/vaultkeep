import { test } from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createEnvironment } from './helpers/mini-dom.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const EXT_DIR = path.resolve(__dirname, '..');
const FORMS_JS = path.join(EXT_DIR, 'lib/forms.js');
const UI_GUARD_JS = path.join(EXT_DIR, 'lib/ui-guard.js');
const CONTENT_JS = path.join(EXT_DIR, 'content.js');

function setupPage({ url = 'https://example.com/login', topUrl, html = '', onMessage = async () => ({ ok: false, error: 'unhandled' }) } = {}) {
  const sent = [];
  const runtimeListeners = [];

  const chrome = {
    runtime: {
      id: 'vaultkeep-ext-id',
      sendMessage: async (msg) => {
        const plain = structuredClone(msg);
        sent.push(plain);
        return onMessage(plain);
      },
      onMessage: {
        addListener: (fn) => runtimeListeners.push(fn),
      },
    },
    dom: {
      openOrClosedShadowRoot: (el) => el._shadowRoot ?? null,
    },
  };

  const env = createEnvironment({ url, topUrl, html, chrome });
  env.loadScript(FORMS_JS);
  env.loadScript(UI_GUARD_JS);
  env.loadScript(CONTENT_JS);

  function getUI() {
    const host = env.document.querySelector('vaultkeep-ui');
    if (!host) return null;
    const shadow = host._shadowRoot;
    return {
      host,
      shadow,
      icon: shadow.querySelector('.icon'),
      menu: shadow.querySelector('.menu'),
    };
  }

  function deliverRuntimeMessage(message, sender = { id: 'vaultkeep-ext-id' }) {
    return new Promise((resolve) => {
      if (runtimeListeners.length === 0) return resolve({ handled: false });
      let handled = false;
      for (const listener of runtimeListeners) {
        let responded = false;
        const ret = listener(message, sender, (response) => {
          responded = true;
          resolve({ handled: true, response: structuredClone(response) });
        });
        if (ret === true || responded) {
          handled = true;
          break;
        }
      }
      if (!handled) resolve({ handled: false });
    });
  }

  return { env, sent, runtimeListeners, getUI, deliverRuntimeMessage };
}

test('discovers login form inside open Shadow DOM (inserted dynamically) and fills via inline top-layer menu', async () => {
  const { env, sent, getUI } = setupPage({
    html: '<!doctype html><html><body></body></html>',
    onMessage: async (msg) => {
      if (msg.type === 'list') {
        return { ok: true, result: { logins: [{ id: 'acc-1', title: 'Example', username: 'alice@example.com', hasTOTP: false }] } };
      }
      if (msg.type === 'credentials' && msg.id === 'acc-1') {
        return { ok: true, result: { username: 'alice@example.com', password: 'correct-horse-password' } };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  const mount = env.document.createElement('div');
  const shadow = mount.attachShadow({ mode: 'open' });
  shadow.innerHTML = `
    <form id="shadow-login">
      <input id="email" type="email" name="email" autocomplete="username">
      <input id="pw" type="password" name="password" autocomplete="current-password">
    </form>
  `;
  env.document.body.append(mount);

  // Trigger throttled MutationObserver rescan (300 ms).
  await env.flushMicrotasks();
  env.advanceTime(300);

  const email = shadow.getElementById('email');
  const pw = shadow.getElementById('pw');
  email.focus();

  const ui = getUI();
  assert.ok(ui, 'vaultkeep-ui host attached');
  assert.equal(ui.host.matches(':popover-open'), true);
  assert.equal(ui.icon.hidden, false);
  assert.equal(ui.menu.hidden, true);

  // Wait MIN_VISIBLE_MS (300 ms) then click inline badge.
  env.advanceTime(300);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();

  assert.equal(ui.menu.hidden, false);
  const itemBtn = ui.menu.querySelector('.item');
  assert.ok(itemBtn, 'login item rendered in menu');
  assert.match(itemBtn.textContent, /Example/);
  assert.match(itemBtn.textContent, /alice@example\.com/);

  // Wait MIN_VISIBLE_MS (300 ms) for menu item then click to fill.
  env.advanceTime(300);
  env.clickAt(itemBtn);
  await env.flushMicrotasks();

  assert.equal(email.value, 'alice@example.com');
  assert.equal(pw.value, 'correct-horse-password');
  assert.equal(ui.icon.hidden, true);
  assert.equal(ui.menu.hidden, true);
  assert.deepEqual(sent.map((m) => m.type), ['list', 'credentials']);
});

test('clickjacking guard rejects too-soon, untrusted, disguised, top-layer-hijacked, and post-RPC hidden clicks', async () => {
  let resolveCreds;
  const { env, sent, getUI } = setupPage({
    html: `
      <!doctype html><html><body>
        <form>
          <input id="u" type="email" name="email">
          <input id="p" type="password" name="password">
        </form>
        <div id="decoy" popover="manual">Decoy</div>
      </body></html>
    `,
    onMessage: (msg) => {
      if (msg.type === 'list') {
        return Promise.resolve({ ok: true, result: { logins: [{ id: '1', title: 'Site', username: 'bob', hasTOTP: false }] } });
      }
      if (msg.type === 'credentials') {
        return new Promise((resolve) => { resolveCreds = resolve; });
      }
      return Promise.resolve({ ok: false, error: 'unexpected' });
    },
  });

  const u = env.document.getElementById('u');
  const p = env.document.getElementById('p');
  const decoy = env.document.getElementById('decoy');

  // 1. Click too soon (100 ms < 300 ms MIN_VISIBLE_MS) -> rejected, no RPC sent.
  u.focus();
  const ui = getUI();
  env.advanceTime(100);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  assert.equal(ui.icon.hidden, true);
  assert.equal(sent.length, 0);

  // 2. Untrusted click after 300 ms -> rejected.
  u.blur();
  u.focus();
  env.advanceTime(350);
  env.clickAt(ui.icon, { isTrusted: false });
  await env.flushMicrotasks();
  assert.equal(ui.icon.hidden, true);
  assert.equal(sent.length, 0);

  // 3. Page tampers with ancestor opacity or host transform -> rejected.
  u.blur();
  u.focus();
  env.advanceTime(350);
  env.document.documentElement.style.opacity = '0.5';
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  assert.equal(ui.icon.hidden, true);
  assert.equal(sent.length, 0);
  env.document.documentElement.style.opacity = '1';

  u.blur();
  u.focus();
  env.advanceTime(350);
  ui.host.style.transform = 'scale(0.5)';
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  assert.equal(ui.icon.hidden, true);
  assert.equal(sent.length, 0);
  ui.host.style.transform = 'none';

  // 4. Another popover enters top layer after our host -> rejected.
  u.blur();
  u.focus();
  env.advanceTime(350);
  decoy.showPopover();
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  assert.equal(ui.icon.hidden, true);
  assert.equal(sent.length, 0);
  decoy.hidePopover();

  // 5. Clean click opens menu, but clicking menu item too soon (120 ms) is rejected.
  u.blur();
  u.focus();
  env.advanceTime(300);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  assert.equal(ui.menu.hidden, false);
  env.advanceTime(120);
  env.clickAt(ui.menu.querySelector('.item'));
  await env.flushMicrotasks();
  assert.equal(ui.menu.hidden, true);
  assert.equal(sent.filter((m) => m.type === 'credentials').length, 0);

  // 6. Clean menu item click starts credentials RPC, then page hides document before RPC resolves -> fill aborted!
  u.blur();
  u.focus();
  env.advanceTime(300);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  env.advanceTime(300);
  env.clickAt(ui.menu.querySelector('.item'));
  await env.flushMicrotasks();
  assert.equal(sent.filter((m) => m.type === 'credentials').length, 1);

  env.document.documentElement.style.visibility = 'hidden';
  resolveCreds({ ok: true, result: { username: 'bob', password: 'secret' } });
  await env.flushMicrotasks();

  assert.equal(u.value, '');
  assert.equal(p.value, '');
});

test('fills inputs via HTMLInputElement prototype value setter and fires native input/change events', async () => {
  const { env, getUI } = setupPage({
    html: `
      <!doctype html><html><body>
        <form>
          <input id="email" type="email" name="email">
          <input id="password" type="password" name="password">
        </form>
      </body></html>
    `,
    onMessage: async (msg) => {
      if (msg.type === 'list') {
        return { ok: true, result: { logins: [{ id: 'r1', title: 'ReactApp', username: 'dev@example.com', hasTOTP: false }] } };
      }
      if (msg.type === 'credentials') {
        return { ok: true, result: { username: 'dev@example.com', password: 'react-password-99' } };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  const email = env.document.getElementById('email');
  const password = env.document.getElementById('password');
  const protoDesc = Object.getOwnPropertyDescriptor(env.window.HTMLInputElement.prototype, 'value');

  // Install React-style per-instance value tracker wrapper on both inputs.
  let instanceSetterCalls = 0;
  for (const input of [email, password]) {
    Object.defineProperty(input, 'value', {
      configurable: true,
      get() { return protoDesc.get.call(this); },
      set(v) {
        instanceSetterCalls++;
        protoDesc.set.call(this, v);
      },
    });
  }

  const events = [];
  for (const input of [email, password]) {
    input.addEventListener('input', (e) => events.push({ id: input.id, type: e.type, inputType: e.inputType, data: e.data, bubbles: e.bubbles }));
    input.addEventListener('change', (e) => events.push({ id: input.id, type: e.type, bubbles: e.bubbles }));
  }

  email.focus();
  const ui = getUI();
  env.advanceTime(300);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();
  env.advanceTime(300);
  env.clickAt(ui.menu.querySelector('.item'));
  await env.flushMicrotasks();

  // Prototype setter bypassed per-instance wrapper completely.
  assert.equal(instanceSetterCalls, 0);
  assert.equal(email.value, 'dev@example.com');
  assert.equal(password.value, 'react-password-99');
  assert.deepEqual(events, [
    { id: 'email', type: 'input', inputType: 'insertReplacementText', data: 'dev@example.com', bubbles: true },
    { id: 'email', type: 'change', bubbles: true },
    { id: 'password', type: 'input', inputType: 'insertReplacementText', data: 'react-password-99', bubbles: true },
    { id: 'password', type: 'change', bubbles: true },
  ]);
});

test('discovers and fills a 6-box segmented OTP form via inline TOTP menu', async () => {
  const { env, sent, getUI } = setupPage({
    html: `
      <!doctype html><html><body>
        <form id="otp-form">
          <input id="d0" type="text" maxlength="1" inputmode="numeric">
          <input id="d1" type="text" maxlength="1" inputmode="numeric">
          <input id="d2" type="text" maxlength="1" inputmode="numeric">
          <input id="d3" type="text" maxlength="1" inputmode="numeric">
          <input id="d4" type="text" maxlength="1" inputmode="numeric">
          <input id="d5" type="text" maxlength="1" inputmode="numeric">
        </form>
      </body></html>
    `,
    onMessage: async (msg) => {
      if (msg.type === 'list') {
        return {
          ok: true,
          result: {
            logins: [
              { id: 'no-totp', title: 'Plain', username: 'a', hasTOTP: false },
              { id: 'with-totp', title: 'Vault Site', username: 'alice', hasTOTP: true },
            ],
          },
        };
      }
      if (msg.type === 'totp' && msg.id === 'with-totp') {
        return { ok: true, result: { code: '482913', remaining: 22 } };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  const boxes = [0, 1, 2, 3, 4, 5].map((i) => env.document.getElementById(`d${i}`));
  boxes[0].focus();

  const ui = getUI();
  assert.equal(ui.icon.hidden, false);
  env.advanceTime(300);
  env.clickAt(ui.icon);
  await env.flushMicrotasks();

  const items = ui.menu.querySelectorAll('.item');
  assert.equal(items.length, 1, 'only TOTP-enabled login appears in OTP menu');
  env.advanceTime(300);
  env.clickAt(items[0]);
  await env.flushMicrotasks();

  assert.deepEqual(boxes.map((b) => b.value), ['4', '8', '2', '9', '1', '3']);
  assert.deepEqual(sent.map((m) => m.type), ['list', 'totp']);
});

test('handles popup fill-request messages and rejects unauthorized or empty-page requests', async () => {
  const { env, deliverRuntimeMessage } = setupPage({
    html: `
      <!doctype html><html><body>
        <form>
          <input id="user" type="text" name="username">
          <input id="pass" type="password" name="password">
        </form>
      </body></html>
    `,
    onMessage: async (msg) => {
      if (msg.type === 'credentials' && msg.id === 'login-42') {
        return { ok: true, result: { username: 'carol', password: 'filled-from-popup' } };
      }
      return { ok: false, error: 'not-found' };
    },
  });

  // Spoofed sender from a tab or wrong extension id must be ignored.
  const spoofedTab = await deliverRuntimeMessage({ type: 'fill-request', id: 'login-42' }, { id: 'vaultkeep-ext-id', tab: { id: 1 } });
  assert.equal(spoofedTab.handled, false);
  const wrongExt = await deliverRuntimeMessage({ type: 'fill-request', id: 'login-42' }, { id: 'other-ext' });
  assert.equal(wrongExt.handled, false);

  // Legitimate popup fill-request succeeds.
  const okRes = await deliverRuntimeMessage({ type: 'fill-request', id: 'login-42' });
  assert.deepEqual(okRes, { handled: true, response: { ok: true } });
  assert.equal(env.document.getElementById('user').value, 'carol');
  assert.equal(env.document.getElementById('pass').value, 'filled-from-popup');

  // Empty page returns no-fields.
  const empty = setupPage({ html: '<!doctype html><html><body><p>Hello</p></body></html>' });
  const emptyRes = await empty.deliverRuntimeMessage({ type: 'fill-request', id: 'login-42' });
  assert.deepEqual(emptyRes, { handled: true, response: { ok: false, error: 'no-fields' } });
});

test('captures credentials on form submit and change-password submission with deduplication', async () => {
  const { env, sent } = setupPage({
    html: `
      <!doctype html><html><body>
        <form id="login-form">
          <input id="u" type="email" name="email">
          <input id="p" type="password" name="password">
          <button id="go" type="submit">Sign in</button>
        </form>
        <form id="change-form">
          <input id="cur" type="password" autocomplete="current-password">
          <input id="new1" type="password" autocomplete="new-password">
          <input id="new2" type="password" autocomplete="new-password">
        </form>
      </body></html>
    `,
    onMessage: async () => ({ ok: true, result: { result: 'saved' } }),
  });

  const u = env.document.getElementById('u');
  const p = env.document.getElementById('p');
  const form = env.document.getElementById('login-form');
  const go = env.document.getElementById('go');

  u.value = 'dana@example.com';
  p.value = 'initial-pass';

  // Submitting via trusted button click and native submit event should send `save` only once.
  env.clickAt(go);
  form.dispatchEvent(new env.window.Event('submit', { bubbles: true, cancelable: true }));
  await env.flushMicrotasks();

  const saves = sent.filter((m) => m.type === 'save');
  assert.equal(saves.length, 1);
  assert.deepEqual(saves[0], { type: 'save', username: 'dana@example.com', password: 'initial-pass' });

  // Submitting change-password form captures the NEW password and carries lastUsername.
  env.document.getElementById('cur').value = 'initial-pass';
  env.document.getElementById('new1').value = 'rotated-pass-2026';
  env.document.getElementById('new2').value = 'rotated-pass-2026';
  env.document.getElementById('change-form').dispatchEvent(new env.window.Event('submit', { bubbles: true, cancelable: true }));
  await env.flushMicrotasks();

  const allSaves = sent.filter((m) => m.type === 'save');
  assert.equal(allSaves.length, 2);
  assert.deepEqual(allSaves[1], { type: 'save', username: 'dana@example.com', password: 'rotated-pass-2026' });
});

test('refuses to run inside cross-origin iframes', () => {
  const { runtimeListeners, getUI } = setupPage({
    url: 'https://embedded.other.example/frame',
    topUrl: 'https://parent.example/',
    html: '<!doctype html><html><body><form><input type="email"><input type="password"></form></body></html>',
  });
  assert.equal(getUI(), null);
  assert.equal(runtimeListeners.length, 0);
});
