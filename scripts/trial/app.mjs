// The trial app, used from a script through driver.m.

import { createInterface } from 'node:readline';
import { start } from './processes.mjs';
import { inTime, until } from './until.mjs';

const is = ({ label, value }, text) => (text instanceof RegExp ? text.test(label) || text.test(value) : label === text || value === text);

export class App {
  #process;
  #waiting = new Map();
  #lastID = 0;

  /** Starts the app of the trial folder `directory`. */
  static async open(directory, driver) {
    const app = new App();
    let errors = '';
    // Not through the bundle's start script: macOS does not pass DYLD_* on to /bin/sh.
    app.#process = start(`${directory}/VaultKeep.app/Contents/MacOS/VaultKeepMac`, [], {
      env: { ...process.env, VAULTKEEP_TRIAL_DIRECTORY: directory, DYLD_INSERT_LIBRARIES: driver },
      stdio: ['ignore', 'ignore', 'pipe', 'pipe'],
    });
    app.#process.stderr.on('data', (data) => { errors = (errors + data).slice(-2000); });
    const loaded = new Promise((resolve) => { app.#waiting.set(0, resolve); });
    app.closed = app.#process.closed;
    createInterface({ input: app.#process.stdio[3] }).on('line', (line) => {
      const { id, result } = JSON.parse(line);
      app.#waiting.get(id)?.(result);
      app.#waiting.delete(id);
    });
    // Writing to an app that has just ended is an error here; `#ask` reports it.
    app.#process.stdio[3].on('error', () => {});
    app.closed.then(() => {
      app.isClosed = true;
      for (const resolve of app.#waiting.values()) resolve(undefined);
      app.#waiting.clear();
    });
    if (await inTime(loaded, app.#process) !== 'loaded') throw new Error(`the app did not start: ${errors}`);
    return app;
  }

  async #ask(command, argument = null) {
    if (this.isClosed) throw new Error('the app is not running');
    const id = ++this.#lastID;
    const result = await inTime(new Promise((resolve) => {
      this.#waiting.set(id, resolve);
      this.#process.stdio[3].write(`${JSON.stringify({ id, do: command, with: argument })}\n`);
    }), this.#process);
    if (result === undefined) throw new Error('the app ended, or hung and was ended');
    return result;
  }

  /** Everything on screen: [{ window, role, label, value, enabled }], front window first. */
  async read() {
    return this.#ask('read');
  }

  /** What the app shows, for a message about something that is missing. */
  async text(window) {
    const seen = (await this.read()).filter((e) => !window || e.window === window).map((e) => e.value || e.label);
    return [...new Set(seen)].join(' | ').slice(0, 600);
  }

  /** Waits for an element with this text, or one that this expression matches; `wanted` can narrow it down by `window` and `role`. */
  async find(text, wanted = {}) {
    return until(async () => {
      const elements = await this.read();
      const index = elements.findIndex((e) => is(e, text)
        && Object.entries(wanted).every(([key, value]) => e[key] === value));
      return index >= 0 && { ...elements[index], index };
    }, async () => `the app does not show "${text}", but: ${await this.text(wanted.window)}`);
  }

  /** Clicks a button once it can be clicked. */
  async click(text, wanted = {}) {
    await this.pick(text, { role: 'AXButton', ...wanted });
  }

  /** Puts the pointer on something. */
  async hover(text, wanted) { await this.#ask('hover', (await this.find(text, wanted)).index); }

  async type(text) { await this.#ask('type', text); }

  /** Presses a key as the keyboard does: what listens for keys before the windows do hears it too. */
  async press(code, flags, characters) { await this.#ask('press', { code, flags, characters }); }

  /** Whether something on screen has this text, right now. */
  async shows(text) { return (await this.read()).some((e) => is(e, text)); }

  /** Opens the invented vault of Sources/TrialVault, if it is locked. */
  async unlock() {
    if (await this.shows('Lock the vault')) return;
    await this.click('Master password', { role: 'AXTextField' });
    await this.type('trial\r');
    await this.find('Search items and tools');
  }

  async menu(title) {
    if (!await this.#ask('menu', title)) throw new Error(`no menu command "${title}"`);
  }

  /** Hides the app, as Command-H does, and does `run` while macOS does not let it come forward by itself. */
  async whileHidden(run) {
    await this.#ask('hide');
    await until(async () => !(await this.read()).length, 'the app is not hidden');
    await this.#ask('comesForward', false);
    try {
      return await run();
    } finally {
      await this.#ask('comesForward', true);
    }
  }

  /** Clicks what has this text, whatever it is. */
  async pick(text, wanted) {
    await until(async () => {
      const found = await this.find(text, wanted);
      return found.enabled && this.#ask('click', found.index);
    }, `"${text}" cannot be clicked in the app`);
  }

  /** The menu commands with a tick, each as "Menu > Command". */
  async tickedMenus() { return this.#ask('tickedMenus'); }

  /** What is chosen in every open or save panel from now on: a file or folder to open, or the folder to save in. */
  async picks(path) { await this.#ask('picks', path); }

  /** Opens `url` the way a click in a browser does. */
  async link(url) {
    const problem = await this.#ask('link', url);
    if (problem) throw new Error(`the link was not sent: ${problem}`);
  }

  /** The title of the window that gets what is typed. */
  async keyWindow() { return this.#ask('keyWindow'); }

  async minimize(title) { await this.#ask('minimize', title); }

  async closeWindow(title) { await this.#ask('closeWindow', title); }

  /** Puts an image of a QR code with this text on the app's stand-in for the clipboard. */
  async copyQR(text) { await this.#ask('copyQR', text); }

  /** The app's stand-in for the clipboard. */
  async clipboard() { return this.#ask('clipboard'); }

  /** What the stand-in for the system's "Touch ID or password" dialog answers from now on. */
  async confirms(yes) { await this.#ask('confirms', yes); }

  /** What that dialog was opened for since the last call. */
  async asked() { return this.#ask('asked'); }

  async dark(on) { await this.#ask('dark', on); }

  /** Lets the app keep its windows out of pictures, or not, as from the start. */
  async letHide(may) { await this.#ask('letHide', may); }

  /** Remembers what the front window looks like, to look for it in a screenshot. */
  async rememberWindow() { if (!await this.#ask('rememberWindow')) throw new Error('no picture of the window'); }

  /** How much the picture of the screen at `path` differs from that, in the place of the window: 0 if it shows it, up to 1. */
  async missingFromScreenshot(path) {
    const difference = await this.#ask('missingFromScreenshot', path);
    if (difference === null) throw new Error('no picture of the screen');
    return difference;
  }

  async pictures(path) { return this.#ask('pictures', path); }

  async quit() {
    this.#process.stdio[3].destroy();
    const timer = setTimeout(() => this.#process.kill('SIGKILL'), 5000);
    await this.closed;
    clearTimeout(timer);
  }
}
