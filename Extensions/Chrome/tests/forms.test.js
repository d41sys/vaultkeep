import { test } from 'node:test';
import assert from 'node:assert/strict';
import forms from '../lib/forms.js';

const field = (props) => ({ type: 'text', name: '', id: '', autocomplete: '', placeholder: '', ariaLabel: '', label: '',
  maxLength: -1, inputMode: '', visible: true, ...props });

test('plain login form: email then password', () => {
  const c = forms.classify([
    field({ type: 'search', name: 'q' }),
    field({ type: 'email', name: 'email' }),
    field({ type: 'password', name: 'password' }),
    field({ type: 'checkbox', name: 'remember' }),
  ]);
  assert.deepEqual(c, { username: 1, passwords: [2], otp: [], newPasswords: [false], isNewPassword: false });
});

test('prefers the labelled username over an unrelated text field', () => {
  const c = forms.classify([
    field({ name: 'login', label: 'Username' }),
    field({ name: 'promo', placeholder: 'Promo code' }),
    field({ type: 'password' }),
  ]);
  assert.equal(c.username, 0);
});

test('hidden fields are ignored', () => {
  const c = forms.classify([field({ name: 'user', visible: false }), field({ type: 'password', visible: false })]);
  assert.deepEqual([c.username, c.passwords], [-1, []]);
});

test('username-first page counts a username without a password field', () => {
  assert.equal(forms.classify([field({ type: 'email', autocomplete: 'username' })]).username, 0);
  assert.equal(forms.classify([field({ name: 'city' })]).username, -1);
});

test('sign-up and change-password forms mark the new password fields', () => {
  const signup = forms.classify([
    field({ name: 'email', type: 'email' }),
    field({ type: 'password', name: 'password' }),
    field({ type: 'password', name: 'password_confirm', placeholder: 'Confirm password' }),
  ]);
  assert.deepEqual(signup.newPasswords, [true, true]);
  assert.ok(signup.isNewPassword);

  const change = forms.classify([
    field({ type: 'password', autocomplete: 'current-password' }),
    field({ type: 'password', autocomplete: 'new-password' }),
    field({ type: 'password', autocomplete: 'new-password' }),
  ]);
  assert.deepEqual(change.newPasswords, [false, true, true]);

  const unlabelled = forms.classify([field({ type: 'password' }), field({ type: 'password' }), field({ type: 'password' })]);
  assert.deepEqual(unlabelled.newPasswords, [false, true, true]);

  assert.deepEqual(forms.classify([field({ type: 'password', label: 'Create a password' })]).newPasswords, [true]);
});

test('one-time-code fields are recognised and not mistaken for passwords', () => {
  assert.ok(forms.isOTPField(field({ autocomplete: 'one-time-code' })));
  assert.ok(forms.isOTPField(field({ name: 'totp', maxLength: 6, inputMode: 'numeric' })));
  assert.ok(forms.isOTPField(field({ type: 'password', name: 'otp_code', maxLength: 6 })));
  assert.ok(!forms.isOTPField(field({ name: 'zip_code', maxLength: 5, inputMode: 'numeric' })));
  assert.ok(!forms.isOTPField(field({ type: 'email', name: 'email' })));
  assert.ok(!forms.isPasswordField(field({ type: 'password', autocomplete: 'one-time-code' })));

  const boxes = Array.from({ length: 6 }, (_, i) => field({ type: 'tel', name: `digit${i}`, maxLength: 1, inputMode: 'numeric', ariaLabel: 'Verification code' }));
  assert.deepEqual(forms.classify(boxes).otp, [0, 1, 2, 3, 4, 5]);
});

test('show-password toggle keeps a text field classified as password', () => {
  assert.ok(forms.isPasswordField(field({ type: 'text', autocomplete: 'current-password' })));
});

test('submitted password picks the new one on change and sign-up forms', () => {
  assert.equal(forms.submittedPassword([]), null);
  assert.equal(forms.submittedPassword([{ value: '', isNew: false }]), null);
  assert.equal(forms.submittedPassword([{ value: 'pw', isNew: false }]), 'pw');
  assert.equal(forms.submittedPassword([{ value: 'old', isNew: false }, { value: 'new', isNew: true }, { value: 'new', isNew: true }]), 'new');
  assert.equal(forms.submittedPassword([{ value: 'a', isNew: false }, { value: 'b', isNew: false }]), 'b');
});

test('segmented OTP: detects unlabeled 4..8 box runs and never classifies them as username', () => {
  for (const len of [4, 6, 7, 8]) {
    const boxes = Array.from({ length: len }, (_, i) => field({ type: 'text', name: `c${i}`, maxLength: 1, inputMode: 'numeric' }));
    const c = forms.classify(boxes);
    assert.deepEqual(c.otp, Array.from({ length: len }, (_, i) => i), `length ${len} OTP boxes`);
    assert.equal(c.username, -1, `length ${len} must not pick an OTP box as username`);
  }

  // Even when a password field appears after segmented OTP boxes, none of the OTP boxes may be picked as username.
  const otpBeforePassword = [
    ...Array.from({ length: 6 }, () => field({ type: 'text', maxLength: 1 })),
    field({ type: 'password', name: 'pw' }),
  ];
  const classified = forms.classify(otpBeforePassword);
  assert.deepEqual(classified.otp, [0, 1, 2, 3, 4, 5]);
  assert.equal(classified.username, -1);
  assert.deepEqual(classified.passwords, [6]);
});

test('segmented OTP: preserves preceding username and skips hidden spacers', () => {
  const fields = [
    field({ type: 'email', name: 'email' }),
    field({ type: 'text', maxLength: 1 }),
    field({ type: 'text', maxLength: 1 }),
    field({ type: 'hidden', visible: false }),
    field({ type: 'text', maxLength: 1 }),
    field({ type: 'text', maxLength: 1 }),
    field({ type: 'text', maxLength: 1 }),
    field({ type: 'text', maxLength: 1 }),
  ];
  const c = forms.classify(fields);
  assert.equal(c.username, 0);
  assert.deepEqual(c.otp, [1, 2, 4, 5, 6, 7]);
});

test('segmented OTP negatives: rejects 3-box area code, 9-box SSN, and 16-box card without slicing', () => {
  const areaCode = Array.from({ length: 3 }, () => field({ type: 'tel', maxLength: 1, inputMode: 'numeric' }));
  assert.deepEqual(forms.classify(areaCode).otp, []);

  // 9-box SSN (both completely unlabeled and with only box 0 labeled): must NOT slice 8 boxes.
  const unlabeledSSN = Array.from({ length: 9 }, () => field({ type: 'text', maxLength: 1, inputMode: 'numeric' }));
  assert.deepEqual(forms.classify(unlabeledSSN).otp, []);
  const firstLabeledSSN = Array.from({ length: 9 }, (_, i) => field({ type: 'text', maxLength: 1, name: i === 0 ? 'ssn' : `n${i}` }));
  assert.deepEqual(forms.classify(firstLabeledSSN).otp, []);

  // 16-box credit card number: must NOT slice 8 boxes.
  const card16 = Array.from({ length: 16 }, () => field({ type: 'tel', maxLength: 1, inputMode: 'numeric' }));
  assert.deepEqual(forms.classify(card16).otp, []);
});

test('segmented OTP negatives: rejects split-date, financial, and password maxLength=1 runs', () => {
  const yearBoxes = Array.from({ length: 4 }, (_, i) => field({ type: 'text', name: `birth_year_${i}`, maxLength: 1, inputMode: 'numeric' }));
  assert.deepEqual(forms.classify(yearBoxes).otp, []);

  const dobBoxes = Array.from({ length: 8 }, (_, i) => field({ type: 'text', ariaLabel: i === 0 ? 'Date of birth' : '', maxLength: 1 }));
  assert.deepEqual(forms.classify(dobBoxes).otp, []);

  const cvvBoxes = Array.from({ length: 4 }, (_, i) => field({ type: 'tel', name: `cvv_${i}`, maxLength: 1, inputMode: 'numeric' }));
  assert.deepEqual(forms.classify(cvvBoxes).otp, []);

  const ccCscBoxes = Array.from({ length: 4 }, () => field({ type: 'text', autocomplete: 'cc-csc', maxLength: 1 }));
  assert.deepEqual(forms.classify(ccCscBoxes).otp, []);

  const routingBoxes = Array.from({ length: 6 }, (_, i) => field({ type: 'text', name: `iban_${i}`, maxLength: 1 }));
  assert.deepEqual(forms.classify(routingBoxes).otp, []);

  // Single-char password inputs are excluded from segmented OTP runs.
  const pwBoxes = Array.from({ length: 6 }, () => field({ type: 'password', maxLength: 1 }));
  const pwClass = forms.classify(pwBoxes);
  assert.deepEqual(pwClass.otp, []);
  assert.deepEqual(pwClass.passwords, [0, 1, 2, 3, 4, 5]);
});

test('single-field OTP rejects date, SSN, card, CVV, IBAN, and routing hints', () => {
  for (const name of ['dob_year', 'birth_month', 'day_of_birth', 'ssn_last4', 'card_number', 'cvv', 'cvc', 'iban', 'routing_num']) {
    assert.equal(forms.isOTPField(field({ name, maxLength: 6, inputMode: 'numeric' })), false, `${name} must not be OTP`);
  }
});

test('CJK login, OTP, and change-password forms classify without ASCII word boundaries', () => {
  // Japanese
  const ja = forms.classify([
    field({ label: 'ユーザー名' }),
    field({ type: 'password', label: '現在のパスワード' }),
    field({ type: 'password', label: '新しいパスワード' }),
    field({ type: 'password', label: '確認用パスワード' }),
  ]);
  assert.equal(ja.username, 0);
  assert.deepEqual(ja.newPasswords, [false, true, true]);
  assert.ok(forms.isOTPField(field({ label: '認証コード', maxLength: 6 })));

  // Simplified Chinese
  const zhHans = forms.classify([
    field({ placeholder: '请输入用户名' }),
    field({ type: 'password', placeholder: '新密码' }),
    field({ type: 'password', placeholder: '确认密码' }),
  ]);
  assert.equal(zhHans.username, 0);
  assert.deepEqual(zhHans.newPasswords, [true, true]);
  assert.ok(forms.isOTPField(field({ placeholder: '请输入6位验证码', maxLength: 6 })));

  // Traditional Chinese
  assert.equal(forms.classify([field({ label: '會員帳號' })]).username, 0);
  assert.ok(forms.isOTPField(field({ label: '驗證碼', inputMode: 'numeric' })));

  // Korean
  const ko = forms.classify([
    field({ placeholder: '아이디 입력' }),
    field({ type: 'password', label: '현재 비밀번호' }),
    field({ type: 'password', label: '새 비밀번호' }),
  ]);
  assert.equal(ko.username, 0);
  assert.deepEqual(ko.newPasswords, [false, true]);
  assert.ok(forms.isOTPField(field({ label: '인증번호', maxLength: 6 })));
});

test('accented European login, OTP, and change-password forms classify accurately', () => {
  // French
  const fr = forms.classify([
    field({ label: 'Identifiant' }),
    field({ type: 'password', label: 'Mot de passe actuel' }),
    field({ type: 'password', label: 'Nouveau mot de passe' }),
    field({ type: 'password', label: 'Confirmer le mot de passe' }),
  ]);
  assert.equal(fr.username, 0);
  assert.deepEqual(fr.newPasswords, [false, true, true]);
  assert.ok(forms.isOTPField(field({ label: 'Code de vérification', maxLength: 6 })));

  // German
  const de = forms.classify([
    field({ label: 'Benutzername' }),
    field({ type: 'password', label: 'Aktuelles Passwort' }),
    field({ type: 'password', label: 'Neues Passwort' }),
  ]);
  assert.equal(de.username, 0);
  assert.deepEqual(de.newPasswords, [false, true]);
  assert.ok(forms.isOTPField(field({ label: 'Bestätigungscode', maxLength: 6 })));

  // Spanish
  const es = forms.classify([
    field({ label: 'Correo electrónico' }),
    field({ type: 'password', label: 'Contraseña actual' }),
    field({ type: 'password', label: 'Nueva contraseña' }),
  ]);
  assert.equal(es.username, 0);
  assert.deepEqual(es.newPasswords, [false, true]);
  assert.ok(forms.isOTPField(field({ label: 'Código de verificación', maxLength: 6 })));

  // Portuguese
  const pt = forms.classify([
    field({ label: 'Usuário' }),
    field({ type: 'password', label: 'Senha atual' }),
    field({ type: 'password', label: 'Nova senha' }),
  ]);
  assert.equal(pt.username, 0);
  assert.deepEqual(pt.newPasswords, [false, true]);
  assert.ok(forms.isOTPField(field({ label: 'Código de verificação', maxLength: 6 })));

  // Italian
  const it = forms.classify([
    field({ label: 'Nome utente' }),
    field({ type: 'password', label: 'Password attuale' }),
    field({ type: 'password', label: 'Nuova password' }),
    field({ type: 'password', label: 'Conferma password' }),
  ]);
  assert.equal(it.username, 0);
  assert.deepEqual(it.newPasswords, [false, true, true]);
  assert.ok(forms.isOTPField(field({ label: 'Codice di verifica', maxLength: 6 })));

  // Dutch
  const nl = forms.classify([
    field({ label: 'Gebruikersnaam' }),
    field({ type: 'password', label: 'Huidig wachtwoord' }),
    field({ type: 'password', label: 'Nieuw wachtwoord' }),
  ]);
  assert.equal(nl.username, 0);
  assert.deepEqual(nl.newPasswords, [false, true]);
  assert.ok(forms.isOTPField(field({ label: 'Verificatiecode', maxLength: 6 })));
});
