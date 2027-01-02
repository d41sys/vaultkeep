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
  // Read without accents: "Xác nhận mật khẩu" is "Xac nhan mat khau".
  const CONFIRM_PASSWORD_HINT = /confirm|conferma|repeat|retype|re-?enter|again|verify|wiederhol|bestatig|repit|repet|ripeti|xac nhan|nhap lai/i;
  const NEW_PASSWORD_HINT = /new|create|choose|neue|nouve(au|l)|nuev[ao]|nuov[ao]|(^|[^a-z])nova|mat khau moi/i;
  const CURRENT_PASSWORD_HINT = /current|(^|[^a-z])old|existing|ancien|actuel|aktuell|attuale|(^|[^a-z])(actual|atual|antigua|antiga|vecchia)([^a-z]|$)|hien tai|mat khau cu([^a-z]|$)/i;

  function hints(d) {
    return [d.name, d.id, d.placeholder, d.ariaLabel, d.label].filter(Boolean).join(' ');
  }

  function passwordHints(d) {
    return hints(d).normalize('NFD').replace(/\p{M}/gu, '');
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
    return NEW_PASSWORD_HINT.test(passwordHints(d)) || isConfirmation(d);
  }

  function isConfirmation(d) {
    return CONFIRM_PASSWORD_HINT.test(passwordHints(d));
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

  /**
   * Classifies the fields of one form (in document order). Hidden fields are ignored.
   * Returns indices into `fields`: { username: number (-1 if none), passwords: number[], otp: number[] }, plus
   * `newPasswords`, one flag per entry of `passwords`, `isNewPassword` if any is set, and `asksForCurrent` if the page
   * calls one of them the current password. `isGuess` if no password field says whether it is the current or a new one,
   * so that the flags go by the order alone.
   * Without a password field, a field that looks like a username on its own counts (username-first sign-in pages).
   * Pairs that say nothing are (new, confirm), and such triples (current, new, confirm).
   */
  function classify(fields) {
    const visible = fields.map((d, i) => ({ d, i })).filter(({ d }) => d.visible !== false);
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
    return {
      username, passwords, otp, newPasswords, isNewPassword: newPasswords.some(Boolean),
      asksForCurrent: passwords.some((i) => isCurrentPasswordField(fields[i])),
      isGuess: !passwords.some((i) => isCurrentPasswordField(fields[i]) || isNewPasswordField(fields[i])),
    };
  }

  function isCurrentPasswordField(d) {
    return autocomplete(d).includes('current-password') || CURRENT_PASSWORD_HINT.test(passwordHints(d));
  }

  function newPasswordFlags(passwords) {
    if (passwords.some(isCurrentPasswordField)) return passwords.map((d) => !isCurrentPasswordField(d));
    const hinted = passwords.map(isNewPasswordField);
    if (hinted.some(Boolean)) {
      // "Password" + "Confirm password" on a sign-up form are both new; "Password" + "New password" are not, and a
      // second field that says nothing, such as "PIN", is not new because the first one is.
      if (passwords.length === 2) return [hinted[0] || isConfirmation(passwords[1]), hinted[1]];
      // Of (current, new, confirm), only the last says what it is.
      if (passwords.length === 3 && !hinted[0] && !hinted[1]) return [false, true, true];
      return hinted;
    }
    return passwords.map((_, k) => passwords.length >= 2 && k >= passwords.length - 2);
  }

  /**
   * The password to offer for saving when a form is submitted, from its password fields in order
   * ([{ value, isNew }]); null if there is none. The new password comes last, in (current, new), in (new, confirm) and
   * in (current, new, confirm), also where the first field is taken for a new one. With `isGuess`, no field says which
   * it is: then the first of two is taken, as it may be "Password" beside "PIN" or a security question.
   */
  function submittedPassword(fields, isGuess = false) {
    const filled = fields.filter((f) => f.value);
    const picked = isGuess
      ? filled.find((f) => f.isNew) ?? filled[1] ?? filled[0]
      : filled.findLast((f) => f.isNew) ?? filled.at(-1);
    return picked?.value ?? null;
  }

  /** Remembers whose password a form is about that has no field for the username. */
  function usernameMemory() {
    let last = '';
    let withPassword = '';
    return {
      /** Submitted in a form, perhaps the first page of a sign-in. */
      typed(username) { last = username || last; },
      /** Submitted or filled together with a password. */
      signedIn(username) {
        last = username || last;
        withPassword = username || withPassword;
      },
      /**
       * The username for `group`, or ''. Who changes a password has signed in before, so an address typed since then,
       * such as that of someone they invited, is not theirs.
       */
      of: ({ newPasswords }) => (newPasswords.includes(true) && newPasswords.includes(false) ? withPassword : last),
    };
  }

  /**
   * The type to classify an input as: 'password' for one that ever was a password field, also while the page
   * shows its text. Such a field must never be taken for the username, which is stored and displayed.
   */
  function passwordMemory() {
    const secrets = new WeakSet();
    return (el) => {
      if (el.type === 'password') secrets.add(el);
      return secrets.has(el) ? 'password' : el.type;
    };
  }

  /** The password fields a saved login goes into: the current ones, else a lone password field. */
  function loginPasswords({ passwords, newPasswords }) {
    return passwords.length === 1 ? passwords : passwords.filter((_, k) => !newPasswords[k]);
  }

  /**
   * The group a saved login is filled into, of those the content script found: the focused one if its password is not
   * marked new, else one the page says asks for the current password, else one not marked new, else one with a lone
   * password field marked new, as some login forms have it, else a username alone, the focused one before others.
   * Undefined if there is none: codes, or several new passwords, take no login.
   */
  function loginGroup(groups, focused, isVisible) {
    const takesSaved = (g) => g.passwords.some((_, k) => !g.newPasswords[k]);
    const kinds = [
      (g) => g === focused && takesSaved(g),
      (g) => g.asksForCurrent,
      takesSaved,
      (g) => g.passwords.length === 1,
      (g) => g.passwords.length === 0 && g.username,
    ];
    const isShown = (g) => g === focused || [...loginPasswords(g), g.username].some((field) => field && isVisible(field));
    const candidates = [...(focused ? [focused] : []), ...groups].filter(isShown);
    for (const isKind of kinds) {
      const group = candidates.find(isKind);
      if (group) return group;
    }
    return undefined;
  }

  /** What filling `group` with a login writes, as [field, value] pairs. What the login does not have is left as it is. */
  function loginValues(group, { username, password }) {
    const values = password ? loginPasswords(group).map((field) => [field, password]) : [];
    if (group.username && username) values.unshift([group.username, username]);
    return values;
  }

  const MAX_RULES_LENGTH = 1000;

  /**
   * What the new-password fields of a form say about the password, from [{ passwordRules, minLength, maxLength }] in
   * order, with the DOM's -1 for a length that is not set. Undefined if they say nothing. The page wrote all of it:
   * longer rules than the app takes never leave the page, and only the app reads them.
   */
  function pageRules(fields) {
    const rules = {};
    const text = fields.map((f) => f.passwordRules?.trim()).find(Boolean);
    if (text) {
      if (text.length > MAX_RULES_LENGTH) rules.tooLong = true;
      else rules.passwordRules = text;
    }
    const minimums = fields.map((f) => f.minLength).filter((n) => n > 0);
    const maximums = fields.map((f) => f.maxLength).filter((n) => n >= 0);
    if (minimums.length) rules.minLength = Math.max(...minimums);
    if (maximums.length) rules.maxLength = Math.min(...maximums);
    return Object.keys(rules).length ? rules : undefined;
  }

  /** What the menu says after a generated password was filled; undefined if no rules changed it. */
  function generatedNote({ length, rulesIgnored }) {
    // Only the app's list of site rules goes below 8.
    const filled = length < 8 ? `This site allows only ${length} characters.`
      : length ? `Filled a password of ${length} characters.` : '';
    if (rulesIgnored) return `${filled} VaultKeep ignored this form’s password rules. Check that the site accepts the password.`.trim();
    return filled || undefined;
  }

  const api = {
    passwordMemory, usernameMemory, otpScore, isOTPField, isPasswordField, isNewPasswordField, usernameScore, classify, submittedPassword, generatedNote,
    loginPasswords, loginGroup, loginValues, pageRules,
  };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepForms = api;
})(globalThis);
