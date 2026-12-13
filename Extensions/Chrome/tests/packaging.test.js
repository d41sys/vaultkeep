import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const EXT_DIR = path.resolve(__dirname, '..');
const EXPECTED_CHROME_ID = 'jnpmkdcgfenmdidiklfjlnjbaleolopf';
const EXPECTED_FIREFOX_ID = 'vaultkeep@vaultkeep.dev';
const EXPECTED_PERMISSIONS = ['nativeMessaging', 'activeTab', 'storage', 'scripting'];

function readJSON(relPath) {
  return JSON.parse(fs.readFileSync(path.join(EXT_DIR, relPath), 'utf8'));
}

function deriveChromiumExtensionID(base64PublicKey) {
  const der = Buffer.from(base64PublicKey, 'base64');
  const digest = crypto.createHash('sha256').update(der).digest();
  let id = '';
  for (let i = 0; i < 16; i++) {
    const byte = digest[i];
    id += String.fromCharCode(97 + ((byte >> 4) & 0x0f));
    id += String.fromCharCode(97 + (byte & 0x0f));
  }
  return id;
}

test('manifest.json and manifest.firefox.json maintain strict MV3 parity and minimal permissions', () => {
  const chrome = readJSON('manifest.json');
  const firefox = readJSON('manifest.firefox.json');

  assert.equal(chrome.manifest_version, 3);
  assert.equal(firefox.manifest_version, 3);
  assert.equal(firefox.name, chrome.name);
  assert.equal(firefox.version, chrome.version);
  assert.equal(firefox.description, chrome.description);

  assert.deepEqual(chrome.permissions, EXPECTED_PERMISSIONS);
  assert.deepEqual(firefox.permissions, EXPECTED_PERMISSIONS);
  assert.deepEqual(firefox.action, chrome.action);
  assert.deepEqual(firefox.content_scripts, chrome.content_scripts);

  // Chromium-only keys must not leak into Firefox manifest.
  assert.equal('key' in firefox, false);
  assert.equal('minimum_chrome_version' in firefox, false);
  assert.equal('icons' in chrome, false);
  assert.equal('icons' in firefox, false);

  // Background configuration differences between Chromium service_worker and Firefox scripts.
  assert.deepEqual(chrome.background, { service_worker: 'background.js', type: 'module' });
  assert.deepEqual(firefox.background, { scripts: ['background.js'], type: 'module' });

  // Firefox gecko identity and strict CSP.
  assert.deepEqual(firefox.browser_specific_settings, {
    gecko: { id: EXPECTED_FIREFOX_ID, strict_min_version: '121.0' },
  });
  assert.deepEqual(firefox.content_security_policy, {
    extension_pages: "script-src 'self'; object-src 'none'",
  });

  // Neither manifest may relax MV3 CSP with unsafe directives.
  for (const m of [chrome, firefox]) {
    const csp = m.content_security_policy?.extension_pages ?? '';
    assert.doesNotMatch(csp, /unsafe-inline|unsafe-eval|http:|\*/i);
  }
});

test('manifest.json public key dynamically derives the expected Chromium extension ID via SHA-256', () => {
  const chrome = readJSON('manifest.json');
  assert.equal(typeof chrome.key, 'string');
  assert.ok(chrome.key.length > 0);
  assert.equal(deriveChromiumExtensionID(chrome.key), EXPECTED_CHROME_ID);
});

test('all scripts and assets referenced by manifests and popup.html exist on disk', () => {
  const chrome = readJSON('manifest.json');
  const firefox = readJSON('manifest.firefox.json');

  const files = new Set([
    chrome.background.service_worker,
    ...firefox.background.scripts,
    chrome.action.default_popup,
    firefox.action.default_popup,
    ...chrome.content_scripts.flatMap((cs) => cs.js),
    ...firefox.content_scripts.flatMap((cs) => cs.js),
  ]);

  const popupHTML = fs.readFileSync(path.join(EXT_DIR, chrome.action.default_popup), 'utf8');
  for (const m of popupHTML.matchAll(/\b(?:src|href)=["']([^"']+)["']/gi)) {
    files.add(m[1]);
  }

  for (const rel of files) {
    assert.ok(!rel.startsWith('/') && !rel.includes('..'), `relative asset path expected: ${rel}`);
    const full = path.join(EXT_DIR, rel);
    assert.ok(fs.existsSync(full), `referenced file missing: ${rel}`);
  }
});

test('popup.html contains zero inline scripts, inline styles, or inline event handlers', () => {
  const html = fs.readFileSync(path.join(EXT_DIR, 'popup.html'), 'utf8');

  // Every <script> must load via external src and have an empty body.
  for (const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
    assert.match(m[1], /\bsrc=["'][^"']+["']/i, 'script tag must reference an external src');
    assert.equal(m[2].trim(), '', 'script tag must not have inline code');
  }

  assert.doesNotMatch(html, /<style\b/i, 'no inline <style> tags');
  assert.doesNotMatch(html, /\sstyle\s*=/i, 'no inline style attributes');
  assert.doesNotMatch(html, /\son[a-z]+\s*=/i, 'no inline event handlers');
  assert.doesNotMatch(html, /javascript:/i, 'no javascript: URLs');
});

test('detectBrowserBrand imports cleanly without global chrome and classifies browser UAs in precedence order', async () => {
  const savedChrome = globalThis.chrome;
  delete globalThis.chrome;
  let detectBrowserBrand;
  try {
    ({ detectBrowserBrand } = await import('../background.js?packaging-check=1'));
  } finally {
    if (savedChrome !== undefined) globalThis.chrome = savedChrome;
  }

  assert.equal(typeof detectBrowserBrand, 'function');

  // 1. userAgentData takes precedence when a real brand is present (skipping grease and Chromium).
  assert.equal(
    detectBrowserBrand({
      userAgentData: { brands: [{ brand: 'Chromium', version: '125' }, { brand: 'Not.A/Brand', version: '24' }, { brand: 'Google Chrome', version: '125' }] },
      userAgent: 'Mozilla/5.0 Chrome/125.0.0.0',
    }),
    'Google Chrome',
  );
  assert.equal(
    detectBrowserBrand({
      userAgentData: { brands: [{ brand: 'Microsoft Edge', version: '125' }, { brand: 'Chromium', version: '125' }] },
      userAgent: 'Mozilla/5.0 Chrome/125.0.0.0 Edg/125.0.0.0',
    }),
    'Microsoft Edge',
  );
  // Chromium-only userAgentData falls through to UA parsing (e.g. Vivaldi).
  assert.equal(
    detectBrowserBrand({
      userAgentData: { brands: [{ brand: 'Chromium', version: '125' }, { brand: 'Not-A.Brand', version: '99' }] },
      userAgent: 'Mozilla/5.0 AppleWebKit/537.36 Chrome/125.0.0.0 Safari/537.36 Vivaldi/6.7.3329.39',
    }),
    'Vivaldi',
  );

  // 2. UA marker precedence before generic Chrome/: Firefox -> Edg/ -> OPR/ -> Vivaldi/ -> Brave -> Chrome/ -> Chromium.
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:128.0) Gecko/20100101 Firefox/128.0' }),
    'Firefox',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36 Edg/125.0.0.0' }),
    'Edge',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36 OPR/110.0.0.0' }),
    'Opera',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36 Vivaldi/6.8.3381.44' }),
    'Vivaldi',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Chrome/125.0.0.0 Safari/537.36', brave: { isBrave: async () => true } }),
    'Brave',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 Brave/1.67 Chrome/125.0.0.0 Safari/537.36' }),
    'Brave',
  );
  assert.equal(
    detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36' }),
    'Chrome',
  );
  assert.equal(detectBrowserBrand({ userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15' }), 'Chromium');
  assert.equal(detectBrowserBrand({}), 'Chromium');
  assert.equal(detectBrowserBrand(null), 'Chromium');
});
