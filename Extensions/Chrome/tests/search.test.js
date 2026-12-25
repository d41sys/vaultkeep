import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { matches, searchWords } from '../lib/search.js';

// Also read by TextSearchTests in Tests/VaultCoreTests.
const cases = JSON.parse(readFileSync(new URL('../../../Tests/search-cases.json', import.meta.url), 'utf8'));

for (const c of cases) {
  test(`${JSON.stringify(c.query)} ${c.matches ? 'finds' : 'does not find'} ${JSON.stringify([c.title, c.username])}`, () => {
    assert.equal(matches(searchWords(c.query), [c.title, c.username]), c.matches);
  });
}
