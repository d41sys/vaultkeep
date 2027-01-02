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
  assert.deepEqual(c, {
    username: 1, passwords: [2], otp: [], newPasswords: [false], isNewPassword: false, asksForCurrent: false, isGuess: true,
  });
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

test('a form says whether the page calls its password the current one', () => {
  const password = (props) => forms.classify([field({ type: 'password', ...props })]).asksForCurrent;
  assert.equal(password({ autocomplete: 'current-password' }), true);
  assert.equal(password({ name: 'password' }), false);
  assert.equal(password({ autocomplete: 'new-password' }), false);
});

test('submitted password picks the new one on change and sign-up forms', () => {
  assert.equal(forms.submittedPassword([]), null);
  assert.equal(forms.submittedPassword([{ value: '', isNew: false }]), null);
  assert.equal(forms.submittedPassword([{ value: 'pw', isNew: false }]), 'pw');
  assert.equal(forms.submittedPassword([{ value: 'old', isNew: false }, { value: 'new', isNew: true }, { value: 'new', isNew: true }]), 'new');
  assert.equal(forms.submittedPassword([{ value: 'a', isNew: false }, { value: 'b', isNew: false }]), 'b');
});

test('a form that changes a password offers the new one and leaves the current one alone', () => {
  const rows = [
    [[{ label: 'Password' }, { label: 'New password' }], [false, true]],
    [[{ name: 'password' }, { name: 'password2', autocomplete: 'new-password' }], [false, true]],
    [[{ label: 'Mật khẩu hiện tại' }, { label: 'Mật khẩu mới' }], [false, true]],
    [[{ label: 'Contraseña actual' }, { label: 'Nueva contraseña' }, { label: 'Confirmar nueva contraseña' }], [false, true, true]],
    [[{ label: 'Senha atual' }, { label: 'Nova senha' }, { label: 'Confirmar nova senha' }], [false, true, true]],
    [[{ label: 'A' }, { label: 'B' }, { label: 'Confirm' }], [false, true, true]],
  ];
  for (const [fields, flags] of rows) {
    const { newPasswords } = forms.classify(fields.map((props) => field({ type: 'password', ...props })));
    const said = JSON.stringify(fields);
    assert.deepEqual(newPasswords, flags, said);
    const typed = newPasswords.map((isNew, k) => ({ value: k ? 'new' : 'old', isNew }));
    assert.equal(forms.submittedPassword(typed), 'new', said);
  }
});

test('a second field that says nothing, such as a PIN, is not offered as the password', () => {
  for (const first of [{ label: 'Password' }, { label: 'Password', autocomplete: 'new-password' }]) {
    for (const second of [{ label: 'PIN' }, { label: 'Security question' }]) {
      const fields = [first, second].map((props) => field({ type: 'password', ...props }));
      const { newPasswords, isGuess } = forms.classify(fields);
      const typed = newPasswords.map((isNew, k) => ({ value: k ? 'other' : 'password', isNew }));
      assert.equal(forms.submittedPassword(typed, isGuess), 'password', JSON.stringify([first, second]));
    }
  }
});

test('a field that was a password field stays one when the page shows its text', () => {
  const typeOf = forms.passwordMemory();
  const current = { type: 'password' };
  const next = { type: 'password' };
  assert.deepEqual([typeOf(current), typeOf(next)], ['password', 'password']);
  current.type = 'text';
  assert.equal(typeOf(current), 'password');
  assert.equal(typeOf({ type: 'text' }), 'text');
});

/** A field group as the content script builds it, with names standing in for the inputs. */
const group = (props) => ({ username: null, passwords: [], newPasswords: [], otp: [], ...props });
const shown = () => true;
const saved = { username: 'alice', password: 'secret' };
const codeOnly = group({ otp: ['code'] });
const newAndConfirm = group({ passwords: ['new', 'confirm'], newPasswords: [true, true] });
const signUp = group({ username: 'email', passwords: ['new', 'confirm'], newPasswords: [true, true] });
const signIn = group({ username: 'user', passwords: ['password'], newPasswords: [false] });

test('a fill never chooses fields a saved login cannot go into, focused or not', () => {
  assert.equal(forms.loginGroup([codeOnly], codeOnly, shown), undefined);
  assert.equal(forms.loginGroup([newAndConfirm], undefined, shown), undefined);
  assert.equal(forms.loginGroup([newAndConfirm], newAndConfirm, shown), undefined);
  assert.equal(forms.loginGroup([codeOnly, signIn], codeOnly, shown), signIn);
  assert.equal(forms.loginGroup([newAndConfirm, signIn], newAndConfirm, shown), signIn);
  assert.equal(forms.loginGroup([signUp], undefined, shown), undefined);
  assert.equal(forms.loginGroup([signUp, signIn], signUp, shown), signIn);
});

test('a form that asks for the current password wins over any other, focused or first on the page', () => {
  const shortSignUp = group({ username: 'email', passwords: ['new'], newPasswords: [true] });
  const newsletter = group({ username: 'news' });
  const other = group({ username: 'other', passwords: ['other password'], newPasswords: [false] });
  assert.equal(forms.loginGroup([shortSignUp, signIn], undefined, shown), signIn);
  assert.equal(forms.loginGroup([shortSignUp, signIn], shortSignUp, shown), signIn);
  assert.equal(forms.loginGroup([newsletter, signIn], newsletter, shown), signIn);
  assert.equal(forms.loginGroup([signIn, other], other, shown), other);
  const markedCurrent = { ...other, asksForCurrent: true };
  assert.equal(forms.loginGroup([signIn, markedCurrent], undefined, shown), markedCurrent);
  assert.equal(forms.loginGroup([signIn, markedCurrent], signIn, shown), signIn);
  // Some login forms mark their only password field as new.
  assert.equal(forms.loginGroup([newsletter, shortSignUp], undefined, shown), shortSignUp);
  assert.equal(forms.loginGroup([signIn, newsletter], undefined, (field) => field === 'news'), newsletter);
});

test('a login without a password leaves the password field as it is', () => {
  assert.deepEqual(forms.loginValues(signIn, { username: 'alice', password: '' }), [['user', 'alice']]);
  assert.deepEqual(forms.loginValues(signIn, { username: '', password: '' }), []);
});

test('a lone password field takes the password, even one marked new', () => {
  const lone = group({ passwords: ['password'], newPasswords: [true] });
  assert.equal(forms.loginGroup([codeOnly, lone], undefined, shown), lone);
  assert.deepEqual(forms.loginValues(lone, saved), [['password', 'secret']]);
});

test('a page with only a username field takes the username, and nothing from a login without one', () => {
  const first = group({ username: 'user' });
  assert.equal(forms.loginGroup([first], undefined, shown), first);
  assert.deepEqual(forms.loginValues(first, saved), [['user', 'alice']]);
  assert.deepEqual(forms.loginValues(first, { username: '', password: 'secret' }), []);
});

const stated = (passwordRules = null, minLength = -1, maxLength = -1) => ({ passwordRules, minLength, maxLength });

test('a page that states no password rules adds nothing to the request', () => {
  assert.equal(forms.pageRules([stated(), stated('   ')]), undefined);
  assert.equal(forms.pageRules([]), undefined);
});

test('the new-password fields together state the rules, with the stricter length of each', () => {
  assert.deepEqual(forms.pageRules([stated(null, 8, 64), stated('required: digit;', 12, 16)]),
    { passwordRules: 'required: digit;', minLength: 12, maxLength: 16 });
  // A field that takes nothing is for the app to judge; a minimum of nothing says nothing.
  assert.deepEqual(forms.pageRules([stated(null, 0, 0)]), { maxLength: 0 });
  assert.deepEqual(forms.pageRules([stated('<b>unicode 😀</b>')]), { passwordRules: '<b>unicode 😀</b>' });
});

test('after a fill the menu says how many characters a site allows when that is under 8', () => {
  assert.equal(forms.generatedNote({ length: 5, rulesIgnored: false }), 'This site allows only 5 characters.');
  // A site of the list is not asked about the page's rules when the page states none.
  assert.equal(forms.generatedNote({ length: 4 }), 'This site allows only 4 characters.');
  assert.match(forms.generatedNote({ length: 4, rulesIgnored: true }), /^This site allows only 4 characters\. .*ignored/);
  assert.equal(forms.generatedNote({ length: 8, rulesIgnored: false }), 'Filled a password of 8 characters.');
  assert.match(forms.generatedNote({ length: 12, rulesIgnored: true }), /^Filled a password of 12 characters\. .*ignored/);
  assert.equal(forms.generatedNote({ rulesIgnored: false }), undefined);
});

test('rules over 1,000 characters never leave the page', () => {
  assert.equal(forms.pageRules([stated('x'.repeat(1000))]).passwordRules.length, 1000);
  assert.deepEqual(forms.pageRules([stated('x'.repeat(1001), -1, 12)]), { tooLong: true, maxLength: 12 });
  assert.deepEqual(forms.pageRules([stated('x'.repeat(1_000_000))]), { tooLong: true });
});
