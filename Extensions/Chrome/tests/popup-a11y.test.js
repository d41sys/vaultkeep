import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const chromeDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const html = fs.readFileSync(path.join(chromeDir, 'popup.html'), 'utf8');
const css = fs.readFileSync(path.join(chromeDir, 'popup.css'), 'utf8');

function stripCssComments(source) {
  return source.replace(/\/\*[\s\S]*?\*\//g, '');
}

/**
 * Parses top-level CSS blocks in source order, extracting every `:root` token
 * block along with its enclosing `@media` condition (or `null` for base `:root`).
 */
function parseRootTokenBlocks(source) {
  const clean = stripCssComments(source);
  const blocks = [];
  let i = 0;

  function findMatchingBrace(text, openIndex) {
    let depth = 0;
    for (let pos = openIndex; pos < text.length; pos += 1) {
      if (text[pos] === '{') depth += 1;
      else if (text[pos] === '}') {
        depth -= 1;
        if (depth === 0) return pos;
      }
    }
    throw new Error(`Unclosed brace starting at index ${openIndex}`);
  }

  function parseCustomProperties(body) {
    const tokens = {};
    for (const match of body.matchAll(/(--[a-z0-9-]+)\s*:\s*([^;]+);/gi)) {
      tokens[match[1]] = match[2].trim();
    }
    return tokens;
  }

  while (i < clean.length) {
    const open = clean.indexOf('{', i);
    if (open === -1) break;
    const prelude = clean.slice(i, open).trim();
    const close = findMatchingBrace(clean, open);
    const body = clean.slice(open + 1, close);

    if (prelude.startsWith('@media')) {
      const condition = prelude.slice('@media'.length).trim().replace(/\s+/g, ' ');
      // Look for nested :root blocks inside this @media block.
      let j = 0;
      while (j < body.length) {
        const innerOpen = body.indexOf('{', j);
        if (innerOpen === -1) break;
        const innerPrelude = body.slice(j, innerOpen).trim();
        const innerClose = findMatchingBrace(body, innerOpen);
        const innerBody = body.slice(innerOpen + 1, innerClose);
        if (innerPrelude === ':root') {
          blocks.push({
            media: condition,
            tokens: parseCustomProperties(innerBody),
            start: open + 1 + j,
            end: open + 1 + innerClose + 1,
          });
        }
        j = innerClose + 1;
      }
    } else if (prelude === ':root') {
      blocks.push({
        media: null,
        tokens: parseCustomProperties(body),
        start: i,
        end: close + 1,
      });
    }

    i = close + 1;
  }

  return blocks;
}

function mediaMatches(condition, { dark, moreContrast }) {
  if (condition === null) return true;
  const parts = condition.split(/\s+and\s+/i).map((p) => p.trim());
  for (const part of parts) {
    if (part === '(prefers-color-scheme: dark)') {
      if (!dark) return false;
    } else if (part === '(prefers-color-scheme: light)') {
      if (dark) return false;
    } else if (part === '(prefers-contrast: more)') {
      if (!moreContrast) return false;
    } else {
      return false;
    }
  }
  return true;
}

function resolveThemeTokens(blocks, mode) {
  const resolved = {};
  for (const block of blocks) {
    if (mediaMatches(block.media, mode)) {
      Object.assign(resolved, block.tokens);
    }
  }
  return resolved;
}

function parseHexColor(hex) {
  const match = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(hex);
  assert.ok(match, `Expected 3- or 6-digit hex color, got "${hex}"`);
  const digits = match[1].length === 3
    ? match[1].split('').map((c) => c + c).join('')
    : match[1];
  return [
    Number.parseInt(digits.slice(0, 2), 16),
    Number.parseInt(digits.slice(2, 4), 16),
    Number.parseInt(digits.slice(4, 6), 16),
  ];
}

// Official WCAG 2.1 sRGB linearization threshold (0.04045).
function linearizeChannel(channel8) {
  const srgb = channel8 / 255;
  return srgb <= 0.04045 ? srgb / 12.92 : ((srgb + 0.055) / 1.055) ** 2.4;
}

function relativeLuminance(hex) {
  const [r, g, b] = parseHexColor(hex);
  return 0.2126 * linearizeChannel(r) + 0.7152 * linearizeChannel(g) + 0.0722 * linearizeChannel(b);
}

function contrastRatio(hexA, hexB) {
  const l1 = relativeLuminance(hexA);
  const l2 = relativeLuminance(hexB);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

function extractTagAttributes(source, id) {
  const pattern = new RegExp(`<([a-z0-9-]+)\\b([^>]*\\bid=["']${id}["'][^>]*)>`, 'i');
  const match = pattern.exec(source);
  assert.ok(match, `Expected element with id="${id}"`);
  return { tag: match[1].toLowerCase(), attrs: match[2] };
}

test('popup.html preserves landmarks, heading hierarchy, all 7 DOM IDs, and ARIA hooks', () => {
  // Heading inside header, replacing <strong>VaultKeep</strong>.
  const headerMatch = /<header\b[^>]*>([\s\S]*?)<\/header>/i.exec(html);
  assert.ok(headerMatch, 'Expected <header> landmark');
  assert.match(headerMatch[1], /<h1>VaultKeep<\/h1>/);
  assert.doesNotMatch(headerMatch[1], /<strong>VaultKeep<\/strong>/i);

  // <main> landmark wraps live-region/#message, #connect, #search, and #logins.
  const mainMatch = /<main\b[^>]*>([\s\S]*?)<\/main>/i.exec(html);
  assert.ok(mainMatch, 'Expected <main> landmark');
  const mainBody = mainMatch[1];

  // Unhidden live-region wrapper around #message holds live-region attributes ONLY on the wrapper.
  const liveRegionMatch = /<div\b([^>]*\bclass=["'][^"']*\blive-region\b[^"']*["'][^>]*)>([\s\S]*?)<\/div>/i.exec(mainBody);
  assert.ok(liveRegionMatch, 'Expected unhidden <div class="live-region"> inside <main>');
  const [, wrapperAttrs, wrapperBody] = liveRegionMatch;
  assert.doesNotMatch(wrapperAttrs, /\bhidden\b/i, 'Live-region wrapper must not be hidden');
  assert.match(wrapperAttrs, /\brole="status"/);
  assert.match(wrapperAttrs, /\baria-live="polite"/);
  assert.match(wrapperAttrs, /\baria-atomic="true"/);

  const messageEl = extractTagAttributes(wrapperBody, 'message');
  assert.equal(messageEl.tag, 'p');
  assert.match(messageEl.attrs, /\bhidden\b/);
  assert.doesNotMatch(messageEl.attrs, /\brole=/i, '#message must not duplicate role attribute');
  assert.doesNotMatch(messageEl.attrs, /\baria-live=/i, '#message must not duplicate aria-live attribute');
  assert.doesNotMatch(messageEl.attrs, /\baria-atomic=/i, '#message must not duplicate aria-atomic attribute');

  // Remaining IDs inside <main>.
  for (const id of ['connect', 'search', 'logins']) {
    extractTagAttributes(mainBody, id);
  }

  // All 7 DOM IDs expected by popup.js exist in popup.html.
  for (const id of ['site', 'message', 'connect', 'search', 'logins', 'generate', 'toast']) {
    extractTagAttributes(html, id);
  }

  // Accessible labels on #search and #logins.
  const searchEl = extractTagAttributes(html, 'search');
  assert.match(searchEl.attrs, /\baria-label="Search logins for this site"/);
  const loginsEl = extractTagAttributes(html, 'logins');
  assert.match(loginsEl.attrs, /\baria-label="Saved logins for this site"/);

  // Explicit type="button" on static buttons (#connect and #generate).
  const buttonMatches = [...html.matchAll(/<button\b([^>]*)>/gi)];
  assert.equal(buttonMatches.length, 2, 'Expected exactly 2 static <button> elements');
  for (const [, attrs] of buttonMatches) {
    assert.match(attrs, /\btype="button"/, 'Every static <button> must declare type="button"');
  }

  // #toast live region attributes.
  const toastEl = extractTagAttributes(html, 'toast');
  assert.match(toastEl.attrs, /\brole="status"/);
  assert.match(toastEl.attrs, /\baria-live="polite"/);
  assert.match(toastEl.attrs, /\baria-atomic="true"/);
});

test('popup.html satisfies MV3 CSP (zero inline scripts, inline styles, or event handlers)', () => {
  for (const match of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
    const [, attrs, body] = match;
    assert.match(attrs, /\bsrc=["'][^"']+["']/i, 'Script tag must reference an external src');
    assert.equal(body.trim(), '', 'Script tag must not contain inline code');
  }
  assert.doesNotMatch(html, /\bstyle\s*=/i, 'Inline style attributes are forbidden');
  assert.doesNotMatch(html, /\bon[a-z]+\s*=/i, 'Inline on* event handlers are forbidden');
});

test('popup.css defines hex colors only inside :root token blocks and includes all a11y rules', () => {
  const clean = stripCssComments(css);
  const rootBlocks = parseRootTokenBlocks(css);
  assert.equal(rootBlocks.length, 4, 'Expected exactly 4 :root token blocks (light, dark, hc-light, hc-dark)');

  // Verify cascade order: dark and prefers-contrast: more must precede the combined dark+hc block.
  assert.equal(rootBlocks[0].media, null);
  assert.equal(rootBlocks[1].media, '(prefers-color-scheme: dark)');
  assert.equal(rootBlocks[2].media, '(prefers-contrast: more)');
  assert.equal(rootBlocks[3].media, '(prefers-color-scheme: dark) and (prefers-contrast: more)');

  // Strip every :root { ... } block and verify zero raw #hex literals remain anywhere in popup.css.
  let outsideRoot = '';
  let cursor = 0;
  for (const block of rootBlocks) {
    outsideRoot += clean.slice(cursor, block.start);
    cursor = block.end;
  }
  outsideRoot += clean.slice(cursor);
  const strayHex = outsideRoot.match(/#[0-9a-f]{3,8}\b/gi) ?? [];
  assert.deepEqual(strayHex, [], `Found raw hex color(s) outside :root blocks: ${strayHex.join(', ')}`);

  // Required accessibility & layout CSS rules.
  assert.match(clean, /\bbody\s*\{[^}]*\bbackground\s*:\s*var\(--bg\)[^}]*\bcolor\s*:\s*var\(--fg\)/);
  assert.match(clean, /\bh1\s*\{[^}]*\bmargin\s*:\s*0\b/);
  assert.match(clean, /#search\s*\{[^}]*\bbackground\s*:\s*var\(--bg\)[^}]*\bcolor\s*:\s*var\(--fg\)/);
  assert.match(clean, /#search\s*\{[^}]*\bborder\s*:\s*1px solid var\(--control-border\)/);
  assert.match(clean, /#search::placeholder\s*\{[^}]*\bcolor\s*:\s*var\(--muted\)[^}]*\bopacity\s*:\s*1\b/);
  assert.match(clean, /\bbutton\s*\{[^}]*\bmin-height\s*:\s*28px\b/);
  assert.match(clean, /\bbutton\s*\{[^}]*\bborder\s*:\s*1px solid var\(--control-border\)/);
  assert.match(clean, /\bbutton:hover:not\(:disabled\)\s*\{/);
  assert.match(clean, /\bbutton\.primary\s*\{[^}]*\bcolor\s*:\s*var\(--accent-fg\)/);
  assert.match(clean, /\bbutton\.primary:hover:not\(:disabled\)\s*\{/);
  assert.match(clean, /\bbutton:disabled\s*\{/);
  assert.match(clean, /\bbutton:focus-visible[\s\S]*?#search:focus-visible\s*\{[^}]*\boutline\s*:\s*2px solid var\(--focus\)/);
  assert.match(clean, /\.title\s*\{/);
  assert.match(clean, /\.user\s*\{/);
  assert.match(clean, /\.actions\s*\{/);
  assert.match(clean, /\.code\s*\{[^}]*\bfont-variant-numeric\s*:\s*tabular-nums\b/);
  assert.match(clean, /@media\s*\(prefers-reduced-motion:\s*reduce\)\s*\{/);
});

test('popup.css meets WCAG 2.1 contrast thresholds across all 4 theme modes in cascade order', () => {
  const rootBlocks = parseRootTokenBlocks(css);
  const modes = [
    {
      name: 'Light',
      query: { dark: false, moreContrast: false },
      highContrast: false,
    },
    {
      name: 'Dark',
      query: { dark: true, moreContrast: false },
      highContrast: false,
    },
    {
      name: 'High-Contrast Light',
      query: { dark: false, moreContrast: true },
      highContrast: true,
    },
    {
      name: 'High-Contrast Dark',
      query: { dark: true, moreContrast: true },
      highContrast: true,
    },
  ];

  const requiredTokens = [
    '--bg',
    '--fg',
    '--surface',
    '--muted',
    '--accent',
    '--accent-hover',
    '--accent-fg',
    '--line',
    '--control-border',
    '--focus',
  ];

  for (const mode of modes) {
    const t = resolveThemeTokens(rootBlocks, mode.query);
    for (const token of requiredTokens) {
      assert.ok(t[token], `${mode.name}: missing resolved token ${token}`);
    }

    const check = (pairLabel, a, b, minRatio) => {
      const ratio = contrastRatio(t[a], t[b]);
      assert.ok(
        ratio >= minRatio,
        `${mode.name} ${pairLabel} (${a}=${t[a]} vs ${b}=${t[b]}): ${ratio.toFixed(2)}:1 < ${minRatio}:1`,
      );
    };

    if (!mode.highContrast) {
      check('--fg vs --bg', '--fg', '--bg', 7.0);
      check('--fg vs --surface', '--fg', '--surface', 7.0);
      check('--muted vs --bg', '--muted', '--bg', 4.5);
      check('--accent-fg vs --accent', '--accent-fg', '--accent', 4.5);
      check('--accent-fg vs --accent-hover', '--accent-fg', '--accent-hover', 4.5);
      check('--control-border vs --bg', '--control-border', '--bg', 3.0);
      check('--focus vs --bg', '--focus', '--bg', 3.0);
    } else {
      check('--fg vs --bg', '--fg', '--bg', 12.0);
      check('--fg vs --surface', '--fg', '--surface', 7.0);
      check('--muted vs --bg', '--muted', '--bg', 7.0);
      check('--accent-fg vs --accent', '--accent-fg', '--accent', 7.0);
      check('--accent-fg vs --accent-hover', '--accent-fg', '--accent-hover', 7.0);
      check('--control-border vs --bg', '--control-border', '--bg', 4.5);
      check('--focus vs --bg', '--focus', '--bg', 3.0);
      check('--line vs --bg', '--line', '--bg', 3.0);
    }
  }
});
