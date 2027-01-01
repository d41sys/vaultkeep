// Goes through what a user does with the vaultkeep command, on the real app and in a terminal, and says of every step
// whether it worked. Started by scripts/try-cli.sh, which says what is real and what is not.
//
//   node scripts/trial/try-cli.mjs, in the root of the repository

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { App } from './app.mjs';
import { start } from './processes.mjs';
import { Terminal, buildTerminal, shell, terminalApp } from './terminal.mjs';
import { Trial, currentCode, expect, invented } from './trial.mjs';
import { until } from './until.mjs';

const trial = new Trial('cli', ['work', 'aside']);
const { directory } = trial;
const step = (name, run) => trial.step(name, run);
const work = `${directory}/work`;
const data = `${directory}/VaultKeep`;
const vault = `${data}/vault.vaultkeep`;
const socket = `${data}/cli.sock`;

/** What each exit code stands for. A script of a user relies on them, so none may be left untried. */
const exitCodes = {
  0: 'done',
  1: 'failed: not saved, or a file that cannot be read',
  10: 'the app is not running, or access is off',
  11: 'the vault is locked, or there is none',
  12: 'not approved',
  13: 'no such item or field',
  14: 'more than one item or field matches',
  16: 'wrong master password, or a damaged file',
  64: 'wrong usage',
};
const seen = new Set();

const notReachable = 'VaultKeep is not running, or command-line access is off. Open VaultKeep and turn on command-line access in '
  + 'Settings, under Command Line.\n';
const waiting = 'Waiting for approval in VaultKeep…\n';
const locked = 'The vault is locked. Unlock it in VaultKeep and try again.\n';
const refused = 'Not approved in VaultKeep.\n';
const paused = 'VaultKeep is not asking for approval for a minute, after a request was refused or left unanswered. Try again '
  + 'later, or end the pause in VaultKeep\'s Settings, under Command Line.\n';

// The invented vault of Sources/TrialVault, as `list` prints it.
const row = (...fields) => `${fields.join('\t')}\n`;
const [bank, mail, deployBot, code] = [
  row('Ngân hàng Sông Hồng', '0900000000', 'https://nganhang.example'),
  row('Northwind Mail', 'mai.tran@example.com', 'https://mail.northwind.example'),
  row('Harbor Code', 'harbor-deploy-bot', 'https://code.harbor.example'),
  row('Harbor Code', 'maitran', 'https://code.harbor.example'),
];
// A card has the last digits of its number where a login has the username.
const [card, note, archived] = [
  row('Everyday Card', '4444', '', 'card'),
  row('Recovery Codes', '', '', 'note'),
  row('Closed Shop', 'mai', 'https://closed-shop.example'),
];
const noteText = 'Made-up 1111-2222\nMade-up 3333-4444';
const everything = [
  row('Cloud Kitchen', 'mai.tran@example.com', 'https://cloudkitchen.example'),
  row('Đặt vé Tàu Nhanh', 'mai.tran@example.com', 'https://tau-nhanh.example'),
  row('Department of Extraordinarily Long Service Names, Online Portal for Residents',
    'a.really.long.address.that.does.not.fit@residents.department.example',
    'https://residents.a-very-long-subdomain-name.department.example/account/sign-in'),
  card,
  deployBot, code,
  row('Home Wi-Fi', '', ''),
  bank, mail,
  row('Old Forum', 'mai', 'http://forum.test'),
  row('Paper Lantern Books', 'mai.tran@example.com', 'https://paperlantern.example'),
  note,
].join('');

const noSuchItem = 'No item matches. Name one by its full title or its identifier.\n';
const needsKind = 'No login matches, but a secure note or card does. Name it by its identifier, or '
  + 'with --kind note or --kind card where the command takes that.\n';
const done = (output = '', errors = '') => ({ output, errors, code: 0 });
const fails = (exitCode, errors) => ({ output: '', errors, code: exitCode });

/** Every command that reads, and what comes of it, with the app and without. `<id>`, `<code>` and `<n>` are never the same. */
const reads = [
  ['list', done(everything)],
  ['list "SONG hong"', done(bank)],
  ['list --url https://code.harbor.example/login', done(deployBot + code)],
  ['list "nothing like this"', done()],
  ['list forum --json', done('{"cards":[],"logins":[{"archived":false,"id":"<id>","kind":"login","tags":[],'
    + '"title":"Old Forum","urls":["http://forum.test"],"username":"mai"}],"notes":[]}\n')],
  ['list --kind note', done(note)],
  ['list --kind card --json', done('{"cards":[{"archived":false,"id":"<id>","kind":"card","last-digits":"4444","tags":[],'
    + '"title":"Everyday Card","urls":[],"username":""}],"logins":[],"notes":[]}\n')],
  ['list --archived', done(archived)],
  ['list "closed shop"', done()],
  ['get "ngân hàng sông hồng"', done('id: <id>\ntitle: Ngân hàng Sông Hồng\nusername: 0900000000\nurls: https://nganhang.example\n'
    + 'tags: tài chính\npassword: (hidden)\ncustom:Số tài khoản: 0000 1234 5678\ncustom:PIN: (hidden)\n'
    + 'notes:\nGọi tổng đài nếu quên mã PIN.\n')],
  ['get "Northwind Mail" --reveal', done('id: <id>\ntitle: Northwind Mail\nusername: mai.tran@example.com\n'
    + `urls: https://mail.northwind.example\ntags: personal\npassword: ${invented(0)}-2\ntotp: <code>\ntotp-secret: JBSWY3DPEHPK3PXP\n`)],
  ['get "Old Forum" --json', done('{"archived":false,"custom":[],"hidden":["password"],"id":"<id>","kind":"login","notes":"",'
    + '"tags":[],"title":"Old Forum",'
    + '"urls":["http://forum.test"],"username":"mai"}\n')],
  ['get "Recovery Codes"', done('id: <id>\nkind: note\ntitle: Recovery Codes\ntags: work\nnotes: (hidden)\n')],
  ['get "Recovery Codes" --kind note --field notes', done(`${noteText}\n`)],
  ['get "Recovery Codes" --field notes', fails(13, needsKind)],
  ['get "Everyday Card"', done('id: <id>\nkind: card\ntitle: Everyday Card\nholder: MAI TRAN\nnumber: (hidden)\nexpiry: 08/29\n'
    + 'code: (hidden)\npin: (hidden)\n')],
  ['get "Everyday Card" --reveal', done('id: <id>\nkind: card\ntitle: Everyday Card\nholder: MAI TRAN\nnumber: 5555 5555 5555 4444\n'
    + 'expiry: 08/29\ncode: 123\npin: 2468\n')],
  ['get "Closed Shop" --archived', done('id: <id>\narchived: yes\ntitle: Closed Shop\nusername: mai\n'
    + 'urls: https://closed-shop.example\npassword: (hidden)\n')],
  ['get "Closed Shop"', fails(13, noSuchItem)],
  ['get "Everyday Card" --kind note', fails(13, noSuchItem)],
  ['get "Northwind Mail" --field password', done(`${invented(0)}-2\n`)],
  ['get "Ngân hàng Sông Hồng" --field custom:PIN', done('240816\n')],
  ['get "Harbor Code" --username maitran --field urls', done('https://code.harbor.example\nhttps://harbor-code.test/login\n')],
  ['totp "Northwind Mail"', done('<code>\n', 'Seconds left: <n>\n')],
  ['totp "Northwind Mail" --json', done('{"code":"<code>","id":"<id>","remaining":<n>}\n')],
  ['get "Northwind"', fails(13, noSuchItem)],
  ['get "Old Forum" --field notes', fails(13, 'There is no such field, or it is empty.\n')],
  ['totp "Old Forum"', fails(13, 'There is no such field, or it is empty.\n')],
  ['get "Harbor Code"', fails(14, 'More than one login matches. Name one by its identifier:\n'
    + row('<id>', 'Harbor Code', 'harbor-deploy-bot') + row('<id>', 'Harbor Code', 'maitran'))],
];

let app;
/** The terminal that gets approved, and one that does not. */
let mine;
let other;

const hidden = (text, codes) => codes.reduce((left, code) => left.replaceAll(code, '<code>'), text)
  .replace(/[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/g, '<id>')
  .replace(/(Seconds left: |"remaining":)([1-9]|[12]\d|30)\b/g, '$1<n>');

/** The result of a `vaultkeep` command, checked, and its exit code noted. `ask` does what has to be done before it ends. */
async function check(terminal, line, wanted, ask = async () => {}, seconds) {
  const before = currentCode();
  const running = terminal.run(line, seconds);
  await ask();
  const { output, errors, code } = await running;
  const codes = [before, currentCode()];
  expect({ output: hidden(output, codes), errors: hidden(errors, codes), code }, wanted, line);
  seen.add(code);
}

/** Wrong usage: what exactly is wrong is worded by the argument parser, the usage follows. */
async function checkUsage(line, reason) {
  const { output, errors, code } = await mine.run(line);
  expect([output, code, errors.startsWith('Error: '), errors.includes(reason) || errors], ['', 64, true, true], line);
  seen.add(code);
}

async function openTerminals() {
  await Promise.all([mine, other].map((terminal) => terminal?.close()));
  [mine, other] = [await Terminal.open(directory, work), await Terminal.open(directory, work)];
}

trial.tidy = async () => {
  await openTerminals();
  await app.confirms(true);
  // Ends every approval and takes a prompt back.
  if (await app.shows('Lock the vault')) await app.menu('Lock Vault');
  await promptCloses();
  await app.unlock();
  await endPause();
};

async function settings() {
  await app.menu('Settings…');
  await app.click('Command Line');
  await app.find('Approved Terminals');
}

/** Clicks the switch for command-line access, which has to be `on` now. */
async function turnAccess(on) {
  await settings();
  await app.click(on ? '1' : '0', { role: 'AXCheckBox', window: 'Command Line' });
  await until(() => existsSync(socket) === !on, `the socket is ${on ? 'still' : 'not'} there`);
}

async function endPause() {
  await settings();
  if (await app.shows('End Pause')) await app.click('End Pause');
  await until(async () => !await app.shows('End Pause'), 'the pause did not end');
}

/** The prompt, once it is there: what it says next to each of its labels. */
async function prompt(title = 'Allow this terminal?') {
  await app.find(title);
  const texts = (await app.read()).filter((e) => e.window === 'Terminal Access').map((e) => e.value || e.label);
  return Object.fromEntries(['Action', 'Asked by', 'In the app'].map((label) => [label, texts[texts.indexOf(label) + 1]]));
}

async function promptCloses(seconds) {
  await until(async () => !(await app.read()).some((e) => e.window === 'Terminal Access'), 'the prompt did not close', seconds);
}

async function noPrompt() {
  expect((await app.read()).some((e) => e.window === 'Terminal Access'), false, 'a prompt');
}

async function allow() {
  await prompt();
  await app.click('Allow…');
}

async function refuse() {
  await prompt();
  await app.click('Don’t Allow');
}

const isApproved = async (terminal) => (await terminal.run('vaultkeep status')).output.includes('Terminal approved: yes');

/** Has `terminal` approved in an unlocked app, whatever an earlier step has left. */
async function approve(terminal) {
  await app.unlock();
  if (!await isApproved(terminal)) await check(terminal, 'vaultkeep list', done(everything, waiting), allow);
  await app.asked();
}

/** Name, size, times and content of all there is of the vault. */
function files() {
  return readdirSync(data, { recursive: true }).sort().map((name) => {
    const { size, mtimeMs, ctimeMs, ino } = statSync(`${data}/${name}`);
    const file = statSync(`${data}/${name}`).isFile();
    return `${name} ${size} ${mtimeMs} ${ctimeMs} ${ino} ${file ? createHash('sha256').update(readFileSync(`${data}/${name}`)).digest('hex') : ''}`;
  });
}

async function withoutTheApp() {
  await step('Without the app, commands say what to do (10)', async () => {
    for (const command of ['status', 'list', 'copy "Old Forum"', 'lock']) {
      await check(mine, `vaultkeep ${command}`, fails(10, notReachable));
    }
  });

  await step('Passwords and passphrases are generated without the app', async () => {
    const generate = async (options, pattern) => {
      const lines = (await mine.run(`for i in 1 2; do vaultkeep generate ${options}; done`)).output.trimEnd().split('\n');
      if (lines.length !== 2 || lines[0] === lines[1] || !lines.every((line) => pattern.test(line))) {
        throw new Error(`generate ${options}: ${lines.join(' | ')}`);
      }
    };
    await generate('', /^[!-~]{20}$/);
    await generate('--length 64 --no-symbols --no-ambiguous', /^[a-zA-Z2-9]{64}$/);
    await generate('--words 5', /^[a-z]+(-[a-z]+){4}$/);
  });

  await step('Wrong usage prints nothing on standard output (64)', async () => {
    await checkUsage('vaultkeep', 'Missing command.');
    await checkUsage('vaultkeep unlock', 'Unexpected argument');
    await checkUsage('vaultkeep generate --length 7', '--length must be 8 to 128.');
    await checkUsage('vaultkeep get', 'Missing expected argument');
    await checkUsage('vaultkeep get "$NOT_SET"', '<item> is empty.');
    await checkUsage('vaultkeep get Mail --json --field password', '--json cannot be combined with --field.');
  });
}

async function turningItOn() {
  await step('Access is off until it is turned on in Settings', async () => {
    await check(mine, 'vaultkeep status', fails(10, notReachable));
    await turnAccess(false);
    expect((statSync(socket).mode & 0o777).toString(8), '600', 'who may use the socket');
  });

  await step('Without a vault, the command says so (11)', async () => {
    await check(mine, 'vaultkeep status', done('Vault: none\nTerminal approved: no\n'));
    await check(mine, 'vaultkeep list', fails(11, 'There is no vault yet. Create one in VaultKeep.\n'));
    await check(mine, 'vaultkeep lock', done());
  });
}

async function approving() {
  await step('While the vault is locked nothing is read and nothing is asked (11)', async () => {
    await check(mine, 'vaultkeep status', done('Vault: locked\nTerminal approved: no\n'));
    await check(mine, 'vaultkeep status --json', done('{"grant":false,"vault":"locked"}\n'));
    for (const command of ['list', 'get "Old Forum"', 'totp "Northwind Mail"', 'copy "Old Forum"']) {
      await check(mine, `vaultkeep ${command}`, fails(11, locked));
    }
    await check(mine, 'vaultkeep lock', done());
    await noPrompt();
  });

  await step('The first command that reads has the app ask, and is answered once that is allowed', async () => {
    await app.unlock();
    await check(mine, 'vaultkeep status', done('Vault: unlocked\nTerminal approved: no\n'));
    await check(mine, 'vaultkeep list', done(everything, waiting), async () => {
      expect(await prompt(), { Action: 'List your items', 'Asked by': shell, 'In the app': terminalApp(directory) }, 'the prompt');
      await until(() => mine.errors === waiting, 'the terminal does not say that it is waiting');
      await trial.look('prompt');
      // No button is the default, so that a key pressed as the window comes up allows nothing.
      await app.type('\r');
      expect((await prompt()).Action, 'List your items', 'the prompt after Return');
      expect(await app.asked(), [], 'what the system was asked to confirm before Allow');
      await app.click('Allow…');
    });
    await promptCloses();
    expect(await app.asked(), ['let this terminal session read your items, including notes and cards, and change them'],
      'what the system was asked to confirm');
    await check(mine, 'vaultkeep status', done('Vault: unlocked\nTerminal approved: yes\n'));
    await settings();
    await app.find(terminalApp(directory), { window: 'Command Line' });
    await trial.look('approved');
  });

  await step('The approval covers pipes and scripts in that terminal, without another question', async () => {
    await approve(mine);
    await check(mine, 'vaultkeep list | tail -1', done(everything.split('\n').at(-2) + '\n'));
    writeFileSync(`${work}/script`, '#!/bin/sh\npassword=$(vaultkeep get "Old Forum" --field password) || exit\necho "[$password]"\n', { mode: 0o755 });
    await check(mine, './script', done(`[${invented(8)}]\n`));
    await check(mine, 'vaultkeep list > list', done());
    expect(readFileSync(`${work}/list`, 'utf8'), everything, 'the list in a file');
    expect(await app.asked(), [], 'what the system was asked to confirm');
  });
}

async function using() {
  await step('list, get and totp print what is in the vault, and fail with 13 and 14', async () => {
    await approve(mine);
    for (const [command, wanted] of reads) await check(mine, `vaultkeep ${command}`, wanted);
  });

  await step('A login is found by the identifier that list --json gives', async () => {
    await approve(mine);
    const { logins } = JSON.parse((await mine.run('vaultkeep list --json')).output);
    expect(logins.length, 10, 'the number of logins');
    const { id } = logins.find((login) => login.username === 'harbor-deploy-bot');
    await check(mine, `vaultkeep get ${id} --field password`, done(`${invented(3)}\n`));
  });

  await step('copy has the app copy, and prints nothing of it', async () => {
    await approve(mine);
    const copied = done('', 'Copied to the clipboard. VaultKeep clears it after a while, and when it locks.\n');
    await check(mine, 'vaultkeep copy "Northwind Mail"', copied);
    expect(await app.clipboard(), `${invented(0)}-2`, 'the clipboard');
    await check(mine, 'vaultkeep copy "Harbor Code" --username maitran --field urls', copied);
    expect(await app.clipboard(), 'https://code.harbor.example\nhttps://harbor-code.test/login', 'the clipboard');
    await check(mine, 'vaultkeep copy "Everyday Card" --kind card', copied);
    expect(await app.clipboard(), '5555 5555 5555 4444', 'the number of the card');
    await check(mine, 'vaultkeep copy "Recovery Codes"', fails(13, needsKind));
    await check(mine, 'vaultkeep copy "Recovery Codes" --kind note', copied);
    expect(await app.clipboard(), noteText, 'the text of the secure note');
    await check(mine, 'vaultkeep copy "Closed Shop" --archived', copied);
    expect(await app.clipboard(), 'Made-up-closed', 'the password of the archived login');
    await check(mine, 'vaultkeep copy "Old Forum" --field notes', fails(13, 'There is no such field, or it is empty.\n'));
    expect(await app.clipboard(), 'Made-up-closed', 'the clipboard after a failure');
  });
}

async function refusing() {
  await step('Another terminal has to ask for itself; refused, it gets nothing, and nobody may ask for a minute (12)', async () => {
    await approve(mine);
    await check(other, 'vaultkeep get "Old Forum" --reveal', fails(12, waiting + refused), async () => {
      expect((await prompt()).Action, 'Show the login “Old Forum”, with its password and other secrets', 'the prompt');
      await refuse();
    });
    await promptCloses();
    await check(other, 'vaultkeep list', fails(12, paused));
    await noPrompt();
    await check(mine, 'vaultkeep list forum', done(row('Old Forum', 'mai', 'http://forum.test')));
    await settings();
    await app.find('Approval prompts are paused');
    await trial.look('paused');
    await endPause();
  });

  await step('The question says which value of a card is asked for, and that the archive is (12)', async () => {
    await app.unlock();
    for (const [command, action] of [
      ['get "Everyday Card" --kind card --field code', 'Read the security code of the card “Everyday Card”'],
      ['list --archived', 'List the items in your archive'],
    ]) {
      await check(other, `vaultkeep ${command}`, fails(12, waiting + refused), async () => {
        expect((await prompt()).Action, action, 'the prompt');
        await refuse();
      });
      await promptCloses();
      await endPause();
    }
  });

  await step('The question comes up also while the app is hidden (12)', async () => {
    await app.unlock();
    await app.whileHidden(() => check(other, 'vaultkeep list', fails(12, waiting + refused), refuse));
    await promptCloses();
    await endPause();
  });

  await step('Allow is not enough without the system\'s confirmation (12)', async () => {
    await app.unlock();
    await app.asked();
    await app.confirms(false);
    await check(other, 'vaultkeep list', fails(12, waiting + refused), allow);
    await app.confirms(true);
    expect((await app.asked()).length, 1, 'times the system was asked to confirm');
    expect(await isApproved(other), false, 'whether the terminal is approved');
    await endPause();
  });

  await step('One question at a time (12); Ctrl-C takes it back, and doing that twice starts the pause', async () => {
    await approve(mine);
    const third = await Terminal.open(directory, work);
    for (const what of ['first', 'second']) {
      const { code } = await interrupted(other, 'vaultkeep list', async () => {
        await prompt();
        if (what === 'first') {
          await check(third, 'vaultkeep list', fails(12, 'VaultKeep is already asking about another command. Answer that first and try again.\n'));
        }
      });
      expect(code, 130, `the exit code of the ${what} command`);
      await promptCloses();
    }
    await check(third, 'vaultkeep list', fails(12, paused));
    await third.close();
    await endPause();
  });

  await step('A program that another app starts without a terminal is approved for one command only', async () => {
    await app.unlock();
    await app.asked();
    const output = `${work}/from-an-app`;
    rmSync(output, { force: true });
    const opened = start('/usr/bin/open', ['-n', '-g', '-W', '--env', `VAULTKEEP_TRIAL_DIRECTORY=${directory}`, '--stdout', output,
      terminalApp(directory), '--args', '/bin/sh', '-c', '"$0" list forum; echo "code $?"; "$0" list; echo "code $?"',
      `${directory}/VaultKeep.app/Contents/Helpers/vaultkeep`], { stdio: ['ignore', 'ignore', 'ignore'] });
    expect((await prompt('Allow this command?')).Action, 'List your items matching “forum”', 'the prompt');
    await trial.look('one-command');
    await app.click('Allow…');
    await until(async () => (await app.read()).some((e) => e.value === 'List your items'), 'the second command did not ask');
    await app.click('Don’t Allow');
    await opened.closed;
    expect(readFileSync(output, 'utf8'), `${row('Old Forum', 'mai', 'http://forum.test')}code 0\ncode 12\n`, 'what the program printed');
    expect(await app.asked(), ['answer one vaultkeep command'], 'what the system was asked to confirm');
    await endPause();
  });

  await step('A question nobody answers closes after a minute (12)', async () => {
    await app.unlock();
    const asked = Date.now();
    await check(other, 'vaultkeep list', fails(12, `${waiting}Not approved: nobody answered in VaultKeep in time.\n`), prompt, 75);
    const seconds = (Date.now() - asked) / 1000;
    if (seconds < 59 || seconds > 65) throw new Error(`it closed after ${seconds} seconds`);
    await promptCloses();
    await endPause();
  });
}

/** Ctrl-C while `line` runs, after `first`. */
async function interrupted(terminal, line, first) {
  const running = terminal.run(line);
  await first();
  terminal.type('\x03');
  return running;
}

async function ending() {
  await step('Revoking an approval in Settings ends it', async () => {
    await approve(mine);
    await settings();
    await app.click('Revoke');
    await app.find('No terminal is approved.');
    expect(await isApproved(mine), false, 'whether the terminal is approved');
    await check(mine, 'vaultkeep list', done(everything, waiting), allow);
  });

  await step('lock locks the vault, empties the clipboard and ends the approval', async () => {
    await approve(mine);
    await mine.run('vaultkeep copy "Old Forum"');
    expect(await app.clipboard(), invented(8), 'the clipboard');
    await check(mine, 'vaultkeep lock', done());
    await app.find('Master password', { role: 'AXTextField' });
    expect(await app.clipboard(), '', 'the clipboard');
    await check(mine, 'vaultkeep list', fails(11, locked));
    await app.unlock();
    await check(mine, 'vaultkeep status', done('Vault: unlocked\nTerminal approved: no\n'));
  });

  await step('lock does not lock while changes cannot be saved, and does once they can (1)', async () => {
    await app.unlock();
    chmodSync(data, 0o500);
    try {
      await app.click('Remove from favorites');
      await app.find('Try Again');
      await check(mine, 'vaultkeep lock', fails(1, 'The vault was not locked: changes in VaultKeep could not be saved. See the app.\n'));
      await check(mine, 'vaultkeep status', done('Vault: unlocked\nTerminal approved: no\n'));
      await trial.look('not-saved');
    } finally {
      chmodSync(data, 0o700);
    }
    await check(mine, 'vaultkeep lock', done());
    await app.unlock();
    const labels = (await app.read()).map((e) => e.label);
    expect(labels.indexOf('Items') < labels.indexOf('Ngân hàng Sông Hồng, 0900000000'), true, 'whether the change was kept');
  });

  await step('Locking the vault takes an open question back (11)', async () => {
    await app.unlock();
    await check(mine, 'vaultkeep list', fails(11, waiting + locked), async () => {
      await prompt();
      await app.menu('Lock Vault');
    });
    await promptCloses();
  });

  await step('Turning access off ends approvals and closes the socket (10)', async () => {
    await approve(mine);
    await turnAccess(true);
    await check(mine, 'vaultkeep list', fails(10, notReachable));
    await turnAccess(false);
    expect(await isApproved(mine), false, 'whether the terminal is approved');
  });
}

/** Direct Mode: a file is read with the master password, and nothing else is needed. */
async function withAFile() {
  const from = `--vault ${JSON.stringify(vault)}`;
  const enter = (terminal, password) => async () => {
    await terminal.sees('Master password: ');
    terminal.type(`${password}\n`);
  };
  /** The question stays on the terminal, without what was typed. */
  const asked = (wanted) => ({ ...wanted, output: `Master password: \n${wanted.output}` });

  await step('With --vault and the master password, the same is read from the file, without the app and without a change', async () => {
    expect(app.isClosed, true, 'whether the app is closed');
    const before = files();
    for (const [command, wanted] of reads) await check(mine, `vaultkeep ${command} ${from}`, asked(wanted), enter(mine, 'trial'));
    expect(files(), before, 'the files');
  });

  await step('A backup is read the same way, also with the password from a pipe', async () => {
    execFileSync('/bin/cp', [vault, `${work}/a copy`]);
    await check(mine, 'vaultkeep list --vault "a copy"', asked(done(everything)), enter(mine, 'trial'));
    await check(mine, 'echo trial | vaultkeep get "Old Forum" --field password --vault "a copy" --password-stdin', done(`${invented(8)}\n`));
  });

  await step('A wrong password and a damaged file fail (16), and so does a missing one (1)', async () => {
    await check(mine, `vaultkeep list ${from}`, asked(fails(16, 'Wrong master password, or the file is damaged.\n')), enter(mine, 'tria'));
    writeFileSync(`${work}/half`, readFileSync(vault).subarray(0, 700));
    writeFileSync(`${work}/not a vault`, 'hello\n');
    for (const file of ['half', 'not a vault']) {
      await check(mine, `vaultkeep list --vault "${file}"`, asked(fails(16, 'This file is damaged, or is not a vault file.\n')), enter(mine, 'trial'));
    }
    const { output, errors, code } = await mine.run('vaultkeep list --vault missing');
    expect([output, errors.startsWith('The file cannot be read: '), code], ['', true, 1], 'a missing file');
    seen.add(code);
  });

  await step('Ctrl-C at the master password ends the command, and the terminal shows again what is typed', async () => {
    const echoes = 'stty -a | tr -s "[:space:]" "\\n" | grep -cx echo';
    expect((await mine.run(echoes)).output, '1\n', 'whether typing is shown before');
    const { output, errors } = await interrupted(mine, `vaultkeep list ${from}`, () => mine.sees('Master password: '));
    expect([output.trim(), errors], ['Master password:', ''], 'what the command printed');
    expect((await mine.run(echoes)).output, '1\n', 'whether typing is shown after');
  });

  await step('What needs the app is wrong usage with --vault, and so is asking without a terminal (64)', async () => {
    for (const command of ['status', 'lock', 'copy "Old Forum"', 'generate']) {
      await checkUsage(`vaultkeep ${command} ${from}`, 'Unknown option \'--vault\'');
    }
    await checkUsage('vaultkeep list --password-stdin', '--password-stdin needs --vault.');
    const command = start(`${directory}/VaultKeep.app/Contents/Helpers/vaultkeep`, ['list', '--vault', vault], { stdio: ['ignore', 'pipe', 'pipe'] });
    let printed = '';
    for (const stream of [command.stdout, command.stderr]) stream.on('data', (text) => { printed += text; });
    expect(await command.closed, 64, 'the exit code without a terminal');
    if (!printed.includes('There is no terminal to ask for the password on.')) throw new Error(`without a terminal: ${printed}`);
  });
}

trial.close = async () => {
  await mine?.close();
  await other?.close();
};

await trial.run(async () => {
  mkdirSync(work);
  if (!await step('A terminal opens', openTerminals)) return 'the others need a terminal';
  await withoutTheApp();

  // First without the vault that the build has made.
  renameSync(data, `${directory}/aside`);
  const open = async () => { app = trial.app = await App.open(directory, trial.driver); };
  if (!await step('The app starts', open)) return 'the others need the app';
  await turningItOn();
  await app.quit();
  rmSync(data, { recursive: true });
  renameSync(`${directory}/aside`, data);

  const openAgain = async () => {
    await open();
    // Access is still on, but the app is not listening from its first moment.
    await until(() => existsSync(socket), 'the socket is not there');
  };
  if (!await step('The app starts again, with a vault and with access still on', openAgain)) return 'the others need the app';
  await approving();
  await using();
  await refusing();
  await ending();
  await app.quit();
  await withAFile();

  await step('Every exit code was seen', async () => {
    expect([...seen].sort((a, b) => a - b), Object.keys(exitCodes).map(Number), 'the exit codes');
  });
}, () => [buildTerminal(directory)]);
