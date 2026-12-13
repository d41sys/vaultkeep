import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createEnvironment } from './helpers/mini-dom.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const EXT_DIR = path.resolve(__dirname, '..');
const POPUP_HTML = fs.readFileSync(path.join(EXT_DIR, 'popup.html'), 'utf8');
const POPUP_JS = path.join(EXT_DIR, 'popup.js');

async function setupPopup({ tabId = 7, tabUrl = 'https://vault.example.com/signin', onMessage }) {
  const sent = [];
  const chrome = {
    runtime: {
      id: 'vaultkeep-ext-id',
      sendMessage: async (msg) => {
        const plain = structuredClone(msg);
        sent.push(plain);
        return onMessage(plain);
      },
    },
    tabs: {
      query: async () => [{ id: tabId, url: tabUrl }],
    },
  };

  const env = createEnvironment({ url: 'chrome-extension://vaultkeep-ext-id/popup.html', html: POPUP_HTML, chrome });
  env.loadScript(POPUP_JS);
  await env.flushMicrotasks();

  const $ = (id) => env.document.getElementById(id);
  return { env, sent, $ };
}

test('unassociated state displays Connect button and transitions to login list on approval', async () => {
  let associated = false;
  const { env, sent, $ } = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: associated ? { associated: true, state: 'unlocked' } : { associated: false } };
      if (msg.type === 'associate') {
        associated = true;
        return { ok: true, result: { clientID: 'client-1' } };
      }
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://vault.example.com/signin',
            logins: [{ id: '1', title: 'Vault Account', username: 'alice', hasTOTP: false }],
          },
        };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  assert.equal($('connect').hidden, false);
  assert.equal($('message').hidden, false);
  assert.match($('message').textContent, /Connect this browser to VaultKeep/);
  assert.equal($('search').hidden, true);

  env.clickAt($('connect'));
  await env.flushMicrotasks();

  assert.equal($('connect').hidden, true);
  assert.equal($('connect').disabled, false);
  assert.equal($('message').hidden, true);
  assert.equal($('site').textContent, 'vault.example.com');
  assert.equal($('search').hidden, false);
  assert.equal(env.document.activeElement, $('search'));
  assert.equal($('logins').children.length, 1);
  assert.deepEqual(sent.map((m) => m.type), ['status', 'associate', 'status', 'popup-list']);
});

test('locked state surfaces locked message and hides search', async () => {
  const { $ } = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'locked' } };
      return { ok: false, error: 'unexpected' };
    },
  });

  assert.equal($('connect').hidden, true);
  assert.equal($('search').hidden, true);
  assert.equal($('message').hidden, false);
  assert.equal($('message').textContent, 'VaultKeep is locked. Unlock it in the app.');
});

test('renders logins, filters via search input, and handles empty states', async () => {
  const { env, $ } = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://shop.example.org/login',
            logins: [
              { id: 'a', title: 'Personal Shop', username: 'alice@example.org', hasTOTP: true },
              { id: 'b', title: 'Work Admin', username: 'ops-bot', hasTOTP: false },
            ],
          },
        };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  assert.equal($('site').textContent, 'shop.example.org');
  assert.equal($('logins').children.length, 2);

  // First item has TOTP -> 4 buttons; second item has no TOTP -> 3 buttons.
  assert.equal($('logins').children[0].querySelectorAll('button').length, 4);
  assert.equal($('logins').children[1].querySelectorAll('button').length, 3);

  // Filter by username substring (case-insensitive).
  $('search').value = 'OPS';
  $('search').dispatchEvent(new env.window.Event('input', { bubbles: true }));
  assert.equal($('logins').children.length, 1);
  assert.equal($('logins').children[0].querySelector('.title').textContent, 'Work Admin');

  // Filter with no matches.
  $('search').value = 'nonexistent';
  $('search').dispatchEvent(new env.window.Event('input', { bubbles: true }));
  assert.equal($('logins').children.length, 1);
  assert.equal($('logins').children[0].textContent, 'No matches.');

  // Empty site list.
  const empty = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') return { ok: true, result: { url: 'https://empty.example/', logins: [] } };
      return { ok: false, error: 'unexpected' };
    },
  });
  assert.equal(empty.$('logins').children[0].textContent, 'No saved logins for this site.');
});

test('Fill closes popup, Copy actions write clipboard and clear toast on fake timer', async () => {
  const { env, sent, $ } = await setupPopup({
    tabId: 19,
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://example.com/login',
            logins: [{ id: 'id-1', title: 'Example', username: 'carol@example.com', hasTOTP: false }],
          },
        };
      }
      if (msg.type === 'popup-secret') return { ok: true, result: { value: 's3cr3t-pass' } };
      if (msg.type === 'popup-fill') return { ok: true, result: {} };
      return { ok: false, error: 'unexpected' };
    },
  });

  const buttons = $('logins').children[0].querySelectorAll('button');
  const [fillBtn, copyUserBtn, copyPassBtn] = buttons;

  env.clickAt(copyUserBtn);
  await env.flushMicrotasks();
  assert.deepEqual(env.clipboardWrites, ['carol@example.com']);
  assert.equal($('toast').textContent, 'Username copied');

  env.advanceTime(1999);
  assert.equal($('toast').textContent, 'Username copied');
  env.advanceTime(1);
  assert.equal($('toast').textContent, '');

  env.clickAt(copyPassBtn);
  await env.flushMicrotasks();
  assert.deepEqual(env.clipboardWrites, ['carol@example.com', 's3cr3t-pass']);
  assert.equal($('toast').textContent, 'Password copied');
  assert.deepEqual(sent.at(-1), { type: 'popup-secret', tabId: 19, id: 'id-1', field: 'password' });

  env.advanceTime(2000);
  assert.equal($('toast').textContent, '');

  assert.equal(env.isClosed(), false);
  env.clickAt(fillBtn);
  await env.flushMicrotasks();
  assert.deepEqual(sent.at(-1), { type: 'popup-fill', tabId: 19, id: 'id-1' });
  assert.equal(env.isClosed(), true);
});

test('TOTP button displays code + countdown, copies code, and resets via deterministic fake timer', async () => {
  const { env, sent, $ } = await setupPopup({
    tabId: 11,
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://example.com/',
            logins: [{ id: 'totp-1', title: 'MFA Site', username: 'dana', hasTOTP: true }],
          },
        };
      }
      if (msg.type === 'popup-totp') return { ok: true, result: { code: '739104', remaining: 18 } };
      return { ok: false, error: 'unexpected' };
    },
  });

  const codeBtn = $('logins').children[0].querySelectorAll('button')[3];
  assert.equal(codeBtn.textContent, 'Code');

  env.clickAt(codeBtn);
  await env.flushMicrotasks();

  assert.deepEqual(sent.at(-1), { type: 'popup-totp', tabId: 11, id: 'totp-1' });
  assert.equal(codeBtn.querySelector('.code').textContent, '739104');
  assert.equal(codeBtn.textContent, '739104 18s');
  assert.deepEqual(env.clipboardWrites, ['739104']);
  assert.equal($('toast').textContent, 'Code copied');

  // Toast clears at 2s; TOTP button stays shown until 18s.
  env.advanceTime(2000);
  assert.equal($('toast').textContent, '');
  assert.equal(codeBtn.textContent, '739104 18s');

  env.advanceTime(15999);
  assert.equal(codeBtn.textContent, '739104 18s');
  env.advanceTime(1);
  assert.equal(codeBtn.textContent, 'Code');
});

test('password generator copies generated password and surfaces errors cleanly', async () => {
  let failNext = false;
  const { env, $ } = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') return { ok: true, result: { url: 'https://example.com/', logins: [] } };
      if (msg.type === 'generate') {
        if (failNext) return { ok: false, error: 'app-not-running' };
        return { ok: true, result: { password: 'Gen!Password#2026' } };
      }
      return { ok: false, error: 'unexpected' };
    },
  });

  env.clickAt($('generate'));
  await env.flushMicrotasks();
  assert.deepEqual(env.clipboardWrites, ['Gen!Password#2026']);
  assert.equal($('toast').textContent, 'New password copied');

  failNext = true;
  env.clickAt($('generate'));
  await env.flushMicrotasks();
  assert.equal($('message').hidden, false);
  assert.equal($('message').textContent, 'Open VaultKeep on this Mac to use your passwords.');
});

test('surfaces unsupported-page and host-not-installed errors cleanly', async () => {
  const unsupported = await setupPopup({
    onMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') return { ok: false, error: 'unsupported-page' };
      return { ok: false, error: 'unexpected' };
    },
  });
  assert.equal(unsupported.$('message').hidden, false);
  assert.equal(unsupported.$('message').textContent, 'VaultKeep works on http and https pages only.');

  const noHost = await setupPopup({
    onMessage: async () => ({ ok: false, error: 'host-not-installed' }),
  });
  assert.equal(noHost.$('message').hidden, false);
  assert.match(noHost.$('message').textContent, /browser helper is not installed/);
});
