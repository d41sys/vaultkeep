// Login-form heuristics on plain field descriptors, with no DOM access, so they can be tested under `node --test`.
// Loaded as a classic content script (exposes globalThis.VaultKeepForms) and as a CommonJS module in tests.
//
// A descriptor is { type, name, id, autocomplete, placeholder, ariaLabel, label, maxLength, inputMode, visible, disabled, readOnly }.

(function (root) {
  'use strict';

  const TEXT_TYPES = new Set(['text', 'email', 'tel', 'number', 'password', '']);
  const OTP_HINT = /(^|[^a-z])(otp|totp|2.?fa|mfa|one.?time|verification.?code|verify.?code|auth(entication|enticator)?.?code|security.?code|login.?code|sms.?code|pass.?code|token)([^a-z]|$)|^code$/i;
  const NOT_OTP_HINT = /(^|[^a-z])(cvv|cvc|csc|cvn)([^a-z]|$)|card|credit|debit|expir|zip|postal|post.?code|phone|mobile|promo|coupon|voucher|gift|captcha|search|country|area.?code/i;
  const NON_OTP_AUTOCOMPLETE = new Set([
    'username', 'email', 'current-password', 'new-password',
    'cc-csc', 'cc-number', 'cc-exp', 'cc-exp-month', 'cc-exp-year',
    'postal-code', 'tel', 'tel-national', 'street-address', 'bday-year', 'bday-day',
  ]);
  const USERNAME_HINT = /user|login|e-?mail|account|identifier|signin|sign.?in|nick|member|benutzer|courriel|usuario/i;
  const NOT_USERNAME_HINT = /search|query|captcha|coupon|promo|first.?name|last.?name|address|city|zip|postal/i;
  const NON_USERNAME_AUTOCOMPLETE = new Set([
    'cc-number', 'cc-csc', 'cc-name', 'cc-exp',
    'given-name', 'family-name', 'additional-name',
    'street-address', 'address-line1', 'address-line2',
    'postal-code', 'organization', 'one-time-code',
  ]);
  const NEW_PASSWORD_HINT = /new|confirm|repeat|retype|re[- ]?enter|again|verify|create|choose|neue|nouveau|nuevo|wiederhol/i;
  const CONFIRM_PASSWORD_HINT = /confirm|repeat|retype|re[- ]?enter|again|verify|wiederhol/i;
  const CURRENT_PASSWORD_HINT = /current|(^|[^a-z])old|existing|ancien|actuel|aktuell/i;

  function splitIdentifier(text) {
    return String(text)
      .replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2')
      .replace(/([a-z0-9])([A-Z])/g, '$1 $2');
  }

  function hints(d) {
    return [d.name, d.id, d.placeholder, d.ariaLabel, d.label]
      .filter(Boolean)
      .map(splitIdentifier)
      .join(' ')
      .toLowerCase();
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
    if (ac.some((t) => NON_OTP_AUTOCOMPLETE.has(t))) return 0;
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
    if (ac.some((t) => NON_USERNAME_AUTOCOMPLETE.has(t))) return 0;
    const text = hints(d);
    if (NOT_USERNAME_HINT.test(text) || isOTPField(d)) return 0;
    let score = 1;
    if (ac.includes('email') || type === 'email') score += 3;
    if (USERNAME_HINT.test(text)) score += 3;
    return score;
  }

  /**
   * Classifies the fields of one form (in document order). Hidden fields are ignored.
   * Returns indices into `fields`: { username: number (-1 if none), passwords: number[], otp: number[] }, plus
   * `newPasswords`, one flag per entry of `passwords`, and `isNewPassword` if any is set.
   * Without a password field, a field that looks like a username on its own counts (username-first sign-in pages).
   * Unlabelled pairs are (new, confirm) and unlabelled triples (current, new, confirm).
   */
  function classify(fields) {
    const visible = fields
      .map((d, i) => ({ d, i }))
      .filter(({ d }) => d.visible !== false && d.disabled !== true && d.readOnly !== true);
    const passwords = visible.filter(({ d }) => isPasswordField(d)).map(({ i }) => i);
    const otp = visible.filter(({ d }) => isOTPField(d)).map(({ i }) => i);
    const limit = passwords.length ? passwords[0] : fields.length;
    let username = -1;
    let best = passwords.length ? 1 : 3;
    for (const { d, i } of visible) {
      if (i >= limit) break;
      const score = usernameScore(d);
      // Ties go to the later field: it sits closest to the password.
      if (score >= best) {
        best = score;
        username = i;
      }
    }
    const newPasswords = newPasswordFlags(passwords.map((i) => fields[i]));
    return { username, passwords, otp, newPasswords, isNewPassword: newPasswords.some(Boolean) };
  }

  function isCurrentPasswordField(d) {
    return autocomplete(d).includes('current-password') || CURRENT_PASSWORD_HINT.test(hints(d));
  }

  function isConfirmPasswordField(d) {
    return CONFIRM_PASSWORD_HINT.test(hints(d));
  }

  function newPasswordFlags(passwords) {
    if (passwords.some(isCurrentPasswordField)) return passwords.map((d) => !isCurrentPasswordField(d));
    const hinted = passwords.map(isNewPasswordField);
    if (hinted.some(Boolean)) {
      // "Password" + "Confirm password" on a sign-up form: both are new.
      // "Password" + "New password" without a confirm cue is a 2-field change-password form.
      if (passwords.length === 2 && !hinted[0] && hinted[1]) {
        return isConfirmPasswordField(passwords[1]) ? [true, true] : [false, true];
      }
      return passwords.length === 2 ? [true, true] : hinted;
    }
    return passwords.map((_, k) => passwords.length >= 2 && k >= passwords.length - 2);
  }

  /**
   * The password to offer for saving when a form is submitted, from its password fields in order
   * ([{ value, isNew }]); null if there is none. Change-password forms are (current, new, confirm).
   */
  function submittedPassword(fields) {
    const filled = fields.filter((f) => f.value);
    if (!filled.length) return null;
    const filledNew = filled.filter((f) => f.isNew);
    if (filledNew.length) {
      if (filledNew.length >= 2 && new Set(filledNew.map((f) => f.value)).size > 1) return null;
      return filledNew[0].value;
    }
    // (new, confirm) and (current, new[, confirm]) both put the new password second.
    return filled.length >= 2 ? filled[1].value : filled[0].value;
  }

  const api = { otpScore, isOTPField, isPasswordField, isNewPasswordField, usernameScore, classify, submittedPassword };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepForms = api;
})(globalThis);
