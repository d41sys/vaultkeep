import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  MAX_IGNORE_SELECTORS, MAX_IMPORT_BYTES, MAX_RULES, MAX_SELECTOR_LENGTH,
  SiteRuleError, deleteRuleFromMap, emptyRuleMap, exportRulesJSON,
  hostCandidates, hostFromURL, importRulesJSON, normalizeHost, normalizeRule,
  resolveRuleForHost, sanitizeRuleMap, setRuleInMap, validateSelector,
} from '../lib/site-rules.js';

test('normalizeHost accepts lowercase ASCII, punycode IDN, localhost, and exact IPv4', () => {
  assert.equal(normalizeHost('Example.COM'), 'example.com');
  assert.equal(normalizeHost('a.b.example.org'), 'a.b.example.org');
  assert.equal(normalizeHost('localhost'), 'localhost');
  assert.equal(normalizeHost('127.0.0.1'), '127.0.0.1');
  assert.equal(normalizeHost('münchen.de'), 'xn--mnchen-3ya.de');
  assert.equal(hostFromURL('https://Login.Example.COM:8443/sign-in?next=/'), 'login.example.com');
  assert.equal(hostFromURL('chrome://extensions'), null);
});

test('normalizeHost rejects single-label TLDs, wildcards, IP wildcards, schemes, paths, whitespace, and prototype keys', () => {
  for (const bad of [
    '', ' ', ' example.com', 'example.com ', 'ex ample.com',
    'com', 'org', 'https://example.com', 'example.com/login', 'example.com:443',
    'example.com?a=1', 'example.com#frag', 'user@example.com',
    '*', '*.com', '*.example.com', '127.0.*.*', '127.0.0.256', '01.2.3.4', '1.2',
    '.example.com', 'example.com.', 'a..b.com', '-bad.example.com', 'bad-.example.com',
    '__proto__', 'constructor', 'prototype', '[::1]',
  ]) {
    assert.equal(normalizeHost(bad), null, `expected ${JSON.stringify(bad)} to be rejected`);
  }
});

test('parent-domain fallback stops before single-label TLDs and never walks IPv4 or localhost', () => {
  assert.deepEqual(hostCandidates('a.b.example.com'), ['a.b.example.com', 'b.example.com', 'example.com']);
  assert.deepEqual(hostCandidates('example.com'), ['example.com']);
  assert.deepEqual(hostCandidates('localhost'), ['localhost']);
  assert.deepEqual(hostCandidates('127.0.0.1'), ['127.0.0.1']);
  assert.deepEqual(hostCandidates('com'), []);

  const userRules = emptyRuleMap();
  userRules['example.com'] = { paused: true, usernameSelector: '#parent-user' };
  userRules['b.example.com'] = { disableSavePrompt: true, usernameSelector: '#sub-user' };

  const deep = resolveRuleForHost('a.b.example.com', userRules);
  assert.equal(deep.matchedHost, 'b.example.com');
  assert.equal(deep.inherited, true);
  assert.equal(deep.paused, false);
  assert.equal(deep.disableSavePrompt, true);
  assert.equal(deep.usernameSelector, '#sub-user');

  const otherSub = resolveRuleForHost('login.example.com', userRules);
  assert.equal(otherSub.matchedHost, 'example.com');
  assert.equal(otherSub.inherited, true);
  assert.equal(otherSub.paused, true);

  const unrelated = resolveRuleForHost('other.com', userRules);
  assert.equal(unrelated.matchedHost, null);
  assert.equal(unrelated.source, 'none');
  assert.equal(unrelated.paused, false);
});

test('user rules override built-in rules and child hosts can explicitly unpause a paused parent domain', () => {
  const builtin = emptyRuleMap();
  builtin['example.org'] = { usernameSelector: '#builtin-u', passwordSelector: '#builtin-p' };

  let userRules = emptyRuleMap();
  ({ rules: userRules } = setRuleInMap(userRules, 'example.org', { paused: true, usernameSelector: '#user-u' }, builtin));

  const merged = resolveRuleForHost('app.example.org', userRules, builtin);
  assert.equal(merged.source, 'merged');
  assert.equal(merged.paused, true);
  assert.equal(merged.usernameSelector, '#user-u');
  assert.equal(merged.passwordSelector, '#builtin-p');

  // Explicitly unpause a single subdomain while parent stays paused.
  ({ rules: userRules } = setRuleInMap(userRules, 'app.example.org', { paused: false }, builtin));
  const resumed = resolveRuleForHost('app.example.org', userRules, builtin);
  assert.equal(resumed.paused, false);
  assert.equal(resumed.matchedHost, 'app.example.org');

  const sibling = resolveRuleForHost('mail.example.org', userRules, builtin);
  assert.equal(sibling.paused, true);
  assert.equal(sibling.matchedHost, 'example.org');

  // Deleting the child rule falls back to parent again.
  ({ rules: userRules } = deleteRuleFromMap(userRules, 'app.example.org'));
  assert.equal(resolveRuleForHost('app.example.org', userRules, builtin).paused, true);
});

test('selector validation enforces bounds, balanced delimiters, and rejects script/control tokens', () => {
  assert.equal(validateSelector('input[name="email"]'), 'input[name="email"]');
  assert.equal(validateSelector(''), '');
  assert.equal(validateSelector('a'.repeat(MAX_SELECTOR_LENGTH)), 'a'.repeat(MAX_SELECTOR_LENGTH));

  for (const bad of [
    'a'.repeat(MAX_SELECTOR_LENGTH + 1),
    'input\x00[name=a]',
    'input\n[name=a]',
    'javascript:alert(1)',
    'input[data-x="data:text/html"]',
    'expression(alert(1))',
    'input[name="unclosed]',
    'input:not(.foo',
    'input { color: red; }',
    '<script>',
  ]) {
    assert.throws(() => validateSelector(bad), (err) => err instanceof SiteRuleError && err.code === 'invalid-selector',
      `expected selector ${JSON.stringify(bad)} to throw invalid-selector`);
  }

  // Alias totpSelector normalizes to otpSelector; ignoreSelectors deduplicates and enforces max count.
  const norm = normalizeRule({
    totpSelector: 'input[name="totp"]',
    ignoreSelectors: ['#a', '#b', '#a'],
  });
  assert.equal(norm.otpSelector, 'input[name="totp"]');
  assert.deepEqual(norm.ignoreSelectors, ['#a', '#b']);

  const tooManyIgnores = Array.from({ length: MAX_IGNORE_SELECTORS + 1 }, (_, i) => `#ig${i}`);
  assert.throws(() => normalizeRule({ ignoreSelectors: tooManyIgnores }),
    (err) => err instanceof SiteRuleError && err.code === 'invalid-selector');
});

test('rule count cap rejects inserting beyond MAX_RULES', () => {
  let rules = emptyRuleMap();
  for (let i = 0; i < MAX_RULES; i++) {
    ({ rules } = setRuleInMap(rules, `site-${i}.example.com`, { paused: true }));
  }
  assert.equal(Object.keys(rules).length, MAX_RULES);
  // Updating an existing rule still works at the cap.
  ({ rules } = setRuleInMap(rules, 'site-0.example.com', { paused: true, disableSavePrompt: true }));
  assert.equal(rules['site-0.example.com'].disableSavePrompt, true);
  // Adding a new host past the cap fails.
  assert.throws(
    () => setRuleInMap(rules, 'overflow.example.com', { paused: true }),
    (err) => err instanceof SiteRuleError && err.code === 'too-many-rules',
  );
});

test('prototype-pollution keys are rejected in sanitizeRuleMap and importRulesJSON', () => {
  const polluted = JSON.parse('{"version":1,"rules":{"__proto__":{"paused":true},"example.com":{"paused":true}}}');
  assert.throws(
    () => sanitizeRuleMap(polluted.rules, { strict: true }),
    (err) => err instanceof SiteRuleError && err.code === 'invalid-host',
  );
  assert.throws(
    () => importRulesJSON('{"version":1,"rules":{"__proto__":{"paused":true}}}'),
    (err) => err instanceof SiteRuleError && err.code === 'invalid-host',
  );
  assert.throws(
    () => importRulesJSON('{"version":1,"rules":{"constructor":{"paused":true}}}'),
    (err) => err instanceof SiteRuleError && err.code === 'invalid-host',
  );
  assert.throws(
    () => importRulesJSON('{"__proto__":{"polluted":true},"version":1,"rules":{}}'),
    (err) => err instanceof SiteRuleError && err.code === 'invalid-import',
  );
  assert.equal(({}).paused, undefined);
  assert.equal(({}).polluted, undefined);
});

test('exportRulesJSON and importRulesJSON round-trip cleanly and enforce 256 KiB cap', () => {
  let rules = emptyRuleMap();
  ({ rules } = setRuleInMap(rules, 'login.example.com', {
    paused: true,
    disableSavePrompt: true,
    usernameSelector: 'input[name="acct"]',
    passwordSelector: 'input[data-kind="pw"]',
    otpSelector: 'input[name="code"]',
    ignoreSelectors: ['input[name="search"]'],
  }));
  ({ rules } = setRuleInMap(rules, 'app.example.org', { disableSavePrompt: true }));

  const exported = exportRulesJSON(rules);
  const imported = importRulesJSON(exported);
  assert.equal(Object.getPrototypeOf(imported), null);
  assert.deepEqual(Object.keys(imported).sort(), ['app.example.org', 'login.example.com']);
  assert.deepEqual(imported['login.example.com'], {
    paused: true,
    disableSavePrompt: true,
    usernameSelector: 'input[name="acct"]',
    passwordSelector: 'input[data-kind="pw"]',
    otpSelector: 'input[name="code"]',
    ignoreSelectors: ['input[name="search"]'],
  });

  // Reject payloads larger than 256 KiB.
  const oversized = `{"version":1,"rules":{"example.com":{"usernameSelector":"${'a'.repeat(MAX_IMPORT_BYTES)}"}}}`;
  assert.throws(
    () => importRulesJSON(oversized),
    (err) => err instanceof SiteRuleError && err.code === 'import-too-large',
  );

  // Reject wrong version or non-JSON.
  assert.throws(() => importRulesJSON('{"version":2,"rules":{}}'), (err) => err.code === 'invalid-import');
  assert.throws(() => importRulesJSON('not json'), (err) => err.code === 'invalid-import');
});
