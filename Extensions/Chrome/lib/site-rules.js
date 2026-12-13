// Local per-site autofill rule model, host matching, validation, and offline JSON import/export.
// Pure ES Module with zero network or DOM dependencies; imported by background.js, options.js, and tests.

export const STORAGE_KEY = 'siteRules';
export const EXPORT_VERSION = 1;
export const MAX_RULES = 200;
export const MAX_SELECTOR_LENGTH = 160;
export const MAX_IGNORE_SELECTORS = 8;
export const MAX_IMPORT_BYTES = 256 * 1024;

const FORBIDDEN_KEYS = new Set(['__proto__', 'constructor', 'prototype']);
const LABEL_PATTERN = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const ALL_DIGITS = /^\d+$/;
const IPV4_PATTERN = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
const DISALLOWED_HOST_CHARS = /[\s\u0000-\u001f\u007f/\\?#:@*[\]]/;
const DISALLOWED_SELECTOR_CHARS = /[\u0000-\u001f\u007f<>{};]/;
const DISALLOWED_SELECTOR_TOKENS = /(?:javascript|vbscript|data)\s*:|expression\s*\(/i;

/** Validation error with a stable code surfaced to extension pages and tests. */
export class SiteRuleError extends Error {
  constructor(code) {
    super(code);
    this.name = 'SiteRuleError';
    this.code = code;
  }
}

/** Creates a null-prototype dictionary immune to prototype pollution. */
export function emptyRuleMap() {
  return Object.create(null);
}

/** Curated built-in defaults (frozen null-prototype map; user rules always take precedence). */
export const BUILTIN_RULES = Object.freeze(emptyRuleMap());

export function isIPv4(host) {
  if (typeof host !== 'string') return false;
  const m = IPV4_PATTERN.exec(host);
  if (!m) return false;
  for (let i = 1; i <= 4; i++) {
    const n = Number(m[i]);
    if (n > 255 || String(n) !== m[i]) return false;
  }
  return true;
}

/**
 * Normalizes and validates a host key (lowercase ASCII / punycode hostname, localhost, or exact IPv4).
 * Rejects schemes, paths, ports, whitespace, wildcards, single-label TLDs, and prototype keys.
 * Returns normalized host string or null when invalid.
 */
export function normalizeHost(raw) {
  if (typeof raw !== 'string' || !raw || raw.length > 253) return null;
  if (DISALLOWED_HOST_CHARS.test(raw)) return null;
  if (FORBIDDEN_KEYS.has(raw.toLowerCase())) return null;
  if (raw.startsWith('.') || raw.endsWith('.') || raw.includes('..')) return null;

  // All-numeric dotted strings must be canonical IPv4 literals (reject partial IPs like 1.2 or wildcards).
  if (/^[0-9.]+$/.test(raw)) {
    return isIPv4(raw) ? raw : null;
  }

  let parsed;
  try {
    parsed = new URL(`http://${raw}/`);
  } catch {
    return null;
  }
  const host = parsed.hostname.toLowerCase();
  if (!host || host.length > 253 || FORBIDDEN_KEYS.has(host)) return null;
  if (isIPv4(host)) return host === raw ? host : null;
  if (host === 'localhost') return 'localhost';

  const labels = host.split('.');
  if (labels.length < 2) return null;
  for (const label of labels) {
    if (!LABEL_PATTERN.test(label)) return null;
  }
  // Reject all-numeric TLDs.
  if (ALL_DIGITS.test(labels[labels.length - 1])) return null;
  return host;
}

/** Extracts a validated host key from an http/https URL string, or null. */
export function hostFromURL(urlString) {
  if (typeof urlString !== 'string') return null;
  try {
    const parsed = new URL(urlString);
    if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') return null;
    return normalizeHost(parsed.hostname);
  } catch {
    return null;
  }
}

/**
 * Returns candidate host keys from most-specific to parent domain, stopping before single-label TLDs.
 * Example: 'a.b.example.com' -> ['a.b.example.com', 'b.example.com', 'example.com'].
 * IPv4 literals and localhost never walk parent domains.
 */
export function hostCandidates(host) {
  const normalized = normalizeHost(host);
  if (!normalized) return [];
  if (normalized === 'localhost' || isIPv4(normalized)) return [normalized];
  const labels = normalized.split('.');
  const out = [];
  for (let i = 0; i <= labels.length - 2; i++) {
    out.push(labels.slice(i).join('.'));
  }
  return out;
}

/** Verifies balanced quotes, brackets, and parentheses in a CSS selector string. */
function hasBalancedDelimiters(selector) {
  const stack = [];
  let quote = '';
  for (let i = 0; i < selector.length; i++) {
    const ch = selector[i];
    if (ch === '\\') {
      i++;
      continue;
    }
    if (quote) {
      if (ch === quote) quote = '';
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (ch === '[' || ch === '(') {
      stack.push(ch === '[' ? ']' : ')');
    } else if (ch === ']' || ch === ')') {
      if (stack.pop() !== ch) return false;
    }
  }
  return !quote && stack.length === 0;
}

/** Validates a CSS selector override string; returns '' when empty, or throws SiteRuleError('invalid-selector'). */
export function validateSelector(value) {
  if (value === undefined || value === null || value === '') return '';
  if (typeof value !== 'string') throw new SiteRuleError('invalid-selector');
  const trimmed = value.trim();
  if (!trimmed) return '';
  if (trimmed.length > MAX_SELECTOR_LENGTH) throw new SiteRuleError('invalid-selector');
  if (DISALLOWED_SELECTOR_CHARS.test(trimmed)) throw new SiteRuleError('invalid-selector');
  if (DISALLOWED_SELECTOR_TOKENS.test(trimmed)) throw new SiteRuleError('invalid-selector');
  if (!hasBalancedDelimiters(trimmed)) throw new SiteRuleError('invalid-selector');
  return trimmed;
}

/**
 * Normalizes a single rule entry.
 * Supports: paused, disableSavePrompt, usernameSelector, passwordSelector, otpSelector (alias totpSelector),
 * and ignoreSelectors (bounded list of CSS selectors).
 */
export function normalizeRule(raw, { preserveExplicitUnpause = false } = {}) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new SiteRuleError('invalid-rule');
  }
  const out = {};

  if (raw.paused !== undefined) {
    if (typeof raw.paused !== 'boolean') throw new SiteRuleError('invalid-rule');
    if (raw.paused === true || (preserveExplicitUnpause && raw.paused === false)) {
      out.paused = raw.paused;
    }
  }

  if (raw.disableSavePrompt !== undefined) {
    if (typeof raw.disableSavePrompt !== 'boolean') throw new SiteRuleError('invalid-rule');
    if (raw.disableSavePrompt === true) out.disableSavePrompt = true;
  }

  const usernameSelector = validateSelector(raw.usernameSelector);
  if (usernameSelector) out.usernameSelector = usernameSelector;

  const passwordSelector = validateSelector(raw.passwordSelector);
  if (passwordSelector) out.passwordSelector = passwordSelector;

  const rawOtp = raw.otpSelector !== undefined && raw.otpSelector !== '' ? raw.otpSelector : raw.totpSelector;
  const otpSelector = validateSelector(rawOtp);
  if (otpSelector) out.otpSelector = otpSelector;

  if (raw.ignoreSelectors !== undefined) {
    if (!Array.isArray(raw.ignoreSelectors)) throw new SiteRuleError('invalid-selector');
    const seen = new Set();
    const cleaned = [];
    for (const entry of raw.ignoreSelectors) {
      const sel = validateSelector(entry);
      if (!sel || seen.has(sel)) continue;
      seen.add(sel);
      cleaned.push(sel);
      if (cleaned.length > MAX_IGNORE_SELECTORS) throw new SiteRuleError('invalid-selector');
    }
    if (cleaned.length) out.ignoreSelectors = cleaned;
  }

  return out;
}

export function isEmptyRule(rule) {
  if (!rule || typeof rule !== 'object') return true;
  return Object.keys(rule).length === 0;
}

/**
 * Sanitizes an arbitrary map into a validated null-prototype rule map.
 * When `strict` is true, invalid hosts/rules or excessive counts throw SiteRuleError.
 * When `strict` is false (e.g. reading persisted storage), invalid entries are skipped safely.
 */
export function sanitizeRuleMap(rawMap, { strict = false } = {}) {
  const result = emptyRuleMap();
  if (rawMap === undefined || rawMap === null) return result;
  if (typeof rawMap !== 'object' || Array.isArray(rawMap)) {
    if (strict) throw new SiteRuleError('invalid-import');
    return result;
  }

  const keys = Object.keys(rawMap);
  let count = 0;
  for (const key of keys) {
    if (!Object.hasOwn(rawMap, key)) continue;
    if (FORBIDDEN_KEYS.has(key) || FORBIDDEN_KEYS.has(key.toLowerCase())) {
      if (strict) throw new SiteRuleError('invalid-host');
      continue;
    }
    const host = normalizeHost(key);
    if (!host) {
      if (strict) throw new SiteRuleError('invalid-host');
      continue;
    }
    let rule;
    try {
      rule = normalizeRule(rawMap[key], { preserveExplicitUnpause: true });
    } catch (err) {
      if (strict) throw err;
      continue;
    }
    if (isEmptyRule(rule)) continue;
    if (!Object.hasOwn(result, host)) {
      count++;
      if (count > MAX_RULES) {
        if (strict) throw new SiteRuleError('too-many-rules');
        break;
      }
    }
    result[host] = rule;
  }
  return result;
}

/** Returns a shallow clone of `userRules` with `host` updated (or removed if the normalized rule is empty). */
export function setRuleInMap(userRules, rawHost, rawRule, builtinRules = BUILTIN_RULES) {
  const host = normalizeHost(rawHost);
  if (!host) throw new SiteRuleError('invalid-host');

  const next = sanitizeRuleMap(userRules);
  // Preserve explicit `paused: false` only when a parent domain rule currently pauses this host.
  const parentPaused = hasPausedParent(host, next, builtinRules);
  const normalized = normalizeRule(rawRule, { preserveExplicitUnpause: parentPaused });

  if (isEmptyRule(normalized)) {
    delete next[host];
    return { host, rule: null, rules: next };
  }

  if (!Object.hasOwn(next, host) && Object.keys(next).length >= MAX_RULES) {
    throw new SiteRuleError('too-many-rules');
  }
  next[host] = normalized;
  return { host, rule: normalized, rules: next };
}

/** Returns a shallow clone of `userRules` without `host`. */
export function deleteRuleFromMap(userRules, rawHost) {
  const host = normalizeHost(rawHost);
  if (!host) throw new SiteRuleError('invalid-host');
  const next = sanitizeRuleMap(userRules);
  const existed = Object.hasOwn(next, host);
  delete next[host];
  return { host, deleted: existed, rules: next };
}

function findBestMatch(candidates, map) {
  if (!map || typeof map !== 'object') return null;
  for (const candidate of candidates) {
    if (FORBIDDEN_KEYS.has(candidate)) continue;
    if (Object.hasOwn(map, candidate) && map[candidate] && typeof map[candidate] === 'object') {
      return { host: candidate, rule: map[candidate] };
    }
  }
  return null;
}

function hasPausedParent(host, userRules, builtinRules) {
  const candidates = hostCandidates(host);
  if (candidates.length <= 1) return false;
  const parentCandidates = candidates.slice(1);
  const userParent = findBestMatch(parentCandidates, userRules);
  const builtinParent = findBestMatch(parentCandidates, builtinRules);
  if (userParent && typeof userParent.rule.paused === 'boolean') return userParent.rule.paused;
  if (builtinParent && typeof builtinParent.rule.paused === 'boolean') return builtinParent.rule.paused;
  return false;
}

/**
 * Resolves the effective rule for a single host (exact match, then parent-domain fallback stopping
 * before single-label TLDs). Returns ONLY the resolved rule for `host`, or null if `host` is invalid.
 */
export function resolveRuleForHost(host, userRules, builtinRules = BUILTIN_RULES) {
  const normalized = normalizeHost(host);
  if (!normalized) return null;

  const candidates = hostCandidates(normalized);
  const userMatch = findBestMatch(candidates, userRules);
  const builtinMatch = findBestMatch(candidates, builtinRules);

  const merged = Object.create(null);
  if (builtinMatch) Object.assign(merged, builtinMatch.rule);
  if (userMatch) Object.assign(merged, userMatch.rule);

  let source = 'none';
  if (userMatch && builtinMatch) source = 'merged';
  else if (userMatch) source = 'user';
  else if (builtinMatch) source = 'builtin';

  const matchedHost = userMatch?.host ?? builtinMatch?.host ?? null;

  return {
    host: normalized,
    matchedHost,
    inherited: matchedHost !== null && matchedHost !== normalized,
    source,
    paused: merged.paused === true,
    disableSavePrompt: merged.disableSavePrompt === true,
    usernameSelector: typeof merged.usernameSelector === 'string' ? merged.usernameSelector : '',
    passwordSelector: typeof merged.passwordSelector === 'string' ? merged.passwordSelector : '',
    otpSelector: typeof merged.otpSelector === 'string' ? merged.otpSelector : '',
    ignoreSelectors: Array.isArray(merged.ignoreSelectors) ? [...merged.ignoreSelectors] : [],
  };
}

/** Converts a null-prototype rule map to a sorted plain object safe for chrome.storage.local / JSON. */
export function serializeRuleMap(userRules) {
  const clean = sanitizeRuleMap(userRules);
  const out = {};
  for (const host of Object.keys(clean).sort()) {
    const r = clean[host];
    const copy = {};
    if (typeof r.paused === 'boolean') copy.paused = r.paused;
    if (r.disableSavePrompt === true) copy.disableSavePrompt = true;
    if (r.usernameSelector) copy.usernameSelector = r.usernameSelector;
    if (r.passwordSelector) copy.passwordSelector = r.passwordSelector;
    if (r.otpSelector) copy.otpSelector = r.otpSelector;
    if (r.ignoreSelectors?.length) copy.ignoreSelectors = [...r.ignoreSelectors];
    if (!isEmptyRule(copy)) out[host] = copy;
  }
  return out;
}

/** Exports user rules as deterministic offline JSON. */
export function exportRulesJSON(userRules) {
  return JSON.stringify({ version: EXPORT_VERSION, rules: serializeRuleMap(userRules) }, null, 2);
}

/** Parses and strictly validates offline JSON rules export (<= 256 KiB, zero code execution). */
export function importRulesJSON(text) {
  if (typeof text !== 'string') throw new SiteRuleError('invalid-import');
  const byteLength = new TextEncoder().encode(text).byteLength;
  if (byteLength > MAX_IMPORT_BYTES) throw new SiteRuleError('import-too-large');

  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new SiteRuleError('invalid-import');
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new SiteRuleError('invalid-import');
  }
  for (const key of Object.keys(parsed)) {
    if (FORBIDDEN_KEYS.has(key)) throw new SiteRuleError('invalid-import');
  }
  if (parsed.version !== EXPORT_VERSION) {
    throw new SiteRuleError('invalid-import');
  }
  if (!parsed.rules || typeof parsed.rules !== 'object' || Array.isArray(parsed.rules)) {
    throw new SiteRuleError('invalid-import');
  }
  return sanitizeRuleMap(parsed.rules, { strict: true });
}
