// What the user wants of the passwords that "Generate password" in the popup makes. chrome.storage.local keeps these
// choices, and never a password.

const KEY = 'passwordChoices';

/** What the app makes without being told anything. */
const USUAL = { kind: 'characters', length: 20, symbols: true, lookAlikes: true, words: 6 };

/** `value` within what the app takes; what it does not say, or says wrongly, is as `before`. */
export function passwordChoices(value, before = USUAL) {
  const number = (name, min, max) => (Number.isFinite(value?.[name])
    ? Math.min(Math.max(Math.round(value[name]), min), max) : before[name]);
  const flag = (name) => (typeof value?.[name] === 'boolean' ? value[name] : before[name]);
  return {
    kind: ['characters', 'words'].includes(value?.kind) ? value.kind : before.kind,
    length: number('length', 8, 128),
    symbols: flag('symbols'),
    lookAlikes: flag('lookAlikes'),
    words: number('words', 3, 12),
  };
}

/** The part of the request to the app. What is usual is left out, so an app that knows no choices does all it can. */
export function choicesRequest({ kind, length, symbols, lookAlikes, words }) {
  if (kind === 'words') return { choices: { words } };
  return {
    length: length === USUAL.length ? undefined : length,
    choices: symbols && lookAlikes ? undefined : { symbols, lookAlikes },
  };
}

export function storedChoices(storage) {
  const load = async () => {
    try {
      return passwordChoices((await storage.get(KEY))[KEY]);
    } catch {
      return passwordChoices();
    }
  };
  return {
    load,
    /** Resolves to what was stored of `value`. */
    async save(value) {
      const choices = passwordChoices(value, await load());
      await storage.set({ [KEY]: choices });
      return choices;
    },
  };
}
