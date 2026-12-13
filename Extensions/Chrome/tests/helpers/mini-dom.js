// Zero-dependency DOM, Shadow DOM, Popover top-layer, CSSOM, and fake-timer harness
// for running unmodified content.js and popup.js inside isolated node:vm contexts.

import fs from 'node:fs';
import vm from 'node:vm';

const VOID_TAGS = new Set([
  'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
  'link', 'meta', 'param', 'source', 'track', 'wbr',
]);

const RAW_TEXT_TAGS = new Set(['style', 'script']);

function decodeEntities(text) {
  return text.replace(/&(amp|lt|gt|quot|apos|hellip|#39|#\d+|#x[0-9a-f]+);/gi, (m, code) => {
    const lower = code.toLowerCase();
    if (lower === 'amp') return '&';
    if (lower === 'lt') return '<';
    if (lower === 'gt') return '>';
    if (lower === 'quot') return '"';
    if (lower === 'apos' || lower === '#39') return "'";
    if (lower === 'hellip') return '…';
    if (lower.startsWith('#x')) return String.fromCodePoint(parseInt(lower.slice(2), 16));
    if (lower.startsWith('#')) return String.fromCodePoint(parseInt(lower.slice(1), 10));
    return m;
  });
}

function camelCaseCSSProp(prop) {
  const trimmed = prop.trim().toLowerCase();
  if (trimmed.startsWith('-webkit-')) {
    return 'webkit' + trimmed.slice(8).replace(/(^|-)([a-z])/g, (_, _d, ch) => ch.toUpperCase());
  }
  return trimmed.replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
}

function kebabCaseCSSProp(prop) {
  if (prop.startsWith('webkit')) {
    return '-webkit-' + prop.slice(6).replace(/[A-Z]/g, (m) => `-${m.toLowerCase()}`).replace(/^-/, '');
  }
  return prop.replace(/[A-Z]/g, (m) => `-${m.toLowerCase()}`);
}

function stripImportant(value) {
  return String(value ?? '').replace(/\s*!important\s*$/i, '').trim();
}

function parsePx(value, fallback) {
  if (typeof value === 'number' && Number.isFinite(value)) return value;
  if (typeof value !== 'string') return fallback;
  const trimmed = value.trim();
  if (!trimmed || trimmed === 'auto') return fallback;
  const n = parseFloat(trimmed);
  return Number.isFinite(n) ? n : fallback;
}

export function createFakeClock(start = 1000) {
  let now = start;
  let nextId = 1;
  const timers = new Map();

  function setTimeout(fn, delay = 0, ...args) {
    const id = nextId++;
    const ms = Math.max(0, Number(delay) || 0);
    timers.set(id, { id, fn, args, due: now + ms });
    return id;
  }

  function clearTimeout(id) {
    timers.delete(id);
  }

  function advanceTime(ms) {
    const target = now + Math.max(0, Number(ms) || 0);
    while (true) {
      let earliest = null;
      for (const t of timers.values()) {
        if (t.due <= target && (!earliest || t.due < earliest.due || (t.due === earliest.due && t.id < earliest.id))) {
          earliest = t;
        }
      }
      if (!earliest) break;
      timers.delete(earliest.id);
      now = earliest.due;
      earliest.fn(...earliest.args);
    }
    now = target;
  }

  return {
    now: () => now,
    setNow: (t) => { now = t; },
    setTimeout,
    clearTimeout,
    advanceTime,
    pendingCount: () => timers.size,
    performance: { now: () => now },
  };
}

export async function flushMicrotasks(rounds = 3) {
  for (let i = 0; i < rounds; i++) {
    await new Promise((resolve) => setImmediate(resolve));
  }
}

function parseSelectorCompound(compound) {
  const part = { tag: null, id: null, classes: [], attrs: [], pseudos: [] };
  let rest = compound.trim();
  if (!rest) return null;
  if (rest === '*') return part;

  const tagMatch = rest.match(/^([a-zA-Z*][a-zA-Z0-9_-]*)/);
  if (tagMatch) {
    if (tagMatch[1] !== '*') part.tag = tagMatch[1].toUpperCase();
    rest = rest.slice(tagMatch[0].length);
  }

  while (rest.length > 0) {
    if (rest[0] === '#') {
      const m = rest.match(/^#([a-zA-Z0-9_-]+)/);
      if (!m) break;
      part.id = m[1];
      rest = rest.slice(m[0].length);
    } else if (rest[0] === '.') {
      const m = rest.match(/^\.([a-zA-Z0-9_-]+)/);
      if (!m) break;
      part.classes.push(m[1]);
      rest = rest.slice(m[0].length);
    } else if (rest[0] === '[') {
      const m = rest.match(/^\[([^\s=\]]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]/);
      if (!m) break;
      const val = m[2] ?? m[3] ?? m[4] ?? null;
      part.attrs.push({ name: m[1].toLowerCase(), value: val });
      rest = rest.slice(m[0].length);
    } else if (rest[0] === ':') {
      const m = rest.match(/^:([a-zA-Z0-9_-]+)/);
      if (!m) break;
      part.pseudos.push(m[1].toLowerCase());
      rest = rest.slice(m[0].length);
    } else {
      break;
    }
  }
  return part;
}

function matchesCompound(el, part, doc) {
  if (!part || el.nodeType !== 1) return false;
  if (part.tag && el.tagName !== part.tag) return false;
  if (part.id && el.id !== part.id) return false;
  for (const cls of part.classes) {
    if (!el.classList.contains(cls)) return false;
  }
  for (const attr of part.attrs) {
    if (!el.hasAttribute(attr.name)) {
      if (attr.name === 'type' && attr.value !== null && el.type === attr.value.toLowerCase()) continue;
      return false;
    }
    if (attr.value !== null) {
      const actual = el.getAttribute(attr.name);
      if (attr.name === 'type') {
        if ((actual || '').toLowerCase() !== attr.value.toLowerCase()) return false;
      } else if (actual !== attr.value) {
        return false;
      }
    }
  }
  for (const pseudo of part.pseudos) {
    if (pseudo === 'popover-open') {
      if (!el._popoverOpen) return false;
    } else if (pseudo === 'modal') {
      if (!(el.tagName === 'DIALOG' && el._modalOpen)) return false;
    } else if (pseudo === 'focus') {
      if (doc.activeElement !== el) return false;
    } else {
      return false;
    }
  }
  return true;
}

function tokenizeSelector(single) {
  const tokens = [];
  let i = 0;
  const s = single.trim();
  while (i < s.length) {
    while (i < s.length && /\s/.test(s[i])) i++;
    if (i >= s.length) break;
    if (s[i] === '>') {
      tokens.push({ combinator: '>' });
      i++;
      continue;
    }
    let start = i;
    let inBracket = false;
    let quote = null;
    while (i < s.length) {
      const ch = s[i];
      if (quote) {
        if (ch === quote) quote = null;
      } else if (ch === '"' || ch === "'") {
        quote = ch;
      } else if (ch === '[') {
        inBracket = true;
      } else if (ch === ']') {
        inBracket = false;
      } else if (!inBracket && (/\s/.test(ch) || ch === '>')) {
        break;
      }
      i++;
    }
    const compound = parseSelectorCompound(s.slice(start, i));
    if (tokens.length > 0 && !tokens[tokens.length - 1].combinator) {
      tokens.push({ combinator: ' ' });
    }
    tokens.push({ compound });
  }
  return tokens;
}

function matchesSingleSelector(el, single, doc) {
  const tokens = tokenizeSelector(single);
  if (tokens.length === 0) return false;
  let idx = tokens.length - 1;
  if (!tokens[idx].compound || !matchesCompound(el, tokens[idx].compound, doc)) return false;
  let cur = el;
  idx--;
  while (idx >= 0) {
    const comb = tokens[idx].combinator;
    idx--;
    const targetPart = tokens[idx]?.compound;
    idx--;
    if (comb === '>') {
      cur = cur.parentElement;
      if (!cur || !matchesCompound(cur, targetPart, doc)) return false;
    } else {
      let found = null;
      let p = cur.parentElement;
      while (p) {
        if (matchesCompound(p, targetPart, doc)) {
          found = p;
          break;
        }
        p = p.parentElement;
      }
      if (!found) return false;
      cur = found;
    }
  }
  return true;
}

function matchesSelectorList(el, selector, doc) {
  return selector.split(',').some((part) => matchesSingleSelector(el, part, doc));
}

export function createEnvironment(options = {}) {
  const url = options.url ?? 'https://example.com/login';
  const topUrl = options.topUrl ?? url;
  const parsedUrl = new URL(url);
  const parsedTopUrl = new URL(topUrl);
  const clock = createFakeClock(options.startTime ?? 1000);
  const innerWidth = options.innerWidth ?? 1280;
  const innerHeight = options.innerHeight ?? 800;

  const observerRegistry = new Set();
  const clipboardWrites = [];
  let windowClosed = false;

  function notifyObservers(target, record) {
    for (const obs of observerRegistry) {
      obs._consider(target, record);
    }
  }

  class Event {
    constructor(type, init = {}) {
      this.type = String(type);
      this.bubbles = Boolean(init.bubbles);
      this.cancelable = Boolean(init.cancelable);
      this.composed = Boolean(init.composed);
      this.isTrusted = Boolean(init.isTrusted);
      this.newState = init.newState;
      this.oldState = init.oldState;
      this.defaultPrevented = false;
      this.target = null;
      this.currentTarget = null;
      this.eventPhase = 0;
      this._stopped = false;
      this._immediateStopped = false;
      this._path = [];
    }

    preventDefault() {
      if (this.cancelable) this.defaultPrevented = true;
    }

    stopPropagation() {
      this._stopped = true;
    }

    stopImmediatePropagation() {
      this._stopped = true;
      this._immediateStopped = true;
    }

    composedPath() {
      return [...this._path];
    }
  }

  class InputEvent extends Event {
    constructor(type, init = {}) {
      super(type, { composed: true, ...init });
      this.inputType = init.inputType ?? '';
      this.data = init.data ?? null;
    }
  }

  class MouseEvent extends Event {
    constructor(type, init = {}) {
      super(type, { composed: true, ...init });
      this.clientX = init.clientX ?? 0;
      this.clientY = init.clientY ?? 0;
      this.button = init.button ?? 0;
    }
  }

  class KeyboardEvent extends Event {
    constructor(type, init = {}) {
      super(type, { composed: true, ...init });
      this.key = init.key ?? '';
      this.code = init.code ?? '';
    }
  }

  class EventTarget {
    constructor() {
      this._listeners = new Map();
    }

    addEventListener(type, listener, optionsOrCapture = false) {
      if (typeof listener !== 'function') return;
      const capture = typeof optionsOrCapture === 'boolean' ? optionsOrCapture : Boolean(optionsOrCapture?.capture);
      const once = typeof optionsOrCapture === 'object' ? Boolean(optionsOrCapture?.once) : false;
      let list = this._listeners.get(type);
      if (!list) {
        list = [];
        this._listeners.set(type, list);
      }
      if (!list.some((l) => l.listener === listener && l.capture === capture)) {
        list.push({ listener, capture, once });
      }
    }

    removeEventListener(type, listener, optionsOrCapture = false) {
      const capture = typeof optionsOrCapture === 'boolean' ? optionsOrCapture : Boolean(optionsOrCapture?.capture);
      const list = this._listeners.get(type);
      if (!list) return;
      this._listeners.set(type, list.filter((l) => !(l.listener === listener && l.capture === capture)));
    }

    _invokeListeners(event, capturePhase) {
      const list = this._listeners.get(event.type);
      if (!list || list.length === 0) return;
      for (const entry of [...list]) {
        if (event._immediateStopped) break;
        if (capturePhase !== null && entry.capture !== capturePhase) continue;
        if (entry.once) this.removeEventListener(event.type, entry.listener, entry.capture);
        event.currentTarget = this;
        entry.listener.call(this, event);
      }
    }

    dispatchEvent(event) {
      const path = [];
      let cur = this;
      while (cur) {
        path.push(cur);
        if (cur.parentNode) {
          cur = cur.parentNode;
        } else if (cur instanceof ShadowRoot && event.composed) {
          cur = cur.host;
        } else if (cur === document) {
          cur = windowObj;
        } else {
          cur = null;
        }
      }

      event.target = this;
      event._path = path;

      // Capture phase (outermost -> parent)
      event.eventPhase = 1;
      for (let i = path.length - 1; i >= 1; i--) {
        if (event._stopped) break;
        path[i]._invokeListeners(event, true);
      }

      // Target phase
      if (!event._stopped) {
        event.eventPhase = 2;
        this._invokeListeners(event, null);
      }

      // Bubble phase (parent -> outermost)
      if (event.bubbles && !event._stopped) {
        event.eventPhase = 3;
        for (let i = 1; i < path.length; i++) {
          if (event._stopped) break;
          path[i]._invokeListeners(event, false);
        }
      }

      event.currentTarget = null;
      event.eventPhase = 0;
      return !event.defaultPrevented;
    }
  }

  class Node extends EventTarget {
    constructor(nodeType, ownerDocument) {
      super();
      this.nodeType = nodeType;
      this.ownerDocument = ownerDocument;
      this.parentNode = null;
      this.childNodes = [];
    }

    get parentElement() {
      return this.parentNode instanceof Element ? this.parentNode : null;
    }

    get children() {
      return this.childNodes.filter((n) => n instanceof Element);
    }

    get firstChild() {
      return this.childNodes[0] ?? null;
    }

    get firstElementChild() {
      return this.children[0] ?? null;
    }

    get isConnected() {
      let cur = this;
      while (cur) {
        if (cur === document) return true;
        if (cur.parentNode) cur = cur.parentNode;
        else if (cur instanceof ShadowRoot) cur = cur.host;
        else return false;
      }
      return false;
    }

    getRootNode() {
      let cur = this;
      while (cur.parentNode) cur = cur.parentNode;
      return cur;
    }

    contains(other) {
      let cur = other;
      while (cur) {
        if (cur === this) return true;
        cur = cur.parentNode;
      }
      return false;
    }

    appendChild(child) {
      if (typeof child === 'string') child = new Text(child, document);
      if (child.parentNode) child.parentNode.removeChild(child);
      child.parentNode = this;
      this.childNodes.push(child);
      notifyObservers(this, { type: 'childList', target: this, addedNodes: [child], removedNodes: [] });
      return child;
    }

    removeChild(child) {
      const idx = this.childNodes.indexOf(child);
      if (idx === -1) return child;
      this.childNodes.splice(idx, 1);
      child.parentNode = null;
      notifyObservers(this, { type: 'childList', target: this, addedNodes: [], removedNodes: [child] });
      return child;
    }

    remove() {
      if (this.parentNode) this.parentNode.removeChild(this);
    }

    append(...nodes) {
      for (const n of nodes) {
        this.appendChild(typeof n === 'string' ? new Text(n, document) : n);
      }
    }

    replaceChildren(...nodes) {
      const removed = [...this.childNodes];
      for (const child of removed) child.parentNode = null;
      this.childNodes = [];
      if (removed.length) {
        notifyObservers(this, { type: 'childList', target: this, addedNodes: [], removedNodes: removed });
      }
      this.append(...nodes);
    }

    get textContent() {
      return this.childNodes.map((n) => n.textContent).join('');
    }

    set textContent(value) {
      const str = value == null ? '' : String(value);
      if (str === '') this.replaceChildren();
      else this.replaceChildren(new Text(str, document));
    }

    querySelectorAll(selector) {
      const out = [];
      const walk = (node) => {
        for (const child of node.childNodes) {
          if (child instanceof Element) {
            if (matchesSelectorList(child, selector, document)) out.push(child);
            walk(child);
          }
        }
      };
      walk(this);
      return out;
    }

    querySelector(selector) {
      return this.querySelectorAll(selector)[0] ?? null;
    }

    getElementById(id) {
      const target = String(id);
      const walk = (node) => {
        for (const child of node.childNodes) {
          if (child instanceof Element) {
            if (child.id === target) return child;
            const nested = walk(child);
            if (nested) return nested;
          }
        }
        return null;
      };
      return walk(this);
    }
  }

  class Text extends Node {
    constructor(data, ownerDocument) {
      super(3, ownerDocument);
      this._data = String(data ?? '');
    }

    get textContent() {
      return this._data;
    }

    set textContent(value) {
      this._data = String(value ?? '');
    }
  }

  function createStyleProxy(el) {
    const store = Object.create(null);

    function applyCssText(css) {
      for (const key of Object.keys(store)) delete store[key];
      const decls = String(css ?? '').split(';');
      for (const decl of decls) {
        const colon = decl.indexOf(':');
        if (colon === -1) continue;
        const rawProp = decl.slice(0, colon).trim().toLowerCase();
        const rawVal = stripImportant(decl.slice(colon + 1));
        if (!rawProp || !rawVal) continue;
        if (rawProp === 'all' && rawVal === 'initial') {
          for (const key of Object.keys(store)) delete store[key];
          continue;
        }
        store[camelCaseCSSProp(rawProp)] = rawVal;
      }
      notifyObservers(el, { type: 'attributes', attributeName: 'style', target: el });
    }

    return new Proxy(store, {
      get(target, prop) {
        if (prop === 'cssText') {
          return Object.entries(target).map(([k, v]) => `${kebabCaseCSSProp(k)}: ${v};`).join(' ');
        }
        if (prop === 'getPropertyValue') {
          return (name) => target[camelCaseCSSProp(name)] ?? '';
        }
        if (prop === 'setProperty') {
          return (name, value) => {
            target[camelCaseCSSProp(name)] = stripImportant(value);
            notifyObservers(el, { type: 'attributes', attributeName: 'style', target: el });
          };
        }
        return target[prop] ?? '';
      },
      set(target, prop, value) {
        if (prop === 'cssText') {
          applyCssText(value);
          return true;
        }
        const cleaned = stripImportant(value);
        if (cleaned === '') delete target[prop];
        else target[prop] = cleaned;
        notifyObservers(el, { type: 'attributes', attributeName: 'style', target: el });
        return true;
      },
    });
  }

  function createClassList(el) {
    const tokens = () => (el.getAttribute('class') || '').trim().split(/\s+/).filter(Boolean);
    return {
      contains: (cls) => tokens().includes(cls),
      add: (...cls) => {
        const set = new Set(tokens());
        for (const c of cls) set.add(c);
        el.setAttribute('class', [...set].join(' '));
      },
      remove: (...cls) => {
        const set = new Set(tokens());
        for (const c of cls) set.delete(c);
        el.setAttribute('class', [...set].join(' '));
      },
      toggle: (cls, force) => {
        const has = tokens().includes(cls);
        const shouldAdd = force !== undefined ? Boolean(force) : !has;
        if (shouldAdd) el.classList.add(cls);
        else el.classList.remove(cls);
        return shouldAdd;
      },
    };
  }

  class Element extends Node {
    constructor(tagName, ownerDocument) {
      super(1, ownerDocument);
      this.tagName = tagName.toUpperCase();
      this.localName = tagName.toLowerCase();
      this._attrs = new Map();
      this._shadowRoot = null;
      this.shadowRoot = null;
      this._popoverOpen = false;
      this._modalOpen = false;
      this._rect = null;
      this.style = createStyleProxy(this);
      this.classList = createClassList(this);
    }

    getAttribute(name) {
      const key = String(name).toLowerCase();
      return this._attrs.has(key) ? this._attrs.get(key) : null;
    }

    setAttribute(name, value) {
      const key = String(name).toLowerCase();
      const str = String(value);
      this._attrs.set(key, str);
      if (key === 'style') this.style.cssText = str;
      notifyObservers(this, { type: 'attributes', attributeName: key, target: this });
    }

    removeAttribute(name) {
      const key = String(name).toLowerCase();
      if (!this._attrs.has(key)) return;
      this._attrs.delete(key);
      notifyObservers(this, { type: 'attributes', attributeName: key, target: this });
    }

    hasAttribute(name) {
      return this._attrs.has(String(name).toLowerCase());
    }

    get id() { return this.getAttribute('id') || ''; }
    set id(v) { this.setAttribute('id', v); }

    get className() { return this.getAttribute('class') || ''; }
    set className(v) { this.setAttribute('class', v); }

    get hidden() { return this.hasAttribute('hidden'); }
    set hidden(v) {
      if (v) this.setAttribute('hidden', '');
      else this.removeAttribute('hidden');
    }

    get name() { return this.getAttribute('name') || ''; }
    set name(v) { this.setAttribute('name', v); }

    get form() {
      let cur = this.parentElement;
      while (cur) {
        if (cur.tagName === 'FORM') return cur;
        cur = cur.parentElement;
      }
      return null;
    }

    matches(selector) {
      return matchesSelectorList(this, selector, document);
    }

    closest(selector) {
      let cur = this;
      while (cur) {
        if (cur instanceof Element && cur.matches(selector)) return cur;
        cur = cur.parentElement;
      }
      return null;
    }

    attachShadow({ mode }) {
      const shadow = new ShadowRoot(this, mode, document);
      this._shadowRoot = shadow;
      this.shadowRoot = mode === 'open' ? shadow : null;
      return shadow;
    }

    set innerHTML(html) {
      this.replaceChildren();
      parseHTMLInto(html, this, document);
    }

    getBoundingClientRect() {
      if (!this.isConnected || this.hidden || getComputedStyle(this).display === 'none') {
        return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
      }
      if (this._rect) {
        const { left, top, width, height } = this._rect;
        return { left, top, width, height, right: left + width, bottom: top + height };
      }
      if (this.classList.contains('icon')) {
        const left = parsePx(this.style.left, 0);
        const top = parsePx(this.style.top, 0);
        const width = parsePx(this.style.width, 20);
        const height = parsePx(this.style.height, 20);
        return { left, top, width, height, right: left + width, bottom: top + height };
      }
      if (this.classList.contains('menu')) {
        const left = parsePx(this.style.left, 4);
        const width = parsePx(this.style.width, 240);
        const count = Math.max(1, this.children.length);
        const maxH = parsePx(this.style.maxHeight, 280);
        const height = Math.max(24, Math.min(maxH, count * 36 + 8));
        let top;
        if (this.style.top && this.style.top !== 'auto') {
          top = parsePx(this.style.top, 0);
        } else if (this.style.bottom && this.style.bottom !== 'auto') {
          top = innerHeight - parsePx(this.style.bottom, 0) - height;
        } else {
          top = 0;
        }
        return { left, top, width, height, right: left + width, bottom: top + height };
      }
      if (this.classList.contains('item')) {
        const menu = this.closest('.menu');
        if (menu) {
          const mr = menu.getBoundingClientRect();
          const li = this.parentElement;
          const idx = Math.max(0, menu.children.indexOf(li));
          const left = mr.left + 4;
          const width = Math.max(20, mr.width - 8);
          const top = mr.top + 4 + idx * 36;
          const height = 32;
          return { left, top, width, height, right: left + width, bottom: top + height };
        }
      }
      const left = parsePx(this.style.left, 40);
      const top = parsePx(this.style.top, 80);
      const width = parsePx(this.style.width, 240);
      const height = parsePx(this.style.height, 32);
      return { left, top, width, height, right: left + width, bottom: top + height };
    }

    get offsetWidth() {
      return Math.round(this.getBoundingClientRect().width);
    }

    get offsetHeight() {
      return Math.round(this.getBoundingClientRect().height);
    }

    focus() {
      const prev = document.activeElement;
      if (prev === this) return;
      document.activeElement = this;
      if (prev && prev instanceof Element) {
        prev.dispatchEvent(new Event('focusout', { bubbles: true, composed: true }));
      }
      this.dispatchEvent(new Event('focusin', { bubbles: true, composed: true }));
    }

    blur() {
      if (document.activeElement !== this) return;
      document.activeElement = document.body ?? document.documentElement;
      this.dispatchEvent(new Event('focusout', { bubbles: true, composed: true }));
    }
  }

  class HTMLElement extends Element {
    showPopover() {
      this._popoverOpen = true;
      this.dispatchEvent(new Event('toggle', { bubbles: false, composed: true, newState: 'open', oldState: 'closed' }));
    }

    hidePopover() {
      this._popoverOpen = false;
      this.dispatchEvent(new Event('toggle', { bubbles: false, composed: true, newState: 'closed', oldState: 'open' }));
    }
  }

  class HTMLInputElement extends HTMLElement {
    constructor(ownerDocument) {
      super('input', ownerDocument);
      this._value = '';
    }

    get type() {
      return (this.getAttribute('type') || 'text').toLowerCase();
    }
    set type(v) { this.setAttribute('type', String(v).toLowerCase()); }

    get placeholder() { return this.getAttribute('placeholder') || ''; }
    set placeholder(v) { this.setAttribute('placeholder', v); }

    get inputMode() { return this.getAttribute('inputmode') || ''; }
    set inputMode(v) { this.setAttribute('inputmode', v); }

    get disabled() { return this.hasAttribute('disabled'); }
    set disabled(v) {
      if (v) this.setAttribute('disabled', '');
      else this.removeAttribute('disabled');
    }

    get readOnly() { return this.hasAttribute('readonly'); }
    set readOnly(v) {
      if (v) this.setAttribute('readonly', '');
      else this.removeAttribute('readonly');
    }

    get maxLength() {
      const raw = this.getAttribute('maxlength');
      if (raw === null || raw === '') return -1;
      const n = Number.parseInt(raw, 10);
      return Number.isNaN(n) || n < 0 ? -1 : n;
    }
    set maxLength(v) {
      if (v < 0) this.removeAttribute('maxlength');
      else this.setAttribute('maxlength', String(v));
    }

    get labels() {
      const found = [];
      let cur = this.parentElement;
      while (cur) {
        if (cur.tagName === 'LABEL') found.push(cur);
        cur = cur.parentElement;
      }
      if (this.id) {
        const root = this.getRootNode();
        for (const label of root.querySelectorAll('label')) {
          if (label.getAttribute('for') === this.id && !found.includes(label)) found.push(label);
        }
      }
      return found;
    }

    setAttribute(name, value) {
      super.setAttribute(name, value);
      if (String(name).toLowerCase() === 'value' && this._value === '') {
        this._value = String(value);
      }
    }
  }

  Object.defineProperty(HTMLInputElement.prototype, 'value', {
    configurable: true,
    enumerable: true,
    get() { return this._value ?? ''; },
    set(v) { this._value = v == null ? '' : String(v); },
  });

  class HTMLTextAreaElement extends HTMLElement {
    constructor(ownerDocument) {
      super('textarea', ownerDocument);
      this._value = '';
    }
  }

  Object.defineProperty(HTMLTextAreaElement.prototype, 'value', {
    configurable: true,
    enumerable: true,
    get() { return this._value ?? ''; },
    set(v) { this._value = v == null ? '' : String(v); },
  });

  class HTMLButtonElement extends HTMLElement {
    constructor(ownerDocument) {
      super('button', ownerDocument);
    }

    get type() {
      return (this.getAttribute('type') || 'submit').toLowerCase();
    }
    set type(v) { this.setAttribute('type', String(v).toLowerCase()); }

    get disabled() { return this.hasAttribute('disabled'); }
    set disabled(v) {
      if (v) this.setAttribute('disabled', '');
      else this.removeAttribute('disabled');
    }
  }

  class HTMLDialogElement extends HTMLElement {
    constructor(ownerDocument) {
      super('dialog', ownerDocument);
    }

    showModal() {
      this._modalOpen = true;
      this.setAttribute('open', '');
    }

    close() {
      this._modalOpen = false;
      this.removeAttribute('open');
    }
  }

  class ShadowRoot extends Node {
    constructor(host, mode, ownerDocument) {
      super(11, ownerDocument);
      this.host = host;
      this.mode = mode;
    }

    set innerHTML(html) {
      this.replaceChildren();
      parseHTMLInto(html, this, document);
    }
  }

  class MutationObserver {
    constructor(callback) {
      this._callback = callback;
      this._targets = [];
      this._queue = [];
      this._scheduled = false;
    }

    observe(target, opts = {}) {
      this._targets.push({ target, opts });
      observerRegistry.add(this);
    }

    disconnect() {
      this._targets = [];
      this._queue = [];
      observerRegistry.delete(this);
    }

    _consider(target, record) {
      for (const { target: root, opts } of this._targets) {
        const inScope = target === root || (opts.subtree && root.contains(target));
        if (!inScope) continue;
        if (record.type === 'childList' && !opts.childList) continue;
        if (record.type === 'attributes') {
          if (!opts.attributes) continue;
          if (opts.attributeFilter && !opts.attributeFilter.includes(record.attributeName)) continue;
        }
        this._queue.push(record);
        if (!this._scheduled) {
          this._scheduled = true;
          queueMicrotask(() => {
            this._scheduled = false;
            const records = this._queue.splice(0);
            if (records.length && this._targets.length) this._callback(records, this);
          });
        }
        break;
      }
    }
  }

  function createElementForTag(tagName, ownerDoc) {
    const lower = tagName.toLowerCase();
    if (lower === 'input') return new HTMLInputElement(ownerDoc);
    if (lower === 'textarea') return new HTMLTextAreaElement(ownerDoc);
    if (lower === 'button') return new HTMLButtonElement(ownerDoc);
    if (lower === 'dialog') return new HTMLDialogElement(ownerDoc);
    return new HTMLElement(lower, ownerDoc);
  }

  function parseAttributes(attrText, el) {
    const re = /([a-zA-Z_:][a-zA-Z0-9_.:-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
    let m;
    while ((m = re.exec(attrText)) !== null) {
      const name = m[1];
      const val = m[2] ?? m[3] ?? m[4] ?? '';
      el.setAttribute(name, decodeEntities(val));
    }
  }

  function parseHTMLInto(html, container, ownerDoc) {
    const source = String(html ?? '');
    const stack = [container];
    let i = 0;

    while (i < source.length) {
      const lt = source.indexOf('<', i);
      if (lt === -1) {
        const text = source.slice(i);
        if (text) stack[stack.length - 1].appendChild(new Text(decodeEntities(text), ownerDoc));
        break;
      }
      if (lt > i) {
        const text = source.slice(i, lt);
        stack[stack.length - 1].appendChild(new Text(decodeEntities(text), ownerDoc));
      }
      if (source.startsWith('<!--', lt)) {
        const end = source.indexOf('-->', lt + 4);
        i = end === -1 ? source.length : end + 3;
        continue;
      }
      if (/^<!doctype/i.test(source.slice(lt, lt + 9))) {
        const end = source.indexOf('>', lt);
        i = end === -1 ? source.length : end + 1;
        continue;
      }
      if (source[lt + 1] === '/') {
        const end = source.indexOf('>', lt + 2);
        if (end === -1) break;
        const closeTag = source.slice(lt + 2, end).trim().toUpperCase();
        for (let k = stack.length - 1; k >= 1; k--) {
          if (stack[k].tagName === closeTag) {
            stack.length = k;
            break;
          }
        }
        i = end + 1;
        continue;
      }

      // Opening tag
      let j = lt + 1;
      let quote = null;
      while (j < source.length) {
        const ch = source[j];
        if (quote) {
          if (ch === quote) quote = null;
        } else if (ch === '"' || ch === "'") {
          quote = ch;
        } else if (ch === '>') {
          break;
        }
        j++;
      }
      if (j >= source.length) break;

      const rawTag = source.slice(lt + 1, j).trim();
      const selfClosing = rawTag.endsWith('/');
      const cleanTag = selfClosing ? rawTag.slice(0, -1).trim() : rawTag;
      const spaceIdx = cleanTag.search(/\s/);
      const tagName = (spaceIdx === -1 ? cleanTag : cleanTag.slice(0, spaceIdx)).toLowerCase();
      const attrText = spaceIdx === -1 ? '' : cleanTag.slice(spaceIdx + 1);

      if (!tagName || !/^[a-zA-Z]/.test(tagName)) {
        i = j + 1;
        continue;
      }

      const el = createElementForTag(tagName, ownerDoc);
      if (attrText) parseAttributes(attrText, el);
      stack[stack.length - 1].appendChild(el);
      i = j + 1;

      if (RAW_TEXT_TAGS.has(tagName) && !selfClosing) {
        const closeRe = new RegExp(`</${tagName}\\s*>`, 'i');
        const rest = source.slice(i);
        const match = closeRe.exec(rest);
        if (match) {
          el.appendChild(new Text(rest.slice(0, match.index), ownerDoc));
          i += match.index + match[0].length;
        } else {
          el.appendChild(new Text(rest, ownerDoc));
          i = source.length;
        }
      } else if (!selfClosing && !VOID_TAGS.has(tagName)) {
        stack.push(el);
      }
    }
  }

  class Document extends Node {
    constructor() {
      super(9, null);
      this.ownerDocument = this;
      this.activeElement = null;
      this.fullscreenElement = null;
      this.documentElement = createElementForTag('html', this);
      this.head = createElementForTag('head', this);
      this.body = createElementForTag('body', this);
      this.documentElement.appendChild(this.head);
      this.documentElement.appendChild(this.body);
      this.appendChild(this.documentElement);
    }

    createElement(tag) {
      return createElementForTag(tag, this);
    }

    elementsFromPoint(x, y) {
      const hits = [];
      const walk = (node) => {
        for (const child of node.childNodes) {
          if (child instanceof Element) {
            const r = child.getBoundingClientRect();
            if (r.width > 0 && r.height > 0 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) {
              hits.push(child);
            }
            walk(child);
          }
        }
      };
      walk(this);
      hits.reverse();
      return hits.sort((a, b) => Number(Boolean(b._popoverOpen || b._modalOpen)) - Number(Boolean(a._popoverOpen || a._modalOpen)));
    }
  }

  const document = new Document();

  function getComputedStyle(el) {
    let visibility = '';
    for (let cur = el; cur; cur = cur.parentElement ?? cur.getRootNode().host ?? null) {
      if (cur.style?.visibility) {
        visibility = cur.style.visibility;
        break;
      }
    }
    const display = el.hidden ? 'none' : (el.style?.display || 'block');
    return {
      display,
      visibility: visibility || 'visible',
      opacity: el.style?.opacity || '1',
      filter: el.style?.filter || 'none',
      clipPath: el.style?.clipPath || 'none',
      clip: el.style?.clip || 'auto',
      transform: el.style?.transform || 'none',
      translate: el.style?.translate || 'none',
      scale: el.style?.scale || 'none',
      rotate: el.style?.rotate || 'none',
      maskImage: el.style?.maskImage || 'none',
      webkitMaskImage: el.style?.webkitMaskImage || 'none',
      mask: el.style?.mask || 'none',
      mixBlendMode: el.style?.mixBlendMode || 'normal',
      contentVisibility: el.style?.contentVisibility || 'visible',
      pointerEvents: el.style?.pointerEvents || 'auto',
    };
  }

  const windowTarget = new EventTarget();
  const locationObj = {
    href: parsedUrl.href,
    protocol: parsedUrl.protocol,
    origin: parsedUrl.origin,
    host: parsedUrl.host,
    hostname: parsedUrl.hostname,
    pathname: parsedUrl.pathname,
  };

  const navigatorObj = {
    userAgent: options.userAgent ?? 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36',
    clipboard: {
      writeText: async (text) => {
        clipboardWrites.push(String(text));
      },
    },
  };

  const chromeObj = options.chrome ?? {
    runtime: {
      id: 'test-ext-id',
      sendMessage: async () => ({ ok: false, error: 'unhandled' }),
      onMessage: { addListener() {} },
    },
    tabs: {
      query: async () => [{ id: 1, url }],
    },
    dom: {
      openOrClosedShadowRoot: (el) => el._shadowRoot ?? null,
    },
  };

  const windowObj = Object.assign(windowTarget, {
    addEventListener: windowTarget.addEventListener.bind(windowTarget),
    removeEventListener: windowTarget.removeEventListener.bind(windowTarget),
    dispatchEvent: windowTarget.dispatchEvent.bind(windowTarget),
    document,
    location: locationObj,
    navigator: navigatorObj,
    innerWidth,
    innerHeight,
    chrome: chromeObj,
    Element,
    HTMLElement,
    HTMLInputElement,
    HTMLTextAreaElement,
    HTMLButtonElement,
    HTMLDialogElement,
    ShadowRoot,
    Event,
    InputEvent,
    MouseEvent,
    KeyboardEvent,
    MutationObserver,
    getComputedStyle,
    performance: clock.performance,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
    URL,
    close: () => { windowClosed = true; },
  });

  windowObj.window = windowObj;
  windowObj.self = windowObj;
  windowObj.top = parsedTopUrl.origin === parsedUrl.origin
    ? windowObj
    : { location: { origin: parsedTopUrl.origin, protocol: parsedTopUrl.protocol } };

  const context = vm.createContext(windowObj);

  function loadHTML(html) {
    const temp = createElementForTag('div', document);
    parseHTMLInto(html, temp, document);
    const parsedHtml = temp.querySelector('html');
    if (parsedHtml) {
      document.replaceChildren(parsedHtml);
      document.documentElement = parsedHtml;
      document.head = parsedHtml.querySelector('head') ?? createElementForTag('head', document);
      document.body = parsedHtml.querySelector('body') ?? createElementForTag('body', document);
    } else {
      document.body.replaceChildren(...temp.childNodes);
    }
  }

  if (options.html) loadHTML(options.html);

  function loadScript(filePath) {
    const code = fs.readFileSync(filePath, 'utf8');
    vm.runInContext(code, context, { filename: filePath });
  }

  function clickAt(el, { x, y, isTrusted = true } = {}) {
    const r = el.getBoundingClientRect();
    const clientX = x ?? (r.left + r.width / 2);
    const clientY = y ?? (r.top + r.height / 2);
    el.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, composed: true, cancelable: true, isTrusted, clientX, clientY }));
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, composed: true, cancelable: true, isTrusted, clientX, clientY }));
  }

  return {
    window: windowObj,
    document,
    context,
    clock,
    clipboardWrites,
    isClosed: () => windowClosed,
    loadHTML,
    loadScript,
    clickAt,
    advanceTime: clock.advanceTime,
    flushMicrotasks,
  };
}
