import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import content from '../content.js';

const baseStyle = {
  display: 'inline-block',
  visibility: 'visible',
  opacity: '1',
  clipPath: 'none',
  clip: 'auto',
};

function makeField({
  isConnected = true,
  disabled = false,
  readOnly = false,
  rect = { left: 100, top: 200, right: 320, bottom: 232, width: 220, height: 32 },
  offsetWidth,
  offsetHeight,
  style = {},
  parentElement = null,
} = {}) {
  const computed = { ...baseStyle, ...style };
  const el = {
    isConnected,
    disabled,
    readOnly,
    offsetWidth: offsetWidth ?? rect.width,
    offsetHeight: offsetHeight ?? rect.height,
    parentElement,
    getBoundingClientRect: () => rect,
    _style: computed,
  };
  return el;
}

const env = {
  innerWidth: 1280,
  innerHeight: 800,
  getComputedStyle: (el) => el._style,
};

test('isFieldVisible preserves below-the-fold discovery while isFieldFillable requires viewport intersection', () => {
  const onScreen = makeField();
  assert.equal(content.isFieldVisible(onScreen, env), true);
  assert.equal(content.isFieldFillable(onScreen, env), true);

  // Below the fold: must still be discovered by scan(), but refused right before fillLogin until scrolled on screen.
  const belowFold = makeField({
    rect: { left: 100, top: 1400, right: 320, bottom: 1432, width: 220, height: 32 },
  });
  assert.equal(content.isFieldVisible(belowFold, env), true);
  assert.equal(content.isFieldFillable(belowFold, env), false);

  // Off to the right of the viewport: visible for scan, not fillable until in view.
  const rightOfViewport = makeField({
    rect: { left: 1600, top: 200, right: 1820, bottom: 232, width: 220, height: 32 },
  });
  assert.equal(content.isFieldVisible(rightOfViewport, env), true);
  assert.equal(content.isFieldFillable(rightOfViewport, env), false);

  // Partially intersecting the bottom edge of the viewport: fillable.
  const partial = makeField({
    rect: { left: 100, top: 785, right: 320, bottom: 817, width: 220, height: 32 },
  });
  assert.equal(content.isFieldVisible(partial, env), true);
  assert.equal(content.isFieldFillable(partial, env), true);
});

test('isFieldVisible rejects hidden fields, honeypots, clipped fields, and negative off-screen coordinates', () => {
  const hiddenCases = [
    ['disconnected', makeField({ isConnected: false })],
    ['display: none', makeField({ style: { display: 'none' } })],
    ['visibility: hidden', makeField({ style: { visibility: 'hidden' } })],
    ['visibility: collapse', makeField({ style: { visibility: 'collapse' } })],
    ['opacity: 0', makeField({ style: { opacity: '0' } })],
    ['opacity: 0.0', makeField({ style: { opacity: '0.0' } })],
    ['tiny width < 4px', makeField({ rect: { left: 10, top: 10, right: 13, bottom: 30, width: 3, height: 20 } })],
    ['tiny height < 4px', makeField({ rect: { left: 10, top: 10, right: 210, bottom: 13, width: 200, height: 3 } })],
    ['zero offsetWidth', makeField({ offsetWidth: 0 })],
    ['clip-path: inset(100%)', makeField({ style: { clipPath: 'inset(100%)' } })],
    ['clip-path: inset(50%)', makeField({ style: { clipPath: 'inset(50%)' } })],
    ['clip-path: circle(0px)', makeField({ style: { clipPath: 'circle(0px)' } })],
    ['clip: rect(0px, 0px, 0px, 0px)', makeField({ style: { clip: 'rect(0px, 0px, 0px, 0px)' } })],
    ['negative left off-screen', makeField({ rect: { left: -9999, top: 100, right: -9779, bottom: 132, width: 220, height: 32 } })],
    ['negative top off-screen', makeField({ rect: { left: 100, top: -500, right: 320, bottom: -468, width: 220, height: 32 } })],
  ];

  for (const [label, el] of hiddenCases) {
    assert.equal(content.isFieldVisible(el, env), false, `${label} should not be visible`);
    assert.equal(content.isFieldFillable(el, env), false, `${label} should not be fillable`);
  }

  // Ancestor opacity: 0 or clip-path: inset(100%) also hides the field.
  const invisibleParent = { _style: { ...baseStyle, opacity: '0' }, parentElement: null };
  assert.equal(content.isFieldVisible(makeField({ parentElement: invisibleParent }), env), false);
  const clippedParent = { _style: { ...baseStyle, clipPath: 'inset(100%)' }, parentElement: null };
  assert.equal(content.isFieldVisible(makeField({ parentElement: clippedParent }), env), false);

  // Non-hiding clip-path remains visible.
  assert.equal(content.isFieldVisible(makeField({ style: { clipPath: 'inset(0px)' } }), env), true);
  // Boundary 4x4 field is visible.
  const minSized = makeField({ rect: { left: 10, top: 10, right: 14, bottom: 14, width: 4, height: 4 } });
  assert.equal(content.isFieldVisible(minSized, env), true);
  assert.equal(content.isFieldFillable(minSized, env), true);

  // Ancestor depth cap (> 512 hops) must fail closed so an attacker cannot hide an invisible wrapper beyond the cap.
  let chain512 = null;
  for (let i = 0; i < 511; i++) chain512 = { _style: { ...baseStyle }, parentElement: chain512 };
  assert.equal(content.isFieldVisible(makeField({ parentElement: chain512 }), env), true);

  const deepHiddenRoot = { _style: { ...baseStyle, opacity: '0' }, parentElement: null };
  let chain513 = deepHiddenRoot;
  for (let i = 0; i < 512; i++) chain513 = { _style: { ...baseStyle }, parentElement: chain513 };
  assert.equal(content.isFieldVisible(makeField({ parentElement: chain513 }), env), false);

  // Even without an invisible root, exceeding 512 ancestors fails closed.
  let deepVisible = null;
  for (let i = 0; i < 512; i++) deepVisible = { _style: { ...baseStyle }, parentElement: deepVisible };
  assert.equal(content.isFieldVisible(makeField({ parentElement: deepVisible }), env), false);
});

test('isFieldFillable rejects disabled and readOnly fields and fillLoginFields guards against TOCTOU hiding', () => {
  const disabledField = makeField({ disabled: true });
  const readOnlyField = makeField({ readOnly: true });
  assert.equal(content.isFieldVisible(disabledField, env), true);
  assert.equal(content.isFieldFillable(disabledField, env), false);
  assert.equal(content.isFieldVisible(readOnlyField, env), true);
  assert.equal(content.isFieldFillable(readOnlyField, env), false);

  // Simulate TOCTOU: field was visible at scan time, then moved off-viewport right before fillLogin runs.
  const userField = makeField();
  const pwRect = { left: 100, top: 260, right: 320, bottom: 292, width: 220, height: 32 };
  const pwField = makeField({ rect: pwRect });
  assert.equal(content.isFieldFillable(pwField, env), true);

  // Page moves password field off-screen before the fill arrives.
  pwRect.top = 1500;
  pwRect.bottom = 1532;
  const filled = [];
  const res = content.fillLoginFields(
    { username: userField, passwords: [pwField], newPasswords: [false] },
    { username: 'alice@example.com', password: 'secret' },
    {
      isFillable: (el) => content.isFieldFillable(el, env),
      setFieldValue: (el, val) => filled.push([el, val]),
    },
  );
  assert.equal(res.filledUsername, true);
  assert.deepEqual(res.filledTargets, []);
  assert.deepEqual(filled, [[userField, 'alice@example.com']]);
});

test('topHitMatchesHostAt detects host hits, descendants, occluded overlays, DOM clobbering, and missing API', () => {
  const child = {};
  const host = { contains: (node) => node === child };
  const dialog = {};

  assert.equal(content.topHitMatchesHostAt({}, host, 10, 10), undefined);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => [host, dialog] }, host, 10, 10), true);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => [child, host] }, host, 10, 10), true);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => [dialog, host] }, host, 10, 10), false);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => [] }, host, 10, 10), false);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => [host] }, host, Number.NaN, 10), false);

  // DOM clobbering (e.g. <form name="elementsFromPoint">) must fail closed (false), never fail open (undefined).
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: { tagName: 'FORM' } }, host, 10, 10), false);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: null }, host, 10, 10), false);
  assert.equal(content.topHitMatchesHostAt({ elementsFromPoint: () => { throw new Error('clobbered'); } }, host, 10, 10), false);

  // For real Document instances, Document.prototype.elementsFromPoint bypasses clobbered own properties on document.
  const prevDocument = globalThis.Document;
  try {
    let protoHits = [dialog, host];
    class FakeDocument {}
    FakeDocument.prototype.elementsFromPoint = function () { return protoHits; };
    globalThis.Document = FakeDocument;

    const clobberedDoc = new FakeDocument();
    clobberedDoc.elementsFromPoint = { tagName: 'FORM' };
    assert.equal(content.topHitMatchesHostAt(clobberedDoc, host, 10, 10), false);

    protoHits = [host];
    assert.equal(content.topHitMatchesHostAt(clobberedDoc, host, 10, 10), true);

    // If Document.prototype.elementsFromPoint is missing or throws, fail closed (false).
    FakeDocument.prototype.elementsFromPoint = () => { throw new Error('boom'); };
    assert.equal(content.topHitMatchesHostAt(clobberedDoc, host, 10, 10), false);
    delete FakeDocument.prototype.elementsFromPoint;
    assert.equal(content.topHitMatchesHostAt(clobberedDoc, host, 10, 10), false);
  } finally {
    if (prevDocument === undefined) delete globalThis.Document;
    else globalThis.Document = prevDocument;
  }
});

test('pure-JS SHA-256 matches WebCrypto crypto.subtle on standard and boundary vectors', async () => {
  const encoder = new TextEncoder();
  const vectors = [
    ['', 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'],
    ['abc', 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'],
    ['abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq', null],
    ['a'.repeat(55), null],
    ['a'.repeat(56), null],
    ['a'.repeat(64), null],
    ['a'.repeat(200), null],
    ['pässwörd-🔐-test', null],
  ];

  for (const [text, knownHex] of vectors) {
    const bytes = encoder.encode(text);
    const pureHex = content.bytesToHex(content.sha256Pure(bytes));
    const subtleHex = content.bytesToHex(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)));
    assert.equal(pureHex, subtleHex, `pure-JS SHA-256 mismatch for length ${bytes.length}`);
    if (knownHex) assert.equal(pureHex, knownHex);

    // sha256Hex with subtle absent (LAN http://) must match WebCrypto output.
    const fallbackHex = await content.sha256Hex(bytes, { getRandomValues: crypto.getRandomValues.bind(crypto), subtle: undefined });
    assert.equal(fallbackHex, subtleHex);

    // sha256Hex when subtle.digest throws must also fall back cleanly.
    const throwingHex = await content.sha256Hex(bytes, {
      subtle: { digest: async () => { throw new Error('blocked'); } },
    });
    assert.equal(throwingHex, subtleHex);
  }
});

test('offered store retains only salted SHA-256 digests, supports LAN http:// fallback, and enforces FIFO 64-entry cap', async () => {
  const secret = 'SuperSecretPassword!42';
  const user = 'alice@example.com';

  // LAN http:// origin: crypto.getRandomValues exists, crypto.subtle is undefined.
  const lanCrypto = { getRandomValues: crypto.getRandomValues.bind(crypto), subtle: undefined };
  const storeA = content.createOfferedStore({ cryptoObj: lanCrypto });
  const storeB = content.createOfferedStore({ cryptoObj: crypto });

  assert.equal(await storeA.claim(user, secret), true);
  assert.equal(await storeA.claim(user, secret), false);
  assert.equal(storeA.size, 1);

  // Zero plaintext password or username retention in the set; entries are 64-hex-char digests.
  const [digestA] = [...storeA.entries];
  assert.match(digestA, /^[0-9a-f]{64}$/);
  assert.ok(!digestA.includes(secret));
  assert.ok(!digestA.includes(user));

  // Different tab salt produces a different digest for the exact same credentials.
  assert.equal(await storeB.claim(user, secret), true);
  const [digestB] = [...storeB.entries];
  assert.notEqual(digestA, digestB);

  // FIFO cap at 64 entries.
  const capped = content.createOfferedStore({ cryptoObj: lanCrypto });
  assert.equal(content.MAX_OFFERED, 64);
  for (let i = 0; i < 64; i++) {
    assert.equal(await capped.claim(`user${i}`, `pass${i}`), true);
  }
  assert.equal(capped.size, 64);
  // Adding the 65th entry evicts the 0th entry (FIFO), keeping size at 64.
  assert.equal(await capped.claim('user64', 'pass64'), true);
  assert.equal(capped.size, 64);
  // Entry 1 is still present; entry 0 was evicted and can be claimed again.
  assert.equal(await capped.claim('user1', 'pass1'), false);
  assert.equal(await capped.claim('user0', 'pass0'), true);
  assert.equal(capped.size, 64);
  // Claiming entry 0 again evicted entry 1.
  assert.equal(await capped.claim('user1', 'pass1'), true);

  // maxEntries <= 0 clamps to 1 instead of looping infinitely.
  const minCap = content.createOfferedStore({ maxEntries: 0, cryptoObj: lanCrypto });
  assert.equal(await minCap.claim('u1', 'p1'), true);
  assert.equal(await minCap.claim('u2', 'p2'), true);
  assert.equal(minCap.size, 1);
});

test('offered store prevents duplicate save prompts on concurrent Enter + submit race', async () => {
  // Artificially delay crypto.subtle.digest so both calls suspend before checking membership.
  const delayedCrypto = {
    getRandomValues: crypto.getRandomValues.bind(crypto),
    subtle: {
      digest: async (alg, data) => {
        await new Promise((r) => setTimeout(r, 15));
        return crypto.subtle.digest(alg, data);
      },
    },
  };
  const store = content.createOfferedStore({ cryptoObj: delayedCrypto });
  const results = await Promise.all([
    store.claim('alice@example.com', 'hunter2-secret'),
    store.claim('alice@example.com', 'hunter2-secret'),
    store.claim('alice@example.com', 'hunter2-secret'),
  ]);
  assert.equal(results.filter(Boolean).length, 1);
  assert.equal(store.size, 1);
});

test('content.js parses cleanly as a classic browser content script without ES module syntax', () => {
  const source = fs.readFileSync(new URL('../content.js', import.meta.url), 'utf8');
  assert.doesNotThrow(() => new vm.Script(source, { filename: 'content.js' }));
});
