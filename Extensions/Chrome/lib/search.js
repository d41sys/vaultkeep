// Search in the popup. Folds and splits text as `SearchQuery` in Sources/VaultCore does; Tests/search-cases.json holds
// the two to the same answers.

/** Lower case without accents, the same whatever the browser's language: "Đà Nẵng" is "da nang". */
function fold(text) {
  return text.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '')
    .replaceAll('đ', 'd') // A letter of its own, not a "d" with a mark.
    .replaceAll('ς', 'σ') // How toLowerCase writes a Σ that ends a word.
    .replaceAll('ß', 'ss');
}

/** The words of a search. A word of nothing but marks stays as it is, which no folded text contains. */
export function searchWords(query) {
  return query.split(/\p{White_Space}+/u).filter(Boolean).map((word) => fold(word) || word);
}

/** Whether every one of `words` is somewhere in `fields`, each in any of them. */
export function matches(words, fields) {
  // No word has a line break in it, so none is found across two fields.
  const text = fold(fields.join('\n'));
  return words.every((word) => text.includes(word));
}
