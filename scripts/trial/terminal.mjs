// A terminal with a shell in it, used from a script through terminal.c.

import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { start } from './processes.mjs';
import { until } from './until.mjs';

export const shell = '/bin/zsh';

/** The path of the terminal app in the trial folder `directory`. */
export const terminalApp = (directory) => `${directory}/Trial Terminal.app`;

/** Prepares that app and returns the command that builds its program. */
export function buildTerminal(directory) {
  const contents = `${terminalApp(directory)}/Contents`;
  mkdirSync(`${contents}/MacOS`, { recursive: true });
  // Without LSBackgroundOnly, opening it would show it in the Dock.
  writeFileSync(`${contents}/Info.plist`, `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Trial Terminal</string>
<key>CFBundleIdentifier</key><string>dev.vaultkeep.trial-terminal</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
`);
  return ['clang', '-Wall', '-o', `${contents}/MacOS/Trial Terminal`, 'scripts/trial/terminal.c'];
}

export class Terminal {
  static #opened = 0;
  #process;
  #errorFile;
  #shown = '';
  /** Where in `#shown` the last command begins. */
  #from = 0;

  /** Opens one in `folder`, with the `vaultkeep` of the app in the trial folder `directory` on the PATH. */
  static async open(directory, folder) {
    const terminal = new Terminal();
    terminal.#errorFile = `${folder}/errors-${Terminal.#opened += 1}`;
    // An interactive shell, for its handling of Ctrl-C, but without the user's settings and without a line editor: the
    // terminal shows what is typed and printed, and a prompt that says how the last command ended.
    const options = ['-f', '-i', '+Z', '+o', 'promptsp', '+o', 'promptcr'];
    terminal.#process = start(`${terminalApp(directory)}/Contents/MacOS/Trial Terminal`, [shell, ...options], {
      cwd: folder,
      env: { ...process.env, PS1: '<ended %?>', LC_ALL: 'en_US.UTF-8', VAULTKEEP_TRIAL_DIRECTORY: directory,
        PATH: `${directory}/VaultKeep.app/Contents/Helpers:${process.env.PATH}` },
      stdio: ['pipe', 'pipe', 'inherit'],
    });
    terminal.#process.stdout.setEncoding('utf8').on('data', (text) => { terminal.#shown += text; });
    // Writing to a terminal that has just closed; the command that was typed then does not end.
    terminal.#process.stdin.on('error', () => {});
    await until(() => terminal.#shown === '<ended 0>', () => `no shell, but: ${terminal.#shown}`);
    return terminal;
  }

  type(text) { this.#process.stdin.write(text); }

  /** What the terminal shows since the last command was typed, without that line. */
  get #screen() { return this.#shown.slice(this.#from).replaceAll('\r\n', '\n').replace(/^.*\n/, ''); }

  /** What the last command has written to standard error so far. */
  get errors() { return readFileSync(this.#errorFile, 'utf8'); }

  /**
   * Types a command and waits for its end. Returns what the terminal shows of it, what it wrote to standard error, which is
   * kept apart in a file, and its exit code. Standard output and what it asks are on the terminal.
   */
  run(line, seconds = 10) {
    this.#from = this.#shown.length;
    rmSync(this.#errorFile, { force: true });
    this.type(`{ ${line}; } 2>'${this.#errorFile}'\n`);
    const result = until(() => {
      const [, output, code] = this.#screen.match(/^(.*)<ended (\d+)>$/s) ?? [];
      return code && { output, errors: this.errors, code: Number(code) };
    }, () => `"${line}" did not end; the terminal shows: ${this.#screen}`, seconds);
    // The script may do something else first, and fail at that.
    result.catch(() => {});
    return result;
  }

  async sees(text) {
    await until(() => this.#screen.includes(text), () => `the terminal does not show "${text}", but: ${this.#screen}`);
  }

  async close() {
    this.#process.stdin.end();
    await this.#process.closed;
  }
}
