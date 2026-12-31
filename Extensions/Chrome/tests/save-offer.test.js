const { test } = require('node:test');
const assert = require('node:assert/strict');
const SaveOffer = require('../lib/save-offer.js');

const click = { type: 'click', isTrusted: true, detail: 1 };
const submit = { type: 'submit', isTrusted: true };
const enter = { type: 'keydown', isTrusted: true, repeat: false, isComposing: false };

function setup() {
  const clock = { time: 1000 };
  return { clock, offers: SaveOffer.create({ now: () => clock.time }) };
}

/** A node of an event path. `kind` is what the module asks about: a button, a text field, a form or anything else. */
function node(kind, owner) {
  return {
    localName: kind === 'form' ? 'form' : 'x',
    form: owner,
    matches: (selector) => selector === (kind === 'button' ? SaveOffer.BUTTONS : kind === 'field' ? SaveOffer.FIELDS : ''),
  };
}

/** The path of an action on a button of `form`, or on a button outside any form. */
const forms = new Map();
function path(form) {
  if (form === null) return [node('button')];
  if (!forms.has(form)) forms.set(form, node('form'));
  return [node('button', forms.get(form)), forms.get(form)];
}
const formNode = (form) => path(form)[1];

/** A real action of the user on `form`, as the page script reports it: first the action, then what it submits. */
function act(offers, event, form, password = 'pw') {
  offers.act(event, path(form));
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
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'pw'), null);
  assert.equal(offers.offer({ ...submit, isTrusted: false }, formNode('form'), 'alice', 'pw'), null);
});

test('a held or composing Enter is not an action', () => {
  const { offers } = setup();
  assert.equal(act(offers, { ...enter, repeat: true }, 'form'), null);
  assert.equal(act(offers, { ...enter, isComposing: true }, 'form'), null);
});

test('a submit is offered when a real click in the same form caused it', () => {
  const { offers, clock } = setup();
  offers.act({ ...click }, path('form'));
  clock.time += 2000;
  assert.notEqual(offers.offer({ ...submit }, formNode('form'), 'alice', 'pw'), null);
});

test('one real action offers at most once', () => {
  const { offers } = setup();
  assert.notEqual(act(offers, { ...click }, 'form', 'typed'), null);
  // The page replaces the password and submits again by itself.
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'hashed'), null);
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'other'), null);
});

test('a submit is not offered after a click elsewhere or long ago', () => {
  const { offers, clock } = setup();
  offers.act({ ...click }, path('another form'));
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'pw'), null);
  offers.act({ ...click }, path('form'));
  clock.time += SaveOffer.ACTION_MS + 1;
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'pw'), null);
});

test('one click seen by two listeners offers once', () => {
  const { offers } = setup();
  const event = { ...click };
  // The document's listener sees only the host of a closed shadow root; the root's own listener sees the form.
  offers.act(event, [node('other')]);
  offers.act(event, path('form'));
  assert.notEqual(offers.offer(event, formNode('form'), 'alice', 'typed'), null);
  offers.act(event, path('form'));
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'other'), null);
});

test('the same login is offered again only if the first offer failed', () => {
  const { offers } = setup();
  const answers = [
    [{ ok: true, result: { result: 'saved' } }, false],
    [{ ok: true, result: { result: 'updated' } }, false],
    [{ ok: true, result: { result: 'unchanged' } }, false],
    [{ ok: true, result: { result: 'declined' } }, false],
    // Stopped by the worker while saving is off; offered again once the popup has turned it on.
    [{ ok: true, result: { result: 'never' } }, true],
    [{ ok: true, result: { result: 'never-failed' } }, true],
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

test('a submit is offered when the clicked button is outside every form, or in a component inside one', () => {
  const { offers } = setup();
  offers.act({ ...click }, [node('button'), node('other')]);
  assert.notEqual(offers.offer({ ...submit }, formNode('form'), 'alice', 'outside'), null);

  // <form><x-button>#shadow<button><span></span></button></x-button></form>: no `form` on the inner nodes.
  const inner = node('button');
  assert.equal(offers.act({ ...click }, [node('other'), inner, node('other'), formNode('form')]), inner);
  assert.equal(offers.offer({ ...submit }, formNode('another form'), 'alice', 'elsewhere'), null);
  assert.notEqual(offers.offer({ ...submit }, formNode('form'), 'alice', 'component'), null);
});

test('a click in a field, or on nothing that acts outside a form, is not an action', () => {
  const { offers } = setup();
  offers.act({ ...click }, [node('field'), formNode('form')]);
  offers.act({ ...click }, [node('other')]);
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'pw'), null);
});

test('the click the browser makes for an Enter is not a second action', () => {
  const { offers } = setup();
  assert.notEqual(act(offers, { ...enter }, 'form', 'typed'), null);
  // The page changed the password in its own keydown handler.
  assert.equal(act(offers, { ...click, detail: 0 }, 'form', 'changed'), null);
  assert.equal(offers.offer({ ...submit }, formNode('form'), 'alice', 'changed'), null);
});

test('one event offers once, however many listeners see it', () => {
  const { offers } = setup();
  const event = { ...enter };
  offers.act(event, path('form'));
  assert.notEqual(offers.offer(event, formNode('form'), 'alice', 'typed'), null);
  offers.act(event, path('form'));
  assert.equal(offers.offer(event, formNode('form'), 'alice', 'changed'), null);
});
