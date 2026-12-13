import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createPopupController, formatErrorMessage, GENERIC_ERROR_MESSAGE, MESSAGES } from '../lib/popup-controller.js';

/** Minimal DOM element stub supporting only safe DOM APIs (no innerHTML). */
class StubElement {
  constructor(tagName, id = '') {
    this.tagName = tagName.toUpperCase();
    this.id = id;
    this.className = '';
    this.hidden = false;
    this.disabled = false;
    this.value = '';
    this.focused = false;
    this.children = [];
    this.listeners = new Map();
  }

  get textContent() {
    return this.children.map((c) => (typeof c === 'string' ? c : c.textContent)).join('');
  }

  set textContent(value) {
    const str = value == null ? '' : String(value);
    this.children = str === '' ? [] : [str];
  }

  append(...nodes) {
    for (const node of nodes) {
      this.children.push(typeof node === 'string' ? node : node);
    }
  }

  replaceChildren(...nodes) {
    this.children = [];
    this.append(...nodes);
  }

  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(fn);
  }

  removeEventListener(type, fn) {
    this.listeners.get(type)?.delete(fn);
  }

  dispatch(type, event = {}) {
    for (const fn of [...(this.listeners.get(type) ?? [])]) {
      fn(event);
    }
  }

  click() {
    this.dispatch('click', {});
  }

  focus() {
    this.focused = true;
  }
}

function createFakeTimers() {
  let nextId = 1;
  const timeouts = new Map();
  const intervals = new Map();
  let currentTime = 1_000_000;

  return {
    timeouts,
    intervals,
    now: () => currentTime,
    setTimeout(fn, ms) {
      const id = nextId++;
      timeouts.set(id, { fn, ms });
      return id;
    },
    clearTimeout(id) {
      timeouts.delete(id);
    },
    setInterval(fn, ms) {
      const id = nextId++;
      intervals.set(id, { fn, ms });
      return id;
    },
    clearInterval(id) {
      intervals.delete(id);
    },
    tickIntervals(stepMs = 1000) {
      currentTime += stepMs;
      for (const [id, entry] of [...intervals.entries()]) {
        if (intervals.has(id)) entry.fn();
      }
    },
    flushTimeouts() {
      for (const [id, entry] of [...timeouts.entries()]) {
        timeouts.delete(id);
        entry.fn();
      }
    },
  };
}

function createHarness(overrides = {}) {
  const elements = {
    site: new StubElement('span', 'site'),
    message: Object.assign(new StubElement('p', 'message'), { hidden: true }),
    connect: Object.assign(new StubElement('button', 'connect'), { hidden: true }),
    search: Object.assign(new StubElement('input', 'search'), { hidden: true }),
    logins: new StubElement('ul', 'logins'),
    generate: new StubElement('button', 'generate'),
    toast: new StubElement('span', 'toast'),
  };

  const doc = {
    getElementById: (id) => elements[id] ?? null,
    createElement: (tag) => new StubElement(tag),
  };

  let closed = false;
  const win = {
    close: () => { closed = true; },
    get closed() { return closed; },
  };

  const clipboard = [];
  const sent = [];
  const timers = createFakeTimers();

  const defaultSendMessage = async (msg) => {
    sent.push(msg);
    if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
    if (msg.type === 'popup-list') {
      return {
        ok: true,
        result: {
          url: 'https://example.com/login',
          logins: [
            { id: '1', title: 'Example', username: 'alice@example.com', hasTOTP: true },
            { id: '2', title: 'Backup', username: '', hasTOTP: false },
          ],
        },
      };
    }
    if (msg.type === 'popup-fill') return { ok: true, result: {} };
    if (msg.type === 'popup-secret') return { ok: true, result: { value: 's3cret-pass' } };
    if (msg.type === 'popup-totp') return { ok: true, result: { code: '123456', remaining: 3 } };
    if (msg.type === 'generate') return { ok: true, result: { password: 'gen-password-123' } };
    if (msg.type === 'associate') return { ok: true, result: { clientID: 'client-1' } };
    return { ok: false, error: 'bad-request' };
  };

  const controller = createPopupController({
    doc,
    win,
    sendMessage: overrides.sendMessage ?? defaultSendMessage,
    queryActiveTab: overrides.queryActiveTab ?? (async () => [{ id: 7 }]),
    writeClipboard: overrides.writeClipboard ?? (async (text) => { clipboard.push(text); }),
    setTimeout: timers.setTimeout,
    clearTimeout: timers.clearTimeout,
    setInterval: timers.setInterval,
    clearInterval: timers.clearInterval,
    now: overrides.now ?? timers.now,
  });

  function findButtons(rowIndex = 0) {
    const li = elements.logins.children[rowIndex];
    const actions = li.children[2];
    return actions.children;
  }

  return { controller, elements, win, clipboard, sent, timers, findButtons };
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

async function flushMicrotasks() {
  await new Promise((resolve) => globalThis.setImmediate(resolve));
}

test('formatErrorMessage maps all 17 known error codes and blocks prototype/raw leakage', () => {
  const expectedCodes = [
    'app-not-running',
    'host-not-installed',
    'locked',
    'denied',
    'unknown-client',
    'unsupported-page',
    'no-fields',
    'not-found',
    'bad-mac',
    'stale-request',
    'replayed-nonce',
    'bad-request',
    'message-too-large',
    'save-failed',
    'cross-origin-frame',
    'internal-error',
    'extension-unavailable',
  ];

  assert.equal(Object.keys(MESSAGES).length, 17);
  for (const code of expectedCodes) {
    assert.equal(Object.hasOwn(MESSAGES, code), true, `missing error code: ${code}`);
    const message = formatErrorMessage(code);
    assert.equal(typeof message, 'string');
    assert.ok(message.length > 0);
    assert.notEqual(message, GENERIC_ERROR_MESSAGE);
  }

  // Prototype property names must never return functions or non-string values.
  for (const protoKey of ['toString', 'constructor', '__proto__', 'valueOf', 'hasOwnProperty']) {
    assert.equal(formatErrorMessage(protoKey), GENERIC_ERROR_MESSAGE);
  }

  // Raw error strings and non-strings must never leak into user-facing copy.
  const raw = 'TypeError: sensitive internal detail at /private/path';
  assert.equal(formatErrorMessage(raw), GENERIC_ERROR_MESSAGE);
  assert.equal(formatErrorMessage(raw).includes('sensitive'), false);
  assert.equal(formatErrorMessage(null), GENERIC_ERROR_MESSAGE);
  assert.equal(formatErrorMessage(undefined), GENERIC_ERROR_MESSAGE);
  assert.equal(formatErrorMessage(42), GENERIC_ERROR_MESSAGE);
  assert.equal(formatErrorMessage({}), GENERIC_ERROR_MESSAGE);
});

test('load() renders logins, focuses search, parses host safely, and closes popup on Fill', async () => {
  const { controller, elements, win, findButtons, sent } = createHarness();
  await controller.load();

  assert.equal(elements.site.textContent, 'example.com');
  assert.equal(elements.search.hidden, false);
  assert.equal(elements.search.focused, true);
  assert.equal(elements.message.hidden, true);
  assert.equal(elements.connect.hidden, true);
  assert.equal(elements.logins.children.length, 2);

  const [fillBtn] = findButtons(0);
  fillBtn.click();
  await flushMicrotasks();

  assert.equal(sent.some((m) => m.type === 'popup-fill' && m.tabId === 7 && m.id === '1'), true);
  assert.equal(win.closed, true);

  controller.destroy();
});

test('load() handles malformed URL safely without throwing', async () => {
  const { controller, elements } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') return { ok: true, result: { url: 'not a valid url', logins: [] } };
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  assert.equal(elements.site.textContent, '');
  assert.equal(elements.message.hidden, true);
  assert.equal(elements.logins.children[0].textContent, 'No saved logins for this site.');
  controller.destroy();
});

test('load() checks tab?.id !== undefined before calling popup-list', async () => {
  const calls = [];
  const { controller, elements } = createHarness({
    queryActiveTab: async () => [],
    sendMessage: async (msg) => {
      calls.push(msg.type);
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      throw new Error('popup-list should not be called');
    },
  });

  await controller.load();
  assert.deepEqual(calls, ['status']);
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['unsupported-page']);
  assert.equal(elements.search.hidden, true);
  controller.destroy();
});

test('sendMessage throwing maps cleanly to extension-unavailable without leaking exception text', async () => {
  const { controller, elements } = createHarness({
    sendMessage: async () => {
      throw new Error('Could not establish connection. Receiving end does not exist.');
    },
  });

  await controller.load();
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['extension-unavailable']);
  assert.equal(elements.message.textContent.includes('Receiving end'), false);
  controller.destroy();
});

test('loadSeq race guard ignores stale responses from an earlier load()', async () => {
  const firstList = deferred();
  const secondList = deferred();
  let listCount = 0;

  const { controller, elements } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        listCount += 1;
        return listCount === 1 ? firstList.promise : secondList.promise;
      }
      return { ok: false, error: 'bad-request' };
    },
  });

  const p1 = controller.load();
  await flushMicrotasks();
  assert.equal(listCount, 1);

  const p2 = controller.load();
  await flushMicrotasks();
  assert.equal(listCount, 2);

  secondList.resolve({
    ok: true,
    result: { url: 'https://fresh.example/', logins: [{ id: 'fresh', title: 'Fresh', username: 'new', hasTOTP: false }] },
  });
  await p2;

  firstList.resolve({
    ok: true,
    result: { url: 'https://stale.example/', logins: [{ id: 'stale', title: 'Stale', username: 'old', hasTOTP: false }] },
  });
  await p1;

  assert.equal(elements.site.textContent, 'fresh.example');
  assert.equal(elements.logins.children.length, 1);
  assert.equal(elements.logins.children[0].children[0].textContent, 'Fresh');
  controller.destroy();
});

test('mid-session unknown-client and locked clear #logins, hide #search, clear timers, and toggle #connect', async () => {
  const actions = [
    { name: 'popup-secret', trigger: (h) => h.findButtons(0)[2].click(), type: 'popup-secret' },
    { name: 'popup-totp', trigger: (h) => h.findButtons(0)[3].click(), type: 'popup-totp' },
    { name: 'popup-fill', trigger: (h) => h.findButtons(0)[0].click(), type: 'popup-fill' },
    { name: 'generate', trigger: (h) => h.elements.generate.click(), type: 'generate' },
  ];

  for (const errorCode of ['unknown-client', 'locked']) {
    for (const action of actions) {
      let totpCalls = 0;
      const h = createHarness({
        sendMessage: async (msg) => {
          if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
          if (msg.type === 'popup-list') {
            return {
              ok: true,
              result: {
                url: 'https://example.com',
                logins: [{ id: '1', title: 'Example', username: 'alice', hasTOTP: true }],
              },
            };
          }
          if (msg.type === action.type) {
            if (action.type === 'popup-totp' && totpCalls === 0) {
              totpCalls += 1;
              return { ok: true, result: { code: '654321', remaining: 10 } };
            }
            return { ok: false, error: errorCode };
          }
          if (msg.type === 'popup-totp') return { ok: true, result: { code: '654321', remaining: 10 } };
          return { ok: true, result: {} };
        },
      });

      await h.controller.load();
      // Start an active TOTP countdown before triggering the error so we verify timer cleanup too.
      h.findButtons(0)[3].click();
      await flushMicrotasks();
      assert.equal(h.timers.intervals.size, 1);

      action.trigger(h);
      await flushMicrotasks();

      assert.equal(h.elements.logins.children.length, 0, `${action.name} on ${errorCode} clears #logins`);
      assert.equal(h.elements.search.hidden, true, `${action.name} on ${errorCode} hides #search`);
      assert.equal(h.elements.message.hidden, false, `${action.name} on ${errorCode} un-hides #message`);
      assert.equal(h.elements.message.textContent, MESSAGES[errorCode]);
      assert.equal(h.elements.connect.hidden, errorCode !== 'unknown-client');
      assert.equal(h.timers.intervals.size, 0, `${action.name} on ${errorCode} clears TOTP timers`);

      h.controller.destroy();
    }
  }
});

test('non-clearing error like no-fields shows #message without wiping #logins', async () => {
  const { controller, elements, findButtons } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return { ok: true, result: { url: 'https://example.com', logins: [{ id: '1', title: 'Site', username: 'u', hasTOTP: false }] } };
      }
      if (msg.type === 'popup-fill') return { ok: false, error: 'no-fields' };
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  findButtons(0)[0].click();
  await flushMicrotasks();

  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['no-fields']);
  assert.equal(elements.logins.children.length, 1);
  assert.equal(elements.search.hidden, false);
  controller.destroy();
});

test('#connect disables while in-flight, un-hides #message on error, and re-runs load() on success', async () => {
  const assoc1 = deferred();
  const assoc2 = deferred();
  let assocCount = 0;
  let associated = false;

  const { controller, elements } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: associated ? { associated: true, state: 'unlocked' } : { associated: false } };
      if (msg.type === 'associate') {
        assocCount += 1;
        return assocCount === 1 ? assoc1.promise : assoc2.promise;
      }
      if (msg.type === 'popup-list') return { ok: true, result: { url: 'https://example.com', logins: [] } };
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  assert.equal(elements.connect.hidden, false);

  elements.message.hidden = true;
  elements.connect.click();
  elements.connect.click(); // ignored while disabled
  assert.equal(elements.connect.disabled, true);
  assert.equal(elements.message.hidden, false);
  assert.equal(assocCount, 1);

  assoc1.resolve({ ok: false, error: 'denied' });
  await flushMicrotasks();

  assert.equal(elements.connect.disabled, false);
  assert.equal(elements.connect.hidden, false);
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['denied']);

  // Second attempt succeeds and loads logins.
  elements.connect.click();
  associated = true;
  assoc2.resolve({ ok: true, result: { clientID: 'c1' } });
  await flushMicrotasks();

  assert.equal(elements.connect.disabled, false);
  assert.equal(elements.connect.hidden, true);
  assert.equal(elements.site.textContent, 'example.com');
  controller.destroy();
});

test('#generate guards in-flight duplicate clicks and rejects missing/empty passwords', async () => {
  const gen1 = deferred();
  const gen2 = deferred();
  let genCount = 0;

  const { controller, elements, clipboard } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') return { ok: true, result: { url: 'https://example.com', logins: [] } };
      if (msg.type === 'generate') {
        genCount += 1;
        return genCount === 1 ? gen1.promise : gen2.promise;
      }
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  elements.generate.click();
  elements.generate.click(); // ignored while in-flight
  assert.equal(elements.generate.disabled, true);
  assert.equal(genCount, 1);

  gen1.resolve({ ok: true, result: { password: '' } });
  await flushMicrotasks();

  assert.equal(elements.generate.disabled, false);
  assert.equal(clipboard.length, 0);
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['internal-error']);

  elements.generate.click();
  gen2.resolve({ ok: true, result: { password: 'strong-generated-value' } });
  await flushMicrotasks();

  assert.equal(elements.generate.disabled, false);
  assert.deepEqual(clipboard, ['strong-generated-value']);
  assert.equal(elements.toast.textContent, 'New password copied');
  controller.destroy();
});

test('TOTP disables only while in-flight, ticks 1s countdown, cancels old timer on re-click, and survives clipboard errors', async () => {
  const fetch1 = deferred();
  const fetch2 = deferred();
  let calls = 0;
  let failClipboard = false;

  const { controller, elements, clipboard, timers, findButtons } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return { ok: true, result: { url: 'https://example.com', logins: [{ id: '1', title: 'App', username: 'u', hasTOTP: true }] } };
      }
      if (msg.type === 'popup-totp') {
        calls += 1;
        return calls === 1 ? fetch1.promise : fetch2.promise;
      }
      return { ok: false, error: 'bad-request' };
    },
    writeClipboard: async (text) => {
      if (failClipboard) throw new Error('NotAllowedError: clipboard denied');
      clipboard.push(text);
    },
  });

  await controller.load();
  const codeBtn = findButtons(0)[3];

  // Disabled only while in-flight.
  codeBtn.click();
  codeBtn.click(); // ignored while in-flight
  assert.equal(codeBtn.disabled, true);
  assert.equal(calls, 1);

  fetch1.resolve({ ok: true, result: { code: '111222', remaining: 3 } });
  await flushMicrotasks();

  assert.equal(codeBtn.disabled, false);
  assert.equal(codeBtn.textContent, '111222 3s');
  assert.deepEqual(clipboard, ['111222']);
  assert.equal(timers.intervals.size, 1);

  timers.tickIntervals(1000);
  assert.equal(codeBtn.textContent, '111222 2s');

  // Re-click after fetch completes refreshes code, cancels old timer, and handles clipboard error without freezing.
  failClipboard = true;
  codeBtn.click();
  assert.equal(codeBtn.disabled, true);
  assert.equal(calls, 2);

  fetch2.resolve({ ok: true, result: { code: '999888', remaining: 2 } });
  await flushMicrotasks();

  assert.equal(codeBtn.disabled, false);
  assert.equal(codeBtn.textContent, '999888 2s');
  assert.equal(timers.intervals.size, 1); // old timer cancelled, only 1 active
  assert.equal(elements.message.hidden, false);
  assert.equal(elements.message.textContent, MESSAGES['internal-error']);

  // Countdown still ticks and expires despite clipboard failure!
  timers.tickIntervals(1000);
  assert.equal(codeBtn.textContent, '999888 1s');
  timers.tickIntervals(1000);
  assert.equal(codeBtn.textContent, 'Code');
  assert.equal(timers.intervals.size, 0);

  controller.destroy();
  assert.equal(timers.timeouts.size, 0);
});

test('TOTP post-await guard prevents orphaned timers when render() or destroy() runs during in-flight fetch', async () => {
  // Case 1: render() runs while popup-totp is in-flight.
  {
    const pending = deferred();
    const { controller, elements, clipboard, timers, findButtons } = createHarness({
      sendMessage: async (msg) => {
        if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
        if (msg.type === 'popup-list') {
          return { ok: true, result: { url: 'https://example.com', logins: [{ id: '1', title: 'App', username: 'u', hasTOTP: true }] } };
        }
        if (msg.type === 'popup-totp') return pending.promise;
        return { ok: false, error: 'bad-request' };
      },
    });

    await controller.load();
    const oldBtn = findButtons(0)[3];
    oldBtn.click();

    // User types into search -> render() rebuilds #logins and bumps renderSeq.
    elements.search.value = 'app';
    elements.search.dispatch('input');

    pending.resolve({ ok: true, result: { code: '777777', remaining: 20 } });
    await flushMicrotasks();

    assert.equal(timers.intervals.size, 0);
    assert.equal(clipboard.length, 0);
    assert.equal(oldBtn.textContent, 'Code');
    controller.destroy();
  }

  // Case 2: destroy() runs while popup-totp is in-flight.
  {
    const pending = deferred();
    const { controller, clipboard, timers, findButtons } = createHarness({
      sendMessage: async (msg) => {
        if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
        if (msg.type === 'popup-list') {
          return { ok: true, result: { url: 'https://example.com', logins: [{ id: '1', title: 'App', username: 'u', hasTOTP: true }] } };
        }
        if (msg.type === 'popup-totp') return pending.promise;
        return { ok: false, error: 'bad-request' };
      },
    });

    await controller.load();
    findButtons(0)[3].click();
    controller.destroy();

    pending.resolve({ ok: true, result: { code: '888888', remaining: 20 } });
    await flushMicrotasks();

    assert.equal(timers.intervals.size, 0);
    assert.equal(timers.timeouts.size, 0);
    assert.equal(clipboard.length, 0);
  }
});

test('TOTP clamps invalid and extreme remaining values safely into [1, 300]', async () => {
  const cases = [
    { input: 0, expected: '1s' },
    { input: -5, expected: '1s' },
    { input: Number.NaN, expected: '1s' },
    { input: 9999, expected: '300s' },
  ];

  for (const { input, expected } of cases) {
    const { controller, timers, findButtons } = createHarness({
      sendMessage: async (msg) => {
        if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
        if (msg.type === 'popup-list') {
          return { ok: true, result: { url: 'https://example.com', logins: [{ id: '1', title: 'App', username: 'u', hasTOTP: true }] } };
        }
        if (msg.type === 'popup-totp') return { ok: true, result: { code: '424242', remaining: input } };
        return { ok: false, error: 'bad-request' };
      },
    });

    await controller.load();
    const codeBtn = findButtons(0)[3];
    codeBtn.click();
    await flushMicrotasks();

    assert.equal(codeBtn.textContent, `424242 ${expected}`);
    controller.destroy();
    assert.equal(timers.intervals.size, 0);
  }
});

test('render() and destroy() clear all active row timers and toast timers', async () => {
  const { controller, elements, timers, findButtons } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://example.com',
            logins: [
              { id: '1', title: 'One', username: 'a', hasTOTP: true },
              { id: '2', title: 'Two', username: 'b', hasTOTP: true },
            ],
          },
        };
      }
      if (msg.type === 'popup-totp') return { ok: true, result: { code: '123123', remaining: 15 } };
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  findButtons(0)[3].click();
  findButtons(1)[3].click();
  await flushMicrotasks();

  assert.equal(timers.intervals.size, 2);
  assert.equal(timers.timeouts.size, 1);

  elements.search.value = 'One';
  elements.search.dispatch('input');
  assert.equal(timers.intervals.size, 0);

  findButtons(0)[3].click();
  await flushMicrotasks();
  assert.equal(timers.intervals.size, 1);
  assert.equal(timers.timeouts.size, 1);

  controller.destroy();
  assert.equal(timers.intervals.size, 0);
  assert.equal(timers.timeouts.size, 0);
});

test('null-safe search filter, empty username guard, and conditional Escape behavior', async () => {
  const { controller, elements, clipboard, findButtons } = createHarness({
    sendMessage: async (msg) => {
      if (msg.type === 'status') return { ok: true, result: { associated: true, state: 'unlocked' } };
      if (msg.type === 'popup-list') {
        return {
          ok: true,
          result: {
            url: 'https://example.com',
            logins: [
              { id: '1', title: null, username: '   ', hasTOTP: false },
              { id: '2', title: 'Work Mail', username: undefined, hasTOTP: false },
              { id: '3', title: 'Personal', username: 'me@example.com', hasTOTP: false },
            ],
          },
        };
      }
      return { ok: false, error: 'bad-request' };
    },
  });

  await controller.load();
  assert.equal(elements.logins.children.length, 3);

  // Blank username must not call clipboard and must not claim "Username copied".
  findButtons(0)[1].click();
  await flushMicrotasks();
  assert.equal(clipboard.length, 0);
  assert.equal(elements.toast.textContent, 'No username to copy');

  // Undefined username must not call clipboard either.
  findButtons(1)[1].click();
  await flushMicrotasks();
  assert.equal(clipboard.length, 0);
  assert.equal(elements.toast.textContent, 'No username to copy');

  // Non-empty username copies normally.
  findButtons(2)[1].click();
  await flushMicrotasks();
  assert.deepEqual(clipboard, ['me@example.com']);
  assert.equal(elements.toast.textContent, 'Username copied');

  // Search filtering handles null/undefined title and username cleanly.
  elements.search.value = 'work';
  elements.search.dispatch('input');
  assert.equal(elements.logins.children.length, 1);
  assert.equal(elements.logins.children[0].children[0].textContent, 'Work Mail');

  // Escape when #search is non-empty calls preventDefault(), clears value, and restores list.
  let preventedNonEmpty = false;
  elements.search.dispatch('keydown', { key: 'Escape', preventDefault: () => { preventedNonEmpty = true; } });
  assert.equal(preventedNonEmpty, true);
  assert.equal(elements.search.value, '');
  assert.equal(elements.logins.children.length, 3);

  // Escape when #search is empty does NOT call preventDefault() so browser closes popup natively.
  let preventedEmpty = false;
  elements.search.dispatch('keydown', { key: 'Escape', preventDefault: () => { preventedEmpty = true; } });
  assert.equal(preventedEmpty, false);

  controller.destroy();
});

test('source files forbid innerHTML/outerHTML/insertAdjacentHTML and keep controller free of browser globals', () => {
  const controllerSrc = readFileSync(new URL('../lib/popup-controller.js', import.meta.url), 'utf8');
  const popupSrc = readFileSync(new URL('../popup.js', import.meta.url), 'utf8');

  for (const [name, src] of [['lib/popup-controller.js', controllerSrc], ['popup.js', popupSrc]]) {
    assert.doesNotMatch(src, /\b(innerHTML|outerHTML|insertAdjacentHTML)\b/, `${name} must not use HTML injection APIs`);
  }

  // Strip comments before checking for direct browser global references in lib/popup-controller.js.
  const codeOnly = controllerSrc.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/[^\n]*/g, '');
  assert.doesNotMatch(codeOnly, /\b(window|document|chrome|navigator)\b/, 'popup-controller.js must not touch browser globals directly');
  assert.match(popupSrc, /addEventListener\(\s*['"]pagehide['"]/, 'popup.js must bind pagehide teardown');
});
