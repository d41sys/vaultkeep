// Login-form heuristics on plain field descriptors, with no DOM access, so they can be tested under `node --test`.
// Loaded as a classic content script (exposes globalThis.VaultKeepForms) and as a CommonJS module in tests.
//
// A descriptor is { type, name, id, autocomplete, placeholder, ariaLabel, label, maxLength, inputMode, visible }.

(function (root) {
  'use strict';

  const TEXT_TYPES = new Set(['text', 'email', 'tel', 'number', 'password', '']);
  const OTP_HINT = /(^|[^a-z])(otp|totp|2fa|mfa|one.?time|verification.?code|verify.?code|auth(entication|enticator)?.?code|security.?code|login.?code|sms.?code|passcode|token)([^a-z]|$)|^code$/i;
  const NOT_OTP_HINT = /zip|postal|post.?code|phone|mobile|promo|coupon|voucher|gift|captcha|search|country|area.?code/i;
  const USERNAME_HINT = /user|login|e-?mail|account|identifier|signin|sign.?in|nick|member|benutzer|courriel|usuario/i;
  const NOT_USERNAME_HINT = /search|query|captcha|coupon|promo|first.?name|last.?name|address|city|zip|postal/i;
  const NEW_PASSWORD_HINT = /new|confirm|repeat|retype|re-?enter|again|verify|create|choose|neue|nouveau|nuevo|wiederhol/i;
  const CURRENT_PASSWORD_HINT = /current|(^|[^a-z])old|existing|ancien|actuel|aktuell/i;

  function hints(d) {
    return [d.name, d.id, d.placeholder, d.ariaLabel, d.label].filter(Boolean).join(' ');
  }

  function autocomplete(d) {
    return (d.autocomplete || '').toLowerCase().split(/\s+/);
  }

  function isTextLike(d) {
    return TEXT_TYPES.has((d.type || '').toLowerCase());
  }

  /** Higher is more likely a one-time-code field; 4 or more counts. */
  function otpScore(d) {
    if (!isTextLike(d)) return 0;
    const ac = autocomplete(d);
    if (ac.includes('one-time-code')) return 10;
    if (ac.some((t) => t === 'username' || t === 'email' || t === 'current-password' || t === 'new-password')) return 0;
    const text = hints(d);
    if (NOT_OTP_HINT.test(text)) return 0;
    let score = 0;
    if (OTP_HINT.test(text)) score += 3;
    if (d.maxLength >= 4 && d.maxLength <= 8) score += 2;
    if (d.maxLength === 1) score += 1;
    if ((d.inputMode || '').toLowerCase() === 'numeric') score += 1;
    if (['tel', 'number'].includes((d.type || '').toLowerCase())) score += 1;
    return score;
  }

  function isOTPField(d) {
    return otpScore(d) >= 4;
  }

  function isPasswordField(d) {
    if (isOTPField(d)) return false;
    if ((d.type || '').toLowerCase() === 'password') return true;
    // Show-password toggles turn the field into type=text but usually keep the autocomplete token.
    const ac = autocomplete(d);
    return ac.includes('current-password') || ac.includes('new-password');
  }

  function isNewPasswordField(d) {
    const ac = autocomplete(d);
    if (ac.includes('new-password')) return true;
    if (ac.includes('current-password')) return false;
    return NEW_PASSWORD_HINT.test(hints(d));
  }

  /** Higher is more likely the username or email of a login form; 3 or more counts on its own. */
  function usernameScore(d) {
    const type = (d.type || '').toLowerCase();
    if (!['text', 'email', 'tel', ''].includes(type)) return 0;
    const ac = autocomplete(d);
    if (ac.includes('username')) return 6;
    const text = hints(d);
    if (NOT_USERNAME_HINT.test(text) || isOTPField(d)) return 0;
    let score = 1;
    if (ac.includes('email') || type === 'email') score += 3;
    if (USERNAME_HINT.test(text)) score += 3;
    return score;
  }

  function toIndexList(indices, allowed) {
    if (!indices) return [];
    const seen = new Set();
    const out = [];
    for (const i of indices) {
      if (Number.isInteger(i) && allowed.has(i) && !seen.has(i)) {
        seen.add(i);
        out.push(i);
      }
    }
    return out.sort((a, b) => a - b);
  }

  /**
   * Matches optional per-site CSS selector overrides against `root`, intersecting results strictly
   * with `inputs`. Malformed selectors are caught and ignored safely. Pure/DOM-optional so tests
   * can pass a lightweight root stub under `node --test`.
   */
  function matchRuleSelectors(root, inputs, siteRule) {
    const empty = { ignoreIndices: [], usernameIndices: [], passwordIndices: [], otpIndices: [] };
    if (!root || typeof root.querySelectorAll !== 'function' || !Array.isArray(inputs) || !inputs.length) return empty;
    if (!siteRule || typeof siteRule !== 'object') return empty;

    const indexByElement = new Map();
    inputs.forEach((el, i) => { if (!indexByElement.has(el)) indexByElement.set(el, i); });

    function matchOne(selector) {
      if (typeof selector !== 'string' || !selector.trim()) return [];
      let matched;
      try {
        matched = root.querySelectorAll(selector);
      } catch {
        return [];
      }
      if (!matched) return [];
      const seen = new Set();
      for (const el of matched) {
        const idx = indexByElement.get(el);
        if (idx !== undefined) seen.add(idx);
      }
      return [...seen].sort((a, b) => a - b);
    }

    const ignoreSet = new Set();
    if (Array.isArray(siteRule.ignoreSelectors)) {
      for (const sel of siteRule.ignoreSelectors) {
        for (const idx of matchOne(sel)) ignoreSet.add(idx);
      }
    }
    const otpSel = siteRule.otpSelector || siteRule.totpSelector || '';
    return {
      ignoreIndices: [...ignoreSet].sort((a, b) => a - b),
      usernameIndices: matchOne(siteRule.usernameSelector),
      passwordIndices: matchOne(siteRule.passwordSelector),
      otpIndices: matchOne(otpSel),
    };
  }

  /**
   * Classifies the fields of one form (in document order). Hidden fields (and indices listed in
   * `overrides.ignoreIndices`) are ignored. Optional `overrides` may pin username, password, or OTP
   * indices matched by per-site CSS selectors.
   * Returns indices into `fields`: { username: number (-1 if none), passwords: number[], otp: number[] }, plus
   * `newPasswords`, one flag per entry of `passwords`, and `isNewPassword` if any is set.
   * Without a password field, a field that looks like a username on its own counts (username-first sign-in pages).
   * Unlabelled pairs are (new, confirm) and unlabelled triples (current, new, confirm).
   */
  function classify(fields, overrides) {
    const ignored = new Set(overrides?.ignoreIndices ?? []);
    const visible = fields.map((d, i) => ({ d, i })).filter(({ d, i }) => d.visible !== false && !ignored.has(i));
    const visibleSet = new Set(visible.map(({ i }) => i));

    const overrideUsername = toIndexList(overrides?.usernameIndices, visibleSet);
    const overridePasswords = toIndexList(overrides?.passwordIndices, visibleSet);
    const overrideOtp = toIndexList(overrides?.otpIndices, visibleSet);

    const overrideUserSet = new Set(overrideUsername);
    const overridePassSet = new Set(overridePasswords);

    const otp = overrideOtp.length
      ? overrideOtp
      : visible.filter(({ d, i }) => !overrideUserSet.has(i) && !overridePassSet.has(i) && isOTPField(d)).map(({ i }) => i);
    const otpSet = new Set(otp);

    const passwords = overridePasswords.length
      ? overridePasswords
      : visible.filter(({ d, i }) => !overrideUserSet.has(i) && !otpSet.has(i) && isPasswordField(d)).map(({ i }) => i);
    const passwordSet = new Set(passwords);

    let username = -1;
    if (overrideUsername.length) {
      const beforePass = passwords.length ? overrideUsername.filter((i) => i < passwords[0]) : [];
      username = beforePass.length ? beforePass[beforePass.length - 1] : overrideUsername[0];
    } else {
      const limit = passwords.length ? passwords[0] : fields.length;
      let best = passwords.length ? 1 : 3;
      for (const { d, i } of visible) {
        if (i >= limit) break;
        if (passwordSet.has(i) || otpSet.has(i)) continue;
        const score = usernameScore(d);
        // Ties go to the later field: it sits closest to the password.
        if (score >= best) {
          best = score;
          username = i;
        }
      }
    }
    const newPasswords = newPasswordFlags(passwords.map((i) => fields[i]));
    return { username, passwords, otp, newPasswords, isNewPassword: newPasswords.some(Boolean) };
  }

  function isCurrentPasswordField(d) {
    return autocomplete(d).includes('current-password') || CURRENT_PASSWORD_HINT.test(hints(d));
  }

  function newPasswordFlags(passwords) {
    if (passwords.some(isCurrentPasswordField)) return passwords.map((d) => !isCurrentPasswordField(d));
    const hinted = passwords.map(isNewPasswordField);
    // "Password" + "Confirm password" on a sign-up form: both are new.
    if (hinted.some(Boolean)) return passwords.length === 2 ? [true, true] : hinted;
    return passwords.map((_, k) => passwords.length >= 2 && k >= passwords.length - 2);
  }

  /**
   * The password to offer for saving when a form is submitted, from its password fields in order
   * ([{ value, isNew }]); null if there is none. Change-password forms are (current, new, confirm).
   */
  function submittedPassword(fields) {
    const filled = fields.filter((f) => f.value);
    if (!filled.length) return null;
    const marked = filled.find((f) => f.isNew);
    if (marked) return marked.value;
    // (new, confirm) and (current, new[, confirm]) both put the new password second.
    return filled.length >= 2 ? filled[1].value : filled[0].value;
  }

  const api = {
    otpScore, isOTPField, isPasswordField, isNewPasswordField, usernameScore,
    matchRuleSelectors, classify, submittedPassword,
  };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepForms = api;
})(globalThis);
