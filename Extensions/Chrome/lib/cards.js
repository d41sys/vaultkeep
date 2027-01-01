// Finds the fields of a payment form and says what goes into them, on plain field descriptors, with no DOM access, so it
// can be tested under `node --test`. Loaded as a classic content script (exposes globalThis.VaultKeepCards) and as a
// CommonJS module in tests.
//
// A descriptor is that of lib/forms.js. That of a list has the type `select-one` and `options`, as [{ text, value }].

(function (root) {
  'use strict';

  const TEXT_TYPES = new Set(['text', 'tel', 'number', 'password', '']);
  const NUMBER_HINT = /(card|(^|[^a-z])cc|credit|debit).{0,2}(number|num(?![a-z])|no(?![a-z]))|number on (the |your )?card|kartennummer|num[eé]ro.{0,8}(carte|carta)|n[uú]mero.{0,8}(tarjeta|cart[aã]o)|số thẻ|カード番号|卡号|카드.?번호/i;
  /** A card or code of another kind. */
  const OTHER_CARD = /gift|loyalty|member|library|insurance|reward|coupon|voucher|promo|discount|referral|student|identity|id.?card|sim.?card|phone|search|geschenk|gutschein|cadeau|regalo|cupom|vale.?presente|quà tặng|khuyến mãi/i;
  const CODE_HINT = /cv[cvn]2?(?![a-z])|(^|[^a-z])(csc|cid)([^a-z]|$)/i;
  const LOOSE_CODE_HINT = /(security|verification|validation).{0,3}(code|value|number)|card.?code|prüf(ziffer|nummer)|cryptogramme|c[oó]digo.{0,4}segur|mã bảo mật/i;
  const NAME_HINT = /name.{0,4}on.{0,6}card|card.{0,3}(holder|owner)|holder.{0,3}name|(cc|card).?name|karteninhaber|titulaire|titular|titolare|nom.{0,8}carte|(chủ|trên) thẻ/i;
  const EXPIRY_HINT = /exp(ir|[^a-z]|$|m|y|date)|valid.{0,3}(thru|until|to([^a-z]|$))|good.?thru|gültig|ablauf|vencim|caduc|validade|scadenza|hết hạn/i;
  const NOT_EXPIRY_HINT = /birth|dob([^a-z]|$)|issue|start|valid.?from|geburt|naissance|nacimiento|nascimento/i;
  const INSTALMENT_HINT = /instal|parcel|cuota|mensualit|\brate|trả góp|kỳ hạn|\d ?x\b|months/i;
  const MONTH_HINT = /month|monat|mois|tháng|(^|[^a-z])(mm|mes|mês|mese)([^a-z]|$)/i;
  const YEAR_HINT = /year|jahr|ann[eé]e|año|năm|(^|[^a-z])(yy|yyyy|jj|jjjj|aa|aaaa|ano|anno)([^a-z]|$)/i;
  /** What a field that says it is for something else says. */
  const OTHER_PURPOSE = /^(username|email|tel|.*-password|one-time-code|bday.*|.*postal.*|.*address.*|country.*|given-name|family-name|organization)$/;

  const join = (...parts) => parts.filter(Boolean).join(' ');
  const ownHints = (d) => join(d.name, d.id, d.placeholder);
  const hints = (d) => join(ownHints(d), d.ariaLabel, d.label);
  const typeOf = (d) => (d.type || '').toLowerCase();
  const isList = (d) => typeOf(d) === 'select-one';
  const isText = (d) => TEXT_TYPES.has(typeOf(d));
  const tokens = (d) => (d.autocomplete || '').toLowerCase().split(/\s+/);
  const filled = (d) => (d.options ?? []).filter((o) => o.text.trim() || o.value);

  const hasNumber = (text, n) => new RegExp(`(^|\\D)0?${n}(\\D|$)`).test(text);

  /** The options after one that only says what to choose. */
  function choices(d) {
    const options = filled(d);
    return options.length === 13 ? options.slice(1) : options;
  }

  /** Twelve that count from 1 to 12, or are words. Other lists are so too, so it takes more to be that of the expiry. */
  function isMonthList(d) {
    const options = choices(d);
    return options.length === 12 && !INSTALMENT_HINT.test(join(hints(d), options[1].text))
      && (options.every((o, i) => hasNumber(o.text, i + 1)) || !options.some((o) => /\d/.test(o.text)));
  }

  function isYearList(d) {
    const years = filled(d).map((o) => o.text.trim()).filter((t) => /^(20)?\d\d$/.test(t));
    return years.length >= 3 && !filled(d).some((o) => /^19\d\d$|^0?1$/.test(o.text.trim()));
  }

  /** Whether the field says so itself: twelve numbers after a year may as well be instalments. */
  const saysMonth = (d) => MONTH_HINT.test(hints(d)) || EXPIRY_HINT.test(hints(d));

  /** 'month', 'year' or 'expiry', which is both in one; undefined for a field that is no part of the expiry date. */
  function expiryPart(d) {
    if (NOT_EXPIRY_HINT.test(hints(d))) return undefined;
    if (isList(d)) return isMonthList(d) ? 'month' : isYearList(d) ? 'year' : undefined;
    if (typeOf(d) === 'month') return EXPIRY_HINT.test(hints(d)) ? 'expiry' : undefined;
    if (!isText(d)) return undefined;
    // Two fields often share a label that names both, so what a field says of itself goes first.
    for (const text of [ownHints(d), hints(d)]) {
      const month = MONTH_HINT.test(text), year = YEAR_HINT.test(text);
      if (month && year) return 'expiry';
      if (month) return 'month';
      if (year) return 'year';
    }
    return EXPIRY_HINT.test(hints(d)) ? 'expiry' : undefined;
  }

  /**
   * The fields of the card in one form, as indices into `fields` (in document order, -1 for one that is not there):
   * { number, name, expiry, month, year, code }. Null if the form asks for no card number. What a page says with
   * `autocomplete` goes before labels. A number known only by its label counts beside an expiry date: without one it may
   * be what a bank has its customers sign in with. Hidden fields are ignored.
   */
  function classify(fields) {
    const visible = fields.map((d, i) => ({ d, i })).filter(({ d }) => d.visible !== false);
    const taken = new Set();
    const take = (found) => { if (found) taken.add(found.i); return found ? found.i : -1; };
    const byToken = (token, fits = () => true) => take(visible.find(({ d, i }) => !taken.has(i) && tokens(d).includes(token) && fits(d)));
    const unnamed = visible.filter(({ d }) => !tokens(d).some((t) => t.startsWith('cc-') || OTHER_PURPOSE.test(t)));
    const byHint = (fits) => take(unnamed.find(({ d, i }) => !taken.has(i) && fits(d)));
    // Not one box of four.
    const holdsNumber = (d) => isText(d) && !(d.maxLength > 0 && d.maxLength < 12);

    let number = byToken('cc-number', holdsNumber);
    const isNamed = number >= 0;
    if (!isNamed) number = byHint((d) => holdsNumber(d) && NUMBER_HINT.test(hints(d)) && !OTHER_CARD.test(hints(d)));
    if (number < 0) return null;

    let code = byToken('cc-csc', isText);
    for (const hint of [CODE_HINT, LOOSE_CODE_HINT]) {
      if (code < 0) code = byHint((d) => isText(d) && hint.test(hints(d)) && !OTHER_CARD.test(hints(d)));
    }
    let expiry = byToken('cc-exp');
    let month = expiry < 0 ? byToken('cc-exp-month') : -1;
    let year = expiry < 0 ? byToken('cc-exp-year') : -1;
    if ((month < 0) !== (year < 0)) {
      // The page named only one of the two: the other is right beside it, in the usual order if both sides fit.
      const at = visible.findIndex(({ i }) => i === Math.max(month, year));
      const isFree = (field) => field && !taken.has(field.i) && unnamed.includes(field);
      const isPart = (field, part) => isFree(field) && expiryPart(field.d) === part;
      const before = visible[at - 1], after = visible[at + 1];
      if (month < 0) {
        month = take(isPart(before, 'month') ? before : isPart(after, 'month') && saysMonth(after.d) ? after : undefined);
      } else {
        year = take([after, before].find((field) => isPart(field, 'year')));
      }
    }
    if (expiry < 0 && month < 0 && year < 0) {
      // Those after the number: a date before it is about something else.
      const after = unnamed.filter(({ i }) => i > number && !taken.has(i)).map((field) => ({
        ...field, part: expiryPart(field.d), isNamed: EXPIRY_HINT.test(hints(field.d)),
      }));
      const is = (part) => (field) => field.part === part && field.isNamed;
      // Side by side, each says what the other is. Otherwise a list of twelve may be one of states or of instalments.
      const pair = (fits) => {
        const beside = after.slice(1).map((b, k) => [after[k], b]).filter(([a, b]) => fits(a, b));
        const found = beside.find(([a, b]) => a.part === 'month' && b.part === 'year')
          // Only then the other way round: between two dates, the year of one stands before the month of the next.
          ?? beside.find(([a, b]) => a.part === 'year' && b.part === 'month' && saysMonth(b.d))?.reverse();
        return found?.map(take);
      };
      [month, year] = pair((a, b) => a.isNamed || b.isNamed) ?? [-1, -1];
      if (month < 0) expiry = take(after.find(is('expiry')));
      if (month < 0 && expiry < 0) [month, year] = pair(() => true) ?? [take(after.find(is('month'))), take(after.find(is('year')))];
      if (month < 0 && expiry < 0) expiry = take(after.find(({ part }) => part === 'expiry'));
    }
    let name = byToken('cc-name', isText);
    if (name < 0) name = byHint((d) => isText(d) && NAME_HINT.test(hints(d)));
    if (!isNamed && expiry < 0 && month < 0) return null;
    return { number, name, expiry, month, year, code };
  }

  /** `month` (two digits) and `year` (four) as the field shows that it wants them. */
  function expiryText(d, month, year) {
    if (typeOf(d) === 'month') return `${year}-${month}`;
    const shown = join(d.placeholder, d.ariaLabel, d.label).match(/mm(\s*[/.–-]?\s*)(yyyy|yy|jjjj|jj|aaaa|aa)/i);
    if (shown) {
      const text = month + shown[1] + (shown[2].length === 4 ? year : year.slice(2));
      return d.maxLength > 0 && text.length > d.maxLength ? text.replace(/\s/g, '') : text;
    }
    if (d.maxLength === 4) return month + year.slice(2);
    if (d.maxLength === 6) return month + year;
    return `${month}/${d.maxLength === 7 ? year : year.slice(2)}`;
  }

  function yearText(d, year) {
    const isShort = d.maxLength === 2 || (!/yyyy|jjjj|aaaa/i.test(hints(d)) && /(^|[^a-z])(yy|jj|aa)([^a-z]|$)/i.test(hints(d)));
    return isShort ? year.slice(2) : year;
  }

  /** The index of the option for `month`. The value goes last, and only where its place does not say it: some count from 0. */
  function monthOption(d, month, language) {
    const n = Number(month);
    const names = [language, 'en'].flatMap((locale) => ['long', 'short'].map((style) => {
      try {
        return new Intl.DateTimeFormat(locale, { month: style, timeZone: 'UTC' }).format(Date.UTC(2001, n - 1)).toLowerCase();
      } catch {
        return undefined; // The page's `lang` is no language.
      }
    })).filter(Boolean);
    const all = choices(d);
    for (const rule of [
      (o) => hasNumber(o.text, n),
      (o) => names.includes(o.text.trim().toLowerCase()),
      (o) => (all.length === 12 ? o === all[n - 1] : hasNumber(o.value, n)),
    ]) {
      const index = d.options.findIndex(rule);
      if (index >= 0) return index;
    }
    return -1;
  }

  function yearOption(d, year) {
    const short = year.slice(2);
    for (const key of ['text', 'value']) {
      const index = d.options.findIndex((o) => [year, short, `'${short}`].includes(String(o[key]).trim()));
      if (index >= 0) return index;
    }
    return -1;
  }

  /**
   * What filling writes, from what `classify` found: [index, { value }] for a text field and [index, { option }] for a
   * list. `card`: { number, holder?, month?, year?, code? }. What the card does not have is left as it is.
   */
  function values(fields, found, card, language = 'en') {
    const out = [];
    const put = (index, write) => { if (index >= 0 && write) out.push([index, write]); };
    const text = (value) => value && { value };
    put(found.number, text(card.number));
    put(found.name, text(card.holder));
    if (card.month && card.year) {
      const choose = (index, option, value) => {
        const d = fields[index];
        if (!d) return;
        if (!isList(d)) return put(index, { value: value(d) });
        const chosen = option(d);
        if (chosen >= 0) put(index, { option: chosen });
      };
      choose(found.expiry, () => -1, (d) => expiryText(d, card.month, card.year));
      choose(found.month, (d) => monthOption(d, card.month, language), () => card.month);
      choose(found.year, (d) => yearOption(d, card.year), (d) => yearText(d, card.year));
    }
    put(found.code, text(card.code));
    return out;
  }

  const api = { classify, values };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepCards = api;
})(globalThis);
