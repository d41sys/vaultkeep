// Options page for managing local per-site autofill rules and offline JSON import/export.
// Builds DOM nodes with document.createElement and textContent only.

import {
  MAX_IGNORE_SELECTORS, MAX_IMPORT_BYTES, MAX_RULES, MAX_SELECTOR_LENGTH, normalizeHost,
} from './lib/site-rules.js';

const ERROR_MESSAGES = {
  'invalid-host': 'Enter a valid hostname such as example.com (no scheme, path, port, or wildcard).',
  'invalid-selector': `CSS selectors must be valid, balanced, and at most ${MAX_SELECTOR_LENGTH} characters (max ${MAX_IGNORE_SELECTORS} ignore selectors).`,
  'invalid-rule': 'The rule configuration is invalid.',
  'too-many-rules': `You can store at most ${MAX_RULES} site rules.`,
  'import-too-large': `Import file exceeds the ${Math.round(MAX_IMPORT_BYTES / 1024)} KiB limit.`,
  'invalid-import': 'Import file is not a valid VaultKeep site rules JSON backup.',
};

const $ = (id) => document.getElementById(id);

let currentRules = {};
let editingHost = null;

async function ask(message) {
  const response = await chrome.runtime.sendMessage(message);
  if (!response?.ok) throw new Error(response?.error ?? 'internal-error');
  return response.result;
}

function showBanner(text, isError = false) {
  const banner = $('banner');
  banner.textContent = text;
  banner.classList.toggle('is-error', isError);
  banner.hidden = false;
}

function showError(code) {
  showBanner(ERROR_MESSAGES[code] ?? `Action failed (${code}).`, true);
}

function clearForm() {
  editingHost = null;
  $('host-input').value = '';
  $('host-input').disabled = false;
  $('paused-input').checked = false;
  $('disable-save-input').checked = false;
  $('username-selector').value = '';
  $('password-selector').value = '';
  $('otp-selector').value = '';
  $('ignore-selectors').value = '';
  $('save-btn').textContent = 'Save rule';
  $('cancel-btn').hidden = true;
}

function populateForm(host, rule) {
  editingHost = host;
  $('host-input').value = host;
  $('host-input').disabled = true;
  $('paused-input').checked = rule.paused === true;
  $('disable-save-input').checked = rule.disableSavePrompt === true;
  $('username-selector').value = rule.usernameSelector ?? '';
  $('password-selector').value = rule.passwordSelector ?? '';
  $('otp-selector').value = rule.otpSelector ?? '';
  $('ignore-selectors').value = Array.isArray(rule.ignoreSelectors) ? rule.ignoreSelectors.join('\n') : '';
  $('save-btn').textContent = 'Update rule';
  $('cancel-btn').hidden = false;
  $('paused-input').focus();
}

function makeBadge(label, paused = false) {
  const span = document.createElement('span');
  span.className = paused ? 'badge is-paused' : 'badge';
  span.textContent = label;
  return span;
}

function makeButton(label, onClick, className = '') {
  const btn = document.createElement('button');
  btn.type = 'button';
  if (className) btn.className = className;
  btn.textContent = label;
  btn.addEventListener('click', () => onClick().catch((err) => showError(err.message)));
  return btn;
}

function renderRules() {
  const hosts = Object.keys(currentRules).sort();
  $('rule-count').textContent = `${hosts.length} / ${MAX_RULES} rules`;

  const query = $('filter-input').value.trim().toLowerCase();
  const visibleHosts = query ? hosts.filter((h) => h.includes(query)) : hosts;

  const list = $('rules-list');
  const empty = $('empty-state');
  if (!visibleHosts.length) {
    list.replaceChildren();
    empty.textContent = hosts.length ? 'No saved rules match your filter.' : 'No site rules configured yet.';
    empty.hidden = false;
    return;
  }
  empty.hidden = true;

  const rows = visibleHosts.map((host) => {
    const rule = currentRules[host];
    const li = document.createElement('li');
    li.className = 'rule-row';

    const main = document.createElement('div');
    main.className = 'rule-main';

    const hostEl = document.createElement('div');
    hostEl.className = 'rule-host';
    hostEl.textContent = host;
    main.append(hostEl);

    const badges = document.createElement('div');
    badges.className = 'badges';
    if (rule.paused === true) badges.append(makeBadge('Paused', true));
    if (rule.paused === false) badges.append(makeBadge('Explicitly active'));
    if (rule.disableSavePrompt) badges.append(makeBadge('No save prompts'));
    const selectorParts = [];
    if (rule.usernameSelector) selectorParts.push(`user: ${rule.usernameSelector}`);
    if (rule.passwordSelector) selectorParts.push(`pass: ${rule.passwordSelector}`);
    if (rule.otpSelector) selectorParts.push(`otp: ${rule.otpSelector}`);
    if (rule.ignoreSelectors?.length) selectorParts.push(`ignore: ${rule.ignoreSelectors.join(', ')}`);
    if (selectorParts.length) badges.append(makeBadge('Custom selectors'));
    if (badges.childElementCount) main.append(badges);

    if (selectorParts.length) {
      const summary = document.createElement('div');
      summary.className = 'selector-summary';
      summary.textContent = selectorParts.join(' · ');
      main.append(summary);
    }

    const actions = document.createElement('div');
    actions.className = 'rule-actions';
    actions.append(
      makeButton(rule.paused === true ? 'Resume' : 'Pause', async () => {
        const res = await ask({ type: 'site-rule-toggle-pause', host });
        currentRules = res.rules;
        if (editingHost === host) clearForm();
        renderRules();
        showBanner(res.rule.paused ? `Paused inline autofill on ${host}.` : `Resumed inline autofill on ${host}.`);
      }),
      makeButton('Edit', async () => {
        populateForm(host, rule);
      }),
      makeButton('Delete', async () => {
        const res = await ask({ type: 'site-rules-delete', host });
        currentRules = res.rules;
        if (editingHost === host) clearForm();
        renderRules();
        showBanner(`Removed rule for ${host}.`);
      }, 'danger'),
    );

    li.append(main, actions);
    return li;
  });

  list.replaceChildren(...rows);
}

async function refresh() {
  try {
    const res = await ask({ type: 'site-rules-list' });
    currentRules = res.rules ?? {};
    renderRules();
  } catch (err) {
    showError(err.message);
  }
}

$('rule-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const rawHost = (editingHost ?? $('host-input').value).trim();
  const host = normalizeHost(rawHost);
  if (!host) return showError('invalid-host');

  const ignoreLines = $('ignore-selectors').value
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);

  const rule = {
    paused: $('paused-input').checked,
    disableSavePrompt: $('disable-save-input').checked,
    usernameSelector: $('username-selector').value.trim(),
    passwordSelector: $('password-selector').value.trim(),
    otpSelector: $('otp-selector').value.trim(),
    ignoreSelectors: ignoreLines,
  };

  try {
    const res = await ask({ type: 'site-rules-save', host, rule });
    currentRules = res.rules;
    clearForm();
    renderRules();
    showBanner(res.rule ? `Saved rule for ${res.host}.` : `Cleared empty rule for ${res.host}.`);
  } catch (err) {
    showError(err.message);
  }
});

$('cancel-btn').addEventListener('click', clearForm);
$('filter-input').addEventListener('input', renderRules);

$('export-btn').addEventListener('click', async () => {
  try {
    const { json } = await ask({ type: 'site-rules-export' });
    const blob = new Blob([json], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = 'vaultkeep-site-rules.json';
    a.click();
    URL.revokeObjectURL(url);
    showBanner('Exported site rules JSON.');
  } catch (err) {
    showError(err.message);
  }
});

$('import-btn').addEventListener('click', () => {
  $('import-file').value = '';
  $('import-file').click();
});

$('import-file').addEventListener('change', async (event) => {
  const file = event.target.files?.[0];
  if (!file) return;
  if (file.size > MAX_IMPORT_BYTES) {
    showError('import-too-large');
    return;
  }
  try {
    const json = await file.text();
    const res = await ask({ type: 'site-rules-import', json });
    currentRules = res.rules;
    clearForm();
    renderRules();
    showBanner(`Imported ${res.count} site rule${res.count === 1 ? '' : 's'}.`);
  } catch (err) {
    showError(err.message);
  }
});

refresh();
