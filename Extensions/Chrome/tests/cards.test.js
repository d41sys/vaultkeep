import { test } from 'node:test';
import assert from 'node:assert/strict';
import cards from '../lib/cards.js';

const field = (props) => ({ type: 'text', name: '', id: '', autocomplete: '', placeholder: '', ariaLabel: '', label: '',
  maxLength: -1, inputMode: '', visible: true, ...props });
const list = (options, props) => field({ type: 'select-one', ...props,
  options: options.map((o) => (Array.isArray(o) ? { text: o[0], value: o[1] } : { text: String(o), value: String(o) })) });
const none = { number: -1, name: -1, expiry: -1, month: -1, year: -1, code: -1 };
const card = { number: '5555555555554444', holder: 'Mai Tran', month: '04', year: '2031' };

/** What each field gets: its text, or the text of the option chosen. Undefined for one that is left alone. */
function fill(fields, values = card, language) {
  const found = cards.classify(fields);
  const out = fields.map(() => undefined);
  if (found) {
    for (const [i, write] of cards.values(fields, found, values, language)) out[i] = write.value ?? fields[i].options[write.option].text;
  }
  return out;
}

const pad = (n) => String(n).padStart(2, '0');
const months = Array.from({ length: 12 }, (_, i) => i + 1);
const years = Array.from({ length: 12 }, (_, i) => String(2027 + i));

test('a form that names its fields with autocomplete', () => {
  const form = [
    field({ autocomplete: 'email', type: 'email' }),
    field({ autocomplete: 'section-pay billing cc-name' }),
    field({ autocomplete: 'cc-number' }),
    field({ autocomplete: 'cc-exp' }),
    field({ autocomplete: 'cc-csc' }),
  ];
  assert.deepEqual(cards.classify(form), { ...none, name: 1, number: 2, expiry: 3, code: 4 });
  // The security code only if the card comes with one.
  assert.deepEqual(fill(form), [undefined, 'Mai Tran', '5555555555554444', '04/31', undefined]);
  assert.equal(fill(form, { ...card, code: '123' })[4], '123');
});

test('separate month and year, as text and as lists', () => {
  assert.deepEqual(fill([field({ autocomplete: 'cc-number' }), field({ autocomplete: 'cc-exp-month', maxLength: 2 }),
    field({ autocomplete: 'cc-exp-year', maxLength: 2 })]), ['5555555555554444', '04', '31']);
  assert.deepEqual(fill([field({ autocomplete: 'cc-number' }), field({ autocomplete: 'cc-exp-month' }),
    field({ autocomplete: 'cc-exp-year' })]), ['5555555555554444', '04', '2031']);
  assert.deepEqual(fill([field({ autocomplete: 'cc-number' }), list(['Month', ...months.map(pad)], { autocomplete: 'cc-exp-month' }),
    list(['Year', ...years], { autocomplete: 'cc-exp-year' })]), ['5555555555554444', '04', '2031']);
});

test('the year may stand before the month', () => {
  const number = field({ label: 'Card number' });
  assert.deepEqual(fill([number, list(years, { name: 'y' }), list(months.map(pad), { name: 'exp_month' })]), ['5555555555554444', '2031', '04']);
  assert.deepEqual(fill([number, field({ label: 'Expiry year' }), field({ label: 'Expiry month' })]), ['5555555555554444', '2031', '04']);
  // Instalments.
  assert.deepEqual(fill([field({ autocomplete: 'cc-number' }), list(years, { name: 'y', label: 'Expiry' }), list(months, { name: 'taksit' })]),
    ['5555555555554444', '2031', undefined]);
});

test('of two dates, the expiry is filled and not the year of one with the month of the other', () => {
  const number = field({ label: 'Card number' });
  // The label is that of the month alone.
  const date = (label, hint) => [list(months.map(pad), { name: `${hint}m`, label }), list(years, { name: `${hint}y` })];
  assert.deepEqual(fill([number, ...date('Valid from', 'a'), ...date('Expiry', 'b')]),
    ['5555555555554444', undefined, undefined, '04', '2031']);
  const text = (label) => [field({ label }), field({ label: 'Year' })];
  assert.deepEqual(fill([number, ...text('Valid from month'), ...text('Month')]), ['5555555555554444', undefined, undefined, '04', '2031']);
});

test('a page that names only the month, or only the year, has the other beside it', () => {
  const number = field({ autocomplete: 'cc-number' });
  const month = list(months.map(pad), { autocomplete: 'cc-exp-month' });
  assert.deepEqual(fill([number, month, list(years, { name: 'y' })]), ['5555555555554444', '04', '2031']);
  assert.deepEqual(fill([number, field({ label: 'Month' }), field({ autocomplete: 'cc-exp-year' })]), ['5555555555554444', '04', '2031']);
  // With one on each side, the usual order.
  const named = list(years, { autocomplete: 'cc-exp-year' });
  const unnamed = list(months.map(pad), { name: 'month' });
  assert.deepEqual(fill([number, unnamed, named, unnamed]), ['5555555555554444', '04', '2031', undefined]);
  assert.deepEqual(fill([number, list(years, { name: 'y' }), month, list(years, { name: 'y' })]), ['5555555555554444', undefined, '04', '2031']);
  assert.deepEqual(fill([number, named, list(months, { name: 'taksit' })]), ['5555555555554444', '2031', undefined]);
  // Not one further away, nor one for something else.
  assert.deepEqual(fill([number, month, field({ label: 'Coupon' }), list(years, { name: 'y' })]), ['5555555555554444', '04', undefined, undefined]);
  assert.deepEqual(fill([number, month, list(years, { autocomplete: 'bday-year' })]), ['5555555555554444', '04', undefined]);
});

test('lists of months are read by what they show, not by a value counted from 0', () => {
  const number = field({ label: 'Card number' });
  const year = list(years, { name: 'year' });
  const from = (options, language) => fill([number, list(options, { name: 'm' }), year], card, language)[1];
  assert.equal(from(months.map((n) => [pad(n), String(n - 1)])), '04');
  assert.equal(from(months.map((n) => [`${n} - ${n === 4 ? 'April' : 'x'}`, `v${n}`])), '4 - April');
  const named = (locale) => months.map((n) => [new Intl.DateTimeFormat(locale, { month: 'long' }).format(new Date(2001, n - 1)), pad(n)]);
  assert.equal(from(named('en')), 'April');
  assert.equal(from(named('fr'), 'fr'), 'avril');
  // A language of the page that is none, and names nobody knows: the values are left.
  assert.equal(from(named('de'), 'no such language'), 'April');
  assert.equal(from(months.map((n) => [`Month ${String.fromCharCode(64 + n)}`, pad(n)])), 'Month D');
  assert.equal(from([['Choose', ''], ...months.map((n) => [`Month ${String.fromCharCode(64 + n)}`, String(n - 1)])]), 'Month D');
});

test('lists of years with two digits', () => {
  const year = list(years.map((y) => [y.slice(2), y]), { name: 'yy' });
  assert.equal(fill([field({ label: 'Card number' }), list(months.map(pad)), year])[2], '31');
  // The card expires in a year that is not offered: nothing is chosen.
  assert.equal(fill([field({ label: 'Card number' }), list(months.map(pad)), year], { ...card, year: '2055' })[2], undefined);
});

test('a form that only has labels, in some languages', () => {
  for (const [number, expiry, code, name] of [
    ['Card number', 'Expiry date (MM/YY)', 'CVC', 'Name on card'],
    ['Credit Card No.', 'Valid thru', 'Security code', 'Cardholder name'],
    ['Kartennummer', 'Gültig bis', 'Prüfziffer', 'Karteninhaber'],
    ['Numéro de carte', 'Date d’expiration', 'Cryptogramme', 'Titulaire de la carte'],
    ['Número de tarjeta', 'Fecha de caducidad', 'Código de seguridad', 'Titular'],
    ['Số thẻ', 'Ngày hết hạn', 'Mã bảo mật', 'Tên chủ thẻ'],
  ]) {
    assert.deepEqual(fill([field({ label: name }), field({ label: number }), field({ label: expiry }), field({ label: code })]),
      ['Mai Tran', '5555555555554444', '04/31', undefined], number);
  }
  assert.deepEqual(cards.classify([field({ name: 'cardNumber' }), field({ name: 'expMonth' }), field({ name: 'expYear' }), field({ name: 'cvv2' })]),
    { ...none, number: 0, month: 1, year: 2, code: 3 });
});

test('two fields under one label that names both', () => {
  const label = 'Expiry date MM/YY';
  assert.deepEqual(fill([field({ label: 'Card number' }), field({ name: 'month', label }), field({ name: 'year', label, maxLength: 2 })]),
    ['5555555555554444', '04', '31']);
});

test('the expiry date is written as the field shows it', () => {
  const written = (props) => fill([field({ autocomplete: 'cc-number' }), field({ autocomplete: 'cc-exp', ...props })])[1];
  assert.equal(written({ placeholder: 'MM / YY' }), '04 / 31');
  assert.equal(written({ placeholder: 'MM / YY', maxLength: 5 }), '04/31');
  assert.equal(written({ placeholder: 'MM/YYYY' }), '04/2031');
  assert.equal(written({ label: 'Expires (MM-YY)' }), '04-31');
  assert.equal(written({ maxLength: 4 }), '0431');
  assert.equal(written({ maxLength: 7 }), '04/2031');
  assert.equal(written({ type: 'month' }), '2031-04');
});

test('a card without an expiry date or a name leaves those fields', () => {
  assert.deepEqual(fill([field({ autocomplete: 'cc-name' }), field({ autocomplete: 'cc-number' }), field({ autocomplete: 'cc-exp' })],
    { number: '4111' }), [undefined, '4111', undefined]);
});

test('what is no payment form', () => {
  for (const form of [
    [field({ type: 'email', name: 'email' }), field({ type: 'password' })],
    [field({ label: 'Library card number' }), field({ label: 'Expiry date' })],
    // By its label alone it may be any card.
    [field({ label: 'Card number' }), field({ type: 'password', label: 'Password' })],
    // How some banks have people sign in.
    [field({ label: 'Card number' }), field({ type: 'password', label: 'Security code' })],
    [field({ label: 'Gift card number' }), field({ label: 'Expiry date' }), field({ label: 'Security code' })],
    [field({ label: 'Card number', visible: false }), field({ label: 'Expiry date' }), field({ label: 'CVC' })],
    // One box of four.
    [field({ label: 'Card number', maxLength: 4 }), field({ label: 'Expiry date' }), field({ label: 'CVC' })],
    [field({ label: 'Security code', autocomplete: 'one-time-code' })],
  ]) assert.equal(cards.classify(form), null, JSON.stringify(form.map((f) => f.label)));
});

test('a date of birth is no expiry date', () => {
  const born = { name: 'birth' };
  const form = [field({ label: 'Card number' }), list(months.map(pad), { ...born, label: 'Month of birth' }),
    list(['1999', '2000', '2001', '2002'], { name: 'y' }), list(months.map(pad), { name: 'exp' }), list(years, { name: 'exp2' }), field({ label: 'CVC' })];
  assert.deepEqual(cards.classify(form), { ...none, number: 0, month: 3, year: 4, code: 5 });
});

test('a list that only looks like one of months is left alone', () => {
  const countries = ['Country', 'Austria', 'Belgium', 'Chile', 'Denmark', 'Estonia', 'France', 'Ghana', 'Hungary', 'India', 'Japan', 'Kenya',
    'Laos', 'Malta', 'Nepal', 'Oman'];
  for (const [name, options] of Object.entries({
    country: countries,
    'twelve states': ['State', ...countries.slice(1, 13)],
    Parcelas: months.map((n) => `${n}x`),
    'Parcelas ': months.map((n) => `${n}x de R$ ${n}0,00`),
    'Number of instalments': months,
    'Pay over': months.map((n) => `${n} months`),
    Quantity: months,
  })) {
    for (const expiry of [[field({ label: 'Expiry (MM/YY)' })], [list(months.map(pad), { name: 'exp-month' }), list(years, { name: 'exp-year' })]]) {
      const other = list(options, { label: name });
      const before = fill([field({ label: 'Card number' }), other, ...expiry, field({ label: 'CVC' })]);
      const after = fill([field({ label: 'Card number' }), ...expiry, field({ label: 'CVC' }), other]);
      assert.equal(before[1], undefined, name);
      assert.equal(after.at(-1), undefined, name);
      const date = expiry.length === 1 ? ['04/31'] : ['04', '2031'];
      assert.deepEqual(before.slice(2, -1), date, name);
      assert.deepEqual(after.slice(1, -2), date, name);
    }
    // Nor without an expiry date: then it is no form for a card.
    assert.equal(cards.classify([field({ label: 'Card number' }), list(options, { label: name }), field({ label: 'CVC' })]), null, name);
  }
});

test('the security code goes into no field for another code', () => {
  for (const label of ['Gift card code', 'Promo code', 'Coupon / voucher security code', 'Loyalty card code', 'Geschenkkarte Kartencode']) {
    const form = (code) => [field({ label }), field({ label: 'Card number' }), field({ label: 'Expiry date' }), ...code];
    assert.equal(cards.classify(form([field({ label: 'CVC' })])).code, 3, label);
    assert.equal(cards.classify(form([])).code, -1, label);
  }
  // The plainer name wins, wherever it stands.
  assert.equal(cards.classify([field({ label: 'Card number' }), field({ label: 'Expiry date' }), field({ label: 'Verification code from your phone app' }),
    field({ label: 'CVV' })]).code, 3);
});
