// Chrome for Testing with the unpacked extension and a profile of its own, used from a script over the DevTools protocol.
// It has no window on screen, no way to the network but the trial site, and never the user's profile or Keychain.

import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { start } from './processes.mjs';
import { inTime, until } from './until.mjs';

/** The ID Chrome gives an unpacked extension whose manifest has a "key". */
function extensionID(extension) {
  const { key } = JSON.parse(readFileSync(`${extension}/manifest.json`, 'utf8'));
  const digest = createHash('sha256').update(Buffer.from(key, 'base64')).digest('hex').slice(0, 32);
  return digest.replace(/./g, (digit) => 'abcdefghijklmnop'[parseInt(digit, 16)]);
}

export class Chrome {
  #process;
  #waiting = new Map();
  #lastID = 0;
  #targets = new Map();

  /** `directory` is the trial folder: the browser host Chrome starts follows the app there. */
  static async open({ path, directory, extension, site }) {
    const chrome = new Chrome();
    chrome.extension = extensionID(extension);
    let errors = '';
    chrome.#process = start(path, [
      '--headless=new', '--remote-debugging-pipe', '--use-mock-keychain', '--password-store=basic',
      `--user-data-dir=${directory}/Google/Chrome`, `--load-extension=${extension}`, `--disable-extensions-except=${extension}`,
      // Only the names nobody can own, and nothing else: Chrome itself has things to tell its maker.
      `--host-resolver-rules=${['test', 'example'].flatMap((end) => [`MAP *.${end}:80 127.0.0.1:${site.port}`,
        `MAP *.${end}:443 127.0.0.1:${site.securePort}`]).join(',')},MAP * ~NOTFOUND`,
      // For the click on the toolbar button.
      '--enable-unsafe-extension-debugging',
      '--ignore-certificate-errors', '--no-first-run', '--no-default-browser-check', '--disable-background-networking',
      '--disable-component-update', '--disable-sync', '--disable-breakpad', '--window-size=1000,700', 'about:blank',
    ], { env: { ...process.env, VAULTKEEP_TRIAL_DIRECTORY: directory }, stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] });
    chrome.#process.stderr.on('data', (data) => { errors = (errors + data).slice(-2000); });
    chrome.#process.stdio[3].on('error', () => {});
    chrome.closed = chrome.#process.closed;
    chrome.closed.then((reason) => {
      chrome.isClosed = true;
      for (const { reject } of chrome.#waiting.values()) reject(new Error(`Chrome ended, or hung and was ended (${reason}): ${errors}`));
      chrome.#waiting.clear();
    });
    let rest = Buffer.alloc(0);
    chrome.#process.stdio[4].on('data', (data) => {
      rest = Buffer.concat([rest, data]);
      for (let end; (end = rest.indexOf(0)) >= 0; rest = rest.subarray(end + 1)) {
        chrome.#receive(JSON.parse(rest.subarray(0, end).toString()));
      }
    });
    // Tabs are left out unless asked for; the page in a tab is a target of its own.
    await chrome.send('Target.setDiscoverTargets', { discover: true, filter: [{ type: 'tab' }, {}] });
    await chrome.send('Browser.setDownloadBehavior', { behavior: 'deny' });
    return chrome;
  }

  #receive({ id, result, error, method, params }) {
    if (id) {
      const waiting = this.#waiting.get(id);
      this.#waiting.delete(id);
      if (error) waiting?.reject(new Error(`${waiting.method}: ${error.message}`)); else waiting?.resolve(result);
    } else if (method === 'Target.targetCreated' || method === 'Target.targetInfoChanged') {
      this.#targets.set(params.targetInfo.targetId, params.targetInfo);
    } else if (method === 'Target.targetDestroyed') {
      this.#targets.delete(params.targetId);
    }
  }

  send(method, params = {}, sessionId = undefined) {
    if (this.isClosed) throw new Error('Chrome is not running');
    const id = ++this.#lastID;
    return inTime(new Promise((resolve, reject) => {
      this.#waiting.set(id, { method, resolve, reject });
      this.#process.stdio[3].write(`${JSON.stringify({ id, method, params, sessionId })}\0`);
    }), this.#process);
  }

  async #attach(targetId) {
    const { sessionId } = await this.send('Target.attachToTarget', { targetId, flatten: true });
    return new Page(this, targetId, sessionId);
  }

  has(targetId) { return this.#targets.has(targetId); }

  /** Opens `url` in a new tab, in front, and does not wait for it: Chrome may have a question first. */
  async start(url) {
    const { targetId } = await this.send('Target.createTarget', { url });
    return this.#attach(targetId);
  }

  /** Opens `url` in a new tab, in front, and waits until the extension's script has run there. */
  async tab(url) {
    const page = await this.start(url);
    await until(() => page.eval('document.readyState === "complete" && location.href !== "about:blank"'), `${url} did not load`);
    await page.send('Page.bringToFront');
    // The content script starts once the page is idle and says nothing about it.
    await new Promise((resolve) => { setTimeout(resolve, 300); });
    return page;
  }

  /** The extension's page `file`, once it is open. */
  async extensionPage(file) {
    const url = `chrome-extension://${this.extension}/${file}`;
    // The tab it is in has the same address, and may be there first.
    const target = await until(() => [...this.#targets.values()].find((t) => t.url === url && t.type === 'page'),
      `Chrome did not open ${file}`);
    return this.#attach(target.targetId);
  }

  async closeExtensionPages() {
    for (const { targetId, type, url } of [...this.#targets.values()]) {
      if (type !== 'page' || !url.startsWith(`chrome-extension://${this.extension}/`)) continue;
      await this.send('Target.closeTarget', { targetId });
    }
  }

  /** Runs `expression` in the extension's background worker. */
  async worker(expression) {
    const worker = await until(() => [...this.#targets.values()].find((t) => t.type === 'service_worker'
      && t.url.startsWith(`chrome-extension://${this.extension}/`)), 'the extension\'s worker is not running');
    const page = await this.#attach(worker.targetId);
    try { return await page.eval(expression); } finally { await page.detach(); }
  }

  /** Clicks the VaultKeep button in the toolbar. A click also lets the extension see which site the tab is on. */
  async popup() {
    const tab = [...this.#targets.values()].findLast((t) => t.type === 'tab');
    await this.send('Extensions.triggerAction', { id: this.extension, targetId: tab.targetId });
    const popup = await this.extensionPage('popup.html');
    await until(() => popup.eval('document.readyState === "complete"'), 'the popup did not load');
    return popup;
  }

  async quit() {
    if (this.isClosed) return;
    this.send('Browser.close').catch(() => {});
    const timer = setTimeout(() => this.#process.kill('SIGKILL'), 5000);
    await this.closed;
    clearTimeout(timer);
  }
}

class Page {
  #chrome;
  #session;

  constructor(chrome, id, session) {
    this.#chrome = chrome;
    this.id = id;
    this.#session = session;
  }

  send(method, params) { return this.#chrome.send(method, params, this.#session); }

  detach() { return this.#chrome.send('Target.detachFromTarget', { sessionId: this.#session }); }

  get isOpen() { return this.#chrome.has(this.id); }

  async eval(expression) {
    const { result, exceptionDetails } = await this.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  }

  /** The text a person sees on the page; none while it has just opened and has no body yet. */
  text() { return this.eval('document.body?.innerText ?? ""'); }

  value(name) { return this.eval(`document.querySelector('[name=${name}]').value`); }

  async sees(text) {
    await until(async () => {
      if (!this.isOpen) throw new Error(`it closed instead of saying "${text}"`);
      return (await this.text()).includes(text);
    }, async () => `expected "${text}", but it says: ${(await this.text()).slice(0, 300)}`);
  }

  /** Every element, also in frames and closed shadow roots: [{ backendNodeId, name, classes, text }]. */
  async #elements() {
    const { root } = await this.send('DOM.getDocument', { depth: -1, pierce: true });
    const found = [];
    const visit = (node) => {
      let text = node.nodeName === '#text' ? node.nodeValue : '';
      for (const child of [...node.shadowRoots ?? [], ...node.children ?? [], ...node.contentDocument ? [node.contentDocument] : []]) text += visit(child);
      const attributes = {};
      for (let i = 0; i < (node.attributes?.length ?? 0); i += 2) attributes[node.attributes[i]] = node.attributes[i + 1];
      if (node.nodeType === 1) found.push({ backendNodeId: node.backendNodeId, name: node.localName, attributes, text: text.trim() });
      return text;
    };
    visit(root);
    return found;
  }

  /** Clicks the middle of an element with the mouse. False if it is not drawn. */
  async #clickNode(backendNodeId, button = 'left') {
    let quad;
    try {
      quad = (await this.send('DOM.getContentQuads', { backendNodeId })).quads[0];
    } catch {
      return false;
    }
    if (!quad) return false;
    const x = (quad[0] + quad[4]) / 2;
    const y = (quad[1] + quad[5]) / 2;
    await this.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
    for (const type of ['mousePressed', 'mouseReleased']) {
      await this.send('Input.dispatchMouseEvent', { type, x, y, button, clickCount: 1 });
    }
    return true;
  }

  async #click(matches, failure, button) {
    await until(async () => {
      const element = (await this.#elements()).find(matches);
      return element && this.#clickNode(element.backendNodeId, button);
    }, failure);
  }

  clickField(name) { return this.#click((e) => e.attributes.name === name, `no field "${name}" to click`); }

  /** Opens Chrome's own menu there, which nobody can see or use here. */
  rightClickField(name) { return this.#click((e) => e.attributes.name === name, `no field "${name}" to click`, 'right'); }

  clickButton(text) {
    return this.#click((e) => e.name === 'button' && e.text === text, async () => `no button "${text}" to click: ${(await this.text()).slice(0, 300)}`);
  }

  async type(name, text) {
    await this.clickField(name);
    await this.send('Input.insertText', { text });
  }

  async pressEnter() {
    const key = { key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 };
    await this.send('Input.dispatchKeyEvent', { type: 'keyDown', text: '\r', ...key });
    await this.send('Input.dispatchKeyEvent', { type: 'keyUp', ...key });
  }

  /** What VaultKeep's menu in the page lists, by opening it from the button in the field `name`. */
  async openMenu(name) {
    await this.clickField(name);
    // A click counts only on something that has been visible for a moment.
    await new Promise((resolve) => { setTimeout(resolve, 400); });
    await this.#click((e) => e.name === 'button' && e.attributes.class === 'icon' && !('hidden' in e.attributes),
      `no VaultKeep button in the field "${name}"`);
    return until(async () => {
      const elements = await this.#elements();
      const menu = elements.find((e) => e.attributes.class === 'menu' && !('hidden' in e.attributes));
      if (!menu || menu.text === 'Loading…') return null;
      const items = elements.filter((e) => e.attributes.class === 'item');
      return items.length ? items.map((e) => e.text) : [menu.text];
    }, 'VaultKeep\'s menu did not open');
  }

  async pick(text) {
    await new Promise((resolve) => { setTimeout(resolve, 400); });
    await this.#click((e) => e.attributes.class === 'item' && e.text.includes(text), `VaultKeep's menu has no "${text}"`);
  }

  async dark(on) {
    await this.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: on ? 'dark' : 'light' }] });
  }

  async picture(path) {
    const { data } = await this.send('Page.captureScreenshot', { format: 'png' });
    writeFileSync(path, Buffer.from(data, 'base64'));
  }

  async close() {
    if (!this.isOpen) return;
    await this.#chrome.send('Target.closeTarget', { targetId: this.id });
    await until(() => !this.isOpen, 'a tab did not close');
  }
}
