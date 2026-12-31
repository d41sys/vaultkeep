// What every trial script does around its steps: it builds the app with a new invented vault, says of every step whether
// it worked, takes pictures, and leaves nothing running and nothing behind.

import { createHmac } from 'node:crypto';
import { chmodSync, closeSync, existsSync, mkdirSync, openSync, readFileSync, readdirSync, rmSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { isStopping, lockFolder, start, stopAll } from './processes.mjs';

/** The password of login number `index` in the invented vault of Sources/TrialVault. */
export const invented = (index) => `Made-up-${index}-${index * 7919}`;

/** The one-time code that the logins of that vault which have one show now. */
export function currentCode() {
  const secret = Buffer.from('48656c6c6f21deadbeef', 'hex'); // JBSWY3DPEHPK3PXP
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
  const mac = createHmac('sha1', secret).update(counter).digest();
  return String((mac.readUInt32BE(mac[19] & 15) & 0x7fffffff) % 1_000_000).padStart(6, '0');
}

export const pause = (seconds) => new Promise((resolve) => { setTimeout(resolve, seconds * 1000); });

export function expect(actual, wanted, what) {
  const [a, w] = [JSON.stringify(actual), JSON.stringify(wanted)];
  if (a !== w) throw new Error(`${what}: expected ${w}, got ${a}`);
}

/** Never comes: once stopping, the script only waits for its end. */
const stopped = new Promise(() => {});

/** Name, size and time of every browser host registration of the user's own browsers. Opens none of them. */
function registrations() {
  const browsers = ['Google/Chrome', 'Google/Chrome Beta', 'Google/Chrome Dev', 'Google/Chrome Canary', 'Google/Chrome for Testing',
    'Chromium', 'BraveSoftware/Brave-Browser', 'Microsoft Edge', 'Vivaldi', 'Arc/User Data'];
  return browsers.flatMap((browser) => {
    const folder = `${homedir()}/Library/Application Support/${browser}/NativeMessagingHosts`;
    if (!existsSync(folder)) return [`${folder}: none`];
    return [folder, ...readdirSync(folder).map((name) => `${folder}/${name}`)].map((path) => {
      const { size, mtimeMs, ino } = statSync(path);
      return `${path}: ${size} ${mtimeMs} ${ino}`;
    });
  }).join('\n');
}

export class Trial {
  /** The running app, for as long as there is one. */
  app;
  #name;
  #leaves;
  #passed = 0;
  #failed = 0;

  /**
   * Everything is in .build/trial-<name>. `leaves` are the names of what a run makes there besides the vault and the
   * settings, so that every run starts the same.
   */
  constructor(name, leaves = []) {
    this.#name = name;
    this.#leaves = leaves;
    this.directory = `${process.cwd()}/.build/trial-${name}`;
    this.driver = `${this.directory}/driver.dylib`;
    this.pictures = `${this.directory}/pictures`;
  }

  /** What a failed step left behind must not make the next one fail. */
  async tidy() {}

  /** Takes a picture of what is on screen besides the app. */
  async pictureMore(path, dark) {}

  /** What `run` ends with, whether the steps worked or not. */
  async close() {}

  async #picture(name, dark = false) {
    mkdirSync(this.pictures, { recursive: true });
    const path = `${this.pictures}/${name}-${dark ? 'dark' : 'light'}`;
    await this.pictureMore(path, dark);
    if (this.app && !this.app.isClosed) {
      await this.app.dark(dark);
      await pause(0.3);
      await this.app.pictures(`${path}-app`);
    }
  }

  /** With PICTURES=1: what is on screen now, light and dark. */
  async look(name) {
    if (process.env.PICTURES !== '1') return;
    await this.#picture(name, true);
    await this.#picture(name);
  }

  /** Runs one step and prints how it went. Returns whether it worked. */
  async step(name, run) {
    try {
      await run();
      if (isStopping()) await stopped;
      this.#passed += 1;
      console.log(`PASS  ${name}`);
      return true;
    } catch (error) {
      // It failed because everything was ended under it.
      if (isStopping()) await stopped;
      this.#failed += 1;
      console.log(`FAIL  ${name}\n      ${error.message}`);
      await this.#picture(`failed-${this.#passed + this.#failed}`).catch(() => {});
      await this.tidy().catch(() => {});
      return false;
    }
  }

  #clean() {
    const names = ['VaultKeep', 'settings.plist', ...this.#leaves,
      // From a build that was stopped.
      ...readdirSync(this.directory).filter((name) => name.startsWith('bundle.'))];
    // A step may have been stopped while it kept the app from saving.
    if (existsSync(`${this.directory}/VaultKeep`)) chmodSync(`${this.directory}/VaultKeep`, 0o700);
    for (const name of names) rmSync(`${this.directory}/${name}`, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
  }

  /** Builds the app with its vault, the driver, and what else is needed. Returns whether that worked; if not, it has printed why. */
  async #build(alsoBuild) {
    const path = `${this.directory}/build.log`;
    const log = openSync(path, 'w');
    let code = 0;
    for (const [program, ...args] of [
      ['/bin/sh', 'scripts/trial.sh', '10'],
      ['clang', '-fobjc-arc', '-Wall', '-dynamiclib', '-framework', 'AppKit', '-framework', 'LocalAuthentication',
        '-framework', 'CoreImage', '-o', this.driver, 'scripts/trial/driver.m'],
      ...alsoBuild(),
    ]) {
      code = await start(program, args, {
        env: { ...process.env, NO_OPEN: '1', TRIAL_NAME: this.#name }, stdio: ['ignore', log, log],
      }).closed;
      if (isStopping()) await stopped;
      if (code !== 0) break;
    }
    closeSync(log);
    if (code !== 0) console.error(`${readFileSync(path, 'utf8')}\nthe build failed (${code})`);
    return code === 0;
  }

  /** Ends the run before its time, with the exit code a shell gives for that signal. */
  async #stop(signalNumber) {
    await stopAll();
    this.#clean();
    process.exit(128 + signalNumber);
  }

  /**
   * The whole run, which ends the script: exit code 1 if a step failed. `steps` may return why it left some out.
   * `alsoBuild` gives more commands to build with.
   */
  async run(steps, alsoBuild = () => []) {
    // Before anything that changes the folder, which may be another run's.
    mkdirSync(this.directory, { recursive: true });
    if (!lockFolder(this.directory)) {
      console.error('this trial is running already');
      process.exit(1);
    }
    for (const [name, number] of [['SIGHUP', 1], ['SIGINT', 2], ['SIGTERM', 15]]) process.on(name, () => this.#stop(number));
    // Nobody reads on, as with `| head`: the same as SIGPIPE, which Node ignores.
    for (const output of [process.stdout, process.stderr]) output.on('error', () => this.#stop(13));

    const before = registrations();
    this.#clean();
    rmSync(this.pictures, { recursive: true, force: true });
    if (!await this.#build(alsoBuild)) {
      this.#clean();
      process.exit(1);
    }
    const leftOut = await steps();
    await this.close();
    await this.app?.quit();
    await this.step('The registrations of your own browsers are as they were', async () => {
      expect(registrations(), before, 'registrations');
    });
    await stopAll();
    this.#clean();

    console.log(`\n${this.#passed} of ${this.#passed + this.#failed} steps passed${leftOut ? `; ${leftOut}` : ''}`);
    if (existsSync(this.pictures)) console.log(`pictures: ${this.pictures}`);
    process.exit(this.#failed ? 1 : 0);
  }
}
