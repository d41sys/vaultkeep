const { test } = require('node:test');
const assert = require('node:assert/strict');
const SaveOffer = require('../lib/save-offer.js');

const click = { type: 'click', isTrusted: true };
const submit = { type: 'submit', isTrusted: true };
const enter = { type: 'keydown', isTrusted: true, repeat: false, isComposing: false };

function setup() {
  const clock = { time: 1000 };
  return { clock, offers: SaveOffer.create({ now: () => clock.time }) };
}

/** A real action of the user on `form`, as the page script reports it: first the action, then what it submits. */
function act(offers, event, form, password = 'pw') {
  offers.act(event, form);
  return offers.offer(event, form, 'alice', password);
}

test('a real click or Enter offers the login', () => {
  const { offers } = setup();
  assert.notEqual(act(offers, { ...click }, 'form', 'one'), null);
  assert.notEqual(act(offers, { ...enter }, 'form', 'two'), null);
});

test('a scripted click, Enter or submit offers nothing', () => {
  const { offers } = setup();
  assert.equal(act(offers, { ...click, isTrusted: false }, 'form'), null);
  assert.equal(act(offers, { ...enter, isTrusted: false }, 'form'), null);
  // The browser marks the submit event of a scripted click or of requestSubmit() as trusted.
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'pw'), null);
  assert.equal(offers.offer({ ...submit, isTrusted: false }, 'form', 'alice', 'pw'), null);
});

test('a held or composing Enter is not an action', () => {
  const { offers } = setup();
  assert.equal(act(offers, { ...enter, repeat: true }, 'form'), null);
  assert.equal(act(offers, { ...enter, isComposing: true }, 'form'), null);
});

test('a submit is offered when a real click in the same form caused it', () => {
  const { offers, clock } = setup();
  offers.act({ ...click }, 'form');
  clock.time += 2000;
  assert.notEqual(offers.offer({ ...submit }, 'form', 'alice', 'pw'), null);
});

test('one real action offers at most once', () => {
  const { offers } = setup();
  assert.notEqual(act(offers, { ...click }, 'form', 'typed'), null);
  // The page replaces the password and submits again by itself.
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'hashed'), null);
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'other'), null);
});

test('a submit is not offered after a click elsewhere or long ago', () => {
  const { offers, clock } = setup();
  offers.act({ ...click }, 'another form');
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'pw'), null);
  offers.act({ ...click }, 'form');
  clock.time += SaveOffer.ACTION_MS + 1;
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'pw'), null);
});

test('one click seen by two listeners offers once', () => {
  const { offers } = setup();
  const event = { ...click };
  // The document's listener sees only the host of a closed shadow root; the root's own listener sees the form.
  offers.act(event, null);
  offers.act(event, 'form');
  assert.notEqual(offers.offer(event, 'form', 'alice', 'typed'), null);
  offers.act(event, 'form');
  assert.equal(offers.offer({ ...submit }, 'form', 'alice', 'other'), null);
});

test('the same login is offered again only if the first offer failed', () => {
  const { offers } = setup();
  const answers = [
    [{ ok: true, result: { result: 'saved' } }, false],
    [{ ok: true, result: { result: 'updated' } }, false],
    [{ ok: true, result: { result: 'unchanged' } }, false],
    [{ ok: true, result: { result: 'declined' } }, false],
    [{ ok: true, result: { result: 'not-associated' } }, true],
    [{ ok: false, error: 'busy' }, true],
    [{ ok: false, error: 'locked' }, true],
  ];
  answers.forEach(([response, again], i) => {
    const key = act(offers, { ...click }, 'form', `pw${i}`);
    assert.equal(act(offers, { ...click }, 'form', `pw${i}`), null, 'twice while unanswered');
    offers.answered(key, response);
    assert.equal(act(offers, { ...click }, 'form', `pw${i}`) !== null, again, JSON.stringify(response));
  });
});
