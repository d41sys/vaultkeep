import { test } from 'node:test';
import assert from 'node:assert/strict';
import { choicesRequest, passwordChoices, storedChoices } from '../lib/password-choices.js';

const usual = { kind: 'characters', length: 20, symbols: true, lookAlikes: true, words: 6 };

test('a number out of range becomes the nearest in it, and nonsense changes nothing', () => {
  for (const [asked, length] of [[7, 8], [-3, 8], [1e9, 128], [12.4, 12], [NaN, 20], ['12', 20], [Infinity, 20], [undefined, 20]]) {
    assert.equal(passwordChoices({ length: asked }).length, length, String(asked));
  }
  assert.equal(passwordChoices({ words: 1 }).words, 3);
  assert.equal(passwordChoices({ words: 99 }).words, 12);
  for (const broken of [undefined, null, 5, { kind: 'pin', symbols: 0, lookAlikes: 'no' }]) {
    assert.deepEqual(passwordChoices(broken), usual);
  }
});

test('the request holds only what is not usual', () => {
  assert.deepEqual(choicesRequest(usual), { length: undefined, choices: undefined });
  assert.deepEqual(choicesRequest({ ...usual, length: 12 }), { length: 12, choices: undefined });
  assert.deepEqual(choicesRequest({ ...usual, length: 12, symbols: false }), { length: 12, choices: { symbols: false, lookAlikes: true } });
  assert.deepEqual(choicesRequest({ ...usual, length: 12, symbols: false, kind: 'words', words: 4 }), { choices: { words: 4 } });
});

test('choices are kept for the next start of the browser, and a broken store gives the usual ones', async () => {
  const data = {};
  const storage = { get: async (key) => ({ [key]: data[key] }), set: async (values) => { Object.assign(data, structuredClone(values)); } };
  assert.deepEqual(await storedChoices(storage).load(), usual);
  assert.deepEqual(await storedChoices(storage).save({ length: 4, symbols: false }), { ...usual, length: 8, symbols: false });
  // An emptied number field leaves the number as it was.
  await storedChoices(storage).save({ length: null, kind: 'words' });
  assert.deepEqual(await storedChoices(storage).load(), { ...usual, length: 8, symbols: false, kind: 'words' });
  assert.deepEqual(await storedChoices({ get: async () => { throw new Error('broken'); } }).load(), usual);
});
