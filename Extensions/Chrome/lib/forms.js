// Login-form heuristics on plain field descriptors, with no DOM access, so they can be tested under `node --test`.
// Loaded as a classic content script (exposes globalThis.VaultKeepForms) and as a CommonJS module in tests.
//
// A descriptor is { type, name, id, autocomplete, placeholder, ariaLabel, label, maxLength, inputMode, visible }.

(function (root) {
  'use strict';

  const TEXT_TYPES = new Set(['text', 'email', 'tel', 'number', 'password', '']);
  const SEGMENT_OTP_TYPES = new Set(['', 'text', 'tel', 'number']);
  const OTP_HINT = /(^|[^a-z])(otp|totp|2fa|mfa|one.?time|verification.?code|verify.?code|auth(entication|enticator)?.?code|security.?code|login.?code|sms.?code|passcode|token)([^a-z]|$)|^code$|認証コード|確認コード|ワンタイム|セキュリティコード|验证码|驗證碼|动态码|動態碼|一次性密码|一次性密碼|安全码|安全碼|인증번호|인증코드|보안코드|일회용|code de vérification|code à usage unique|code de sécurité|bestätigungscode|verifizierungscode|sicherheitscode|einmalcode|einmalpasswort|código de verificación|código de seguridad|código de un solo uso|código de verificação|código de segurança|código único|codice di verifica|codice di sicurezza|codice monouso|verificatiecode|beveiligingscode|eenmalige code/i;
  const NOT_OTP_HINT = /zip|postal|post.?code|phone|mobile|promo|coupon|voucher|gift|captcha|search|country|area.?code|date|birth|dob|year|month|day|ssn|card|cvv|cvc|iban|routing/i;
  const USERNAME_HINT = /user|login|e-?mail|account|identifier|signin|sign.?in|nick|member|benutzer|courriel|usuario|usuário|utilizador|identifiant|utilisateur|correo|utente|gebruiker|anmeldename|kontoname|ユーザー|ユーザ|メール|ログイン|アカウント|会員|用户名|用戶名|账号|帳號|邮箱|郵箱|登录|登錄|账户|帳戶|아이디|사용자|이메일|계정|로그인/i;
  const NOT_USERNAME_HINT = /search|query|captcha|coupon|promo|first.?name|last.?name|address|city|zip|postal/i;
  const NEW_PASSWORD_HINT = /new|confirm|conferma|repeat|retype|re-?enter|again|verify|create|choose|neue|nouveau|nouvelle|nuevo|nueva|novo|nova|nuov[ao]|nieuw|wiederhol|bestätig|répéter|créer|repetir|ripeti|herhaal|bevestig|新しい|新規|確認|再入力|新密码|新密碼|确认|確認|再次输入|再次輸入|重复|重複|새.?비밀번호|비밀번호.?확인|재입력|확인/i;
  const CURRENT_PASSWORD_HINT = /current|(^|[^a-z])old|existing|ancien|actuel|aktuell|bisherig|actual|atual|attuale|corrente|anterior|vecchi[ao]|huidig|oude|現在|旧|当前|當前|现有|現有|原密码|原密碼|현재|기존/i;

  function hints(d) {
    return [d.name, d.id, d.placeholder, d.ariaLabel, d.label].filter(Boolean).join(' ');
  }

  function autocomplete(d) {
    return (d.autocomplete || '').toLowerCase().split(/\s+/);
  }

  function isTextLike(d) {
    return TEXT_TYPES.has((d.type || '').toLowerCase());
  }

  function isNonOTPAutocomplete(ac) {
    return ac.some((t) => (
      t === 'username'
      || t === 'email'
      || t === 'current-password'
      || t === 'new-password'
      || t.startsWith('cc-')
      || t.startsWith('bday')
    ));
  }

  /** Higher is more likely a one-time-code field; 4 or more counts. */
  function otpScore(d) {
    if (!isTextLike(d)) return 0;
    const ac = autocomplete(d);
    if (ac.includes('one-time-code')) return 10;
    if (isNonOTPAutocomplete(ac)) return 0;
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

  function isSingleCharSegment(d) {
    if (d.maxLength !== 1) return false;
    return SEGMENT_OTP_TYPES.has((d.type || '').toLowerCase());
  }

  function isDisqualifiedFromSegmentedOTP(d) {
    if (isNonOTPAutocomplete(autocomplete(d))) return true;
    return NOT_OTP_HINT.test(hints(d));
  }

  /**
   * Detects segmented OTP inputs by measuring each maximal contiguous run of single-character
   * text/tel/number inputs first and accepting a run only if its full length is 4..8 and no box
   * carries a non-OTP hint (split date, SSN, card, CVV, username/password autocomplete, etc.).
   */
  function segmentedOTPRunIndices(visible) {
    const indices = [];
    let run = [];
    const flush = () => {
      if (run.length >= 4 && run.length <= 8 && run.every(({ d }) => !isDisqualifiedFromSegmentedOTP(d))) {
        for (const { i } of run) indices.push(i);
      }
      run = [];
    };
    visible.forEach((entry, idx) => {
      const d = entry && typeof entry === 'object' && 'd' in entry ? entry.d : entry;
      const i = entry && typeof entry === 'object' && 'i' in entry ? entry.i : idx;
      if (d && d.visible !== false && isSingleCharSegment(d)) {
        run.push({ d, i });
      } else {
        flush();
      }
    });
    flush();
    return indices;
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

  /**
   * Classifies the fields of one form (in document order). Hidden fields are ignored.
   * Returns indices into `fields`: { username: number (-1 if none), passwords: number[], otp: number[] }, plus
   * `newPasswords`, one flag per entry of `passwords`, and `isNewPassword` if any is set.
   * Without a password field, a field that looks like a username on its own counts (username-first sign-in pages).
   * Unlabelled pairs are (new, confirm) and unlabelled triples (current, new, confirm).
   */
  function classify(fields) {
    const visible = fields.map((d, i) => ({ d, i })).filter(({ d }) => d.visible !== false);
    const passwords = visible.filter(({ d }) => isPasswordField(d)).map(({ i }) => i);
    const otpSet = new Set([
      ...visible.filter(({ d }) => isOTPField(d)).map(({ i }) => i),
      ...segmentedOTPRunIndices(visible),
    ]);
    const otp = [...otpSet].sort((a, b) => a - b);
    const limit = passwords.length ? passwords[0] : fields.length;
    let username = -1;
    let best = passwords.length ? 1 : 3;
    for (const { d, i } of visible) {
      if (i >= limit) break;
      if (otpSet.has(i)) continue;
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
    segmentedOTPRunIndices, classify, submittedPassword,
  };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepForms = api;
})(globalThis);
