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

test('classify honors site-rule index overrides and ignoreIndices while keeping hidden fields excluded', () => {
  const fields = [
    field({ name: 'search', placeholder: 'Search' }),
    field({ name: 'acct_custom' }),
    field({ name: 'secret_text', type: 'text' }),
    field({ name: 'pin', type: 'text' }),
    field({ name: 'hidden_user', visible: false }),
  ];

  // Without overrides, unlabelled text fields are not classified.
  assert.deepEqual(forms.classify(fields), {
    username: -1, passwords: [], otp: [], newPasswords: [], isNewPassword: false,
  });

  // Overrides pin custom fields, ignore index 0, and never fill hidden index 4.
  const overridden = forms.classify(fields, {
    ignoreIndices: [0],
    usernameIndices: [1, 4],
    passwordIndices: [2],
    otpIndices: [3],
  });
  assert.deepEqual(overridden, {
    username: 1, passwords: [2], otp: [3], newPasswords: [false], isNewPassword: false,
  });

  // Ignoring a normally detected password field suppresses it cleanly.
  const normalLogin = [
    field({ type: 'email', name: 'email' }),
    field({ type: 'password', name: 'password' }),
  ];
  const ignoredPass = forms.classify(normalLogin, { ignoreIndices: [1] });
  assert.deepEqual(ignoredPass, {
    username: 0, passwords: [], otp: [], newPasswords: [], isNewPassword: false,
  });
});

test('matchRuleSelectors intersects results strictly with candidate inputs and catches malformed CSS selectors', () => {
  const userEl = { id: 'custom-user' };
  const passEl = { id: 'custom-pass' };
  const otpEl = { id: 'custom-otp' };
  const ignoredEl = { id: 'coupon' };
  const nonInputDiv = { id: 'outside-div' };
  const inputs = [ignoredEl, userEl, passEl, otpEl];

  const fakeRoot = {
    querySelectorAll(selector) {
      if (selector === 'input[broken') throw new SyntaxError('invalid selector');
      if (selector === '#custom-user') return [userEl, nonInputDiv];
      if (selector === '#custom-pass') return [passEl];
      if (selector === '#custom-otp') return [otpEl, nonInputDiv];
      if (selector === '#coupon') return [ignoredEl];
      return [];
    },
  };

  const matched = forms.matchRuleSelectors(fakeRoot, inputs, {
    usernameSelector: '#custom-user',
    passwordSelector: '#custom-pass',
    otpSelector: '#custom-otp',
    ignoreSelectors: ['#coupon', 'input[broken'],
  });
  assert.deepEqual(matched, {
    ignoreIndices: [0],
    usernameIndices: [1],
    passwordIndices: [2],
    otpIndices: [3],
  });

  // Malformed selector on one field does not crash or prevent other selectors from matching.
  const partial = forms.matchRuleSelectors(fakeRoot, inputs, {
    usernameSelector: 'input[broken',
    passwordSelector: '#custom-pass',
    totpSelector: '#custom-otp',
  });
  assert.deepEqual(partial, {
    ignoreIndices: [],
    usernameIndices: [],
    passwordIndices: [2],
    otpIndices: [3],
  });
});
