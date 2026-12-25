// Goes through what a user does with VaultKeep in Chrome, on the real app, extension and browser host, and says of every
// step whether it worked. Started by scripts/try-chrome.sh, which says what is real and what is not.
//
//   node scripts/trial/try-chrome.mjs, in the root of the repository

import { createHmac } from 'node:crypto';
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, readdirSync, rmSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { App } from './app.mjs';
import { Chrome } from './chrome.mjs';
import { isStopping, lockFolder, start, stopAll } from './processes.mjs';
import { openSite } from './site.mjs';
import { until } from './until.mjs';

const directory = `${process.cwd()}/.build/trial-chrome`;
const driver = `${directory}/driver.dylib`;
const extension = `${process.cwd()}/Extensions/Chrome`;
const pictures = `${directory}/pictures`;
const takesPictures = process.env.PICTURES === '1';

// The invented vault of Sources/TrialVault.
const masterPassword = 'trial';
const invented = (index) => `Made-up-${index}-${index * 7919}`;
const forum = { url: 'http://forum.test', title: 'Old Forum', username: 'mai', password: invented(8) };
const mail = { url: 'https://mail.northwind.example', title: 'Northwind Mail', username: 'mai.tran@example.com', password: `${invented(0)}-2` };
const codeSecret = Buffer.from('48656c6c6f21deadbeef', 'hex'); // JBSWY3DPEHPK3PXP
const shop = { url: 'https://shop.example', title: 'shop.example', username: 'linh', password: crypto.randomUUID() };
const club = { url: 'https://club.example', title: 'club.example', username: 'linh@example.com' };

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

function expect(actual, wanted, what) {
  const [a, w] = [JSON.stringify(actual), JSON.stringify(wanted)];
  if (a !== w) throw new Error(`${what}: expected ${w}, got ${a}`);
}

const pause = (seconds) => new Promise((resolve) => { setTimeout(resolve, seconds * 1000); });

let app;
let chrome;
let site;
let page;
let failed = 0;
/** Never comes: once stopping, the script only waits for its end. */
const stopped = new Promise(() => {});
let passed = 0;

async function picture(name, dark = false) {
  mkdirSync(pictures, { recursive: true });
  const path = `${pictures}/${name}-${dark ? 'dark' : 'light'}`;
  if (page?.isOpen) { await page.dark(dark); await page.picture(`${path}-chrome.png`); }
  if (app && !app.isClosed) { await app.dark(dark); await pause(0.3); await app.pictures(`${path}-app`); }
}

/** With PICTURES=1: what is on screen now, light and dark. */
async function look(name) {
  if (!takesPictures) return;
  await picture(name, true);
  await picture(name);
}

/** Opens `url` in the tab this step uses. */
async function visit(url) {
  await page?.close();
  page = await chrome.tab(url);
}

/** Runs one step and prints how it went. Returns whether it worked. */
async function step(name, run) {
  try {
    await run();
    if (isStopping()) await stopped;
    passed += 1;
    console.log(`PASS  ${name}`);
    return true;
  } catch (error) {
    // It failed because the app and Chrome were ended under it.
    if (isStopping()) await stopped;
    failed += 1;
    console.log(`FAIL  ${name}\n      ${error.message}`);
    await picture(`failed-${passed + failed}`).catch(() => {});
    await tidy().catch(() => {});
    return false;
  }
}

/** What a failed step left behind must not make the next one fail. */
async function tidy() {
  await chrome.closeExtensionPages();
  await app.confirms(true);
  await app.asked();
  for (const button of ['Not now', 'Deny']) {
    if ((await app.read()).some((e) => e.label === button)) await app.click(button);
  }
  await unlock();
}

async function unlock() {
  if ((await app.read()).some((e) => e.label === 'Lock the vault')) return;
  await app.click('Master password', { role: 'AXTextField' });
  await app.type(`${masterPassword}\r`);
  await app.find('Search logins and tools…');
}

/** Clicks Connect in the toolbar popup and returns the window that opens. */
async function connect() {
  const popup = await chrome.popup();
  await popup.clickButton('Connect to VaultKeep');
  return chrome.extensionPage('connect.html');
}

/** Clicks Connect and returns the code each side shows, without the space. */
async function requestConnection() {
  const connection = await connect();
  await connection.sees('Check that VaultKeep shows the same code');
  const shown = (await connection.eval('document.getElementById("code").textContent')).replace(' ', '');
  await app.find('Connect browser extension?');
  // Read out digit by digit.
  const code = (await app.read()).map((e) => e.value || e.label).find((text) => /^(\d ){5}\d$/.test(text))?.replaceAll(' ', '');
  return { connection, shown, code };
}

async function approveConnection() {
  const { connection, shown, code } = await requestConnection();
  expect(code, shown, 'the code in the app');
  page = connection;
  await look('connect');
  page = undefined;
  await app.click('Approve');
  await connection.sees('Connected to VaultKeep.');
  await until(() => !connection.isOpen, 'the connect window did not close by itself');
  const asked = await app.asked();
  expect(asked, [`connect the browser that shows the code ${code.slice(0, 3)} ${code.slice(3)}`], 'what the system was asked to confirm');
}

/** Picks `login` from VaultKeep's menu in the login page of its site, submits, and checks what the site received. */
async function fillAndSubmit(login) {
  await visit(`${login.url}/login`);
  const items = await page.openMenu('username');
  expect(items, [login.title + login.username], 'the logins offered');
  await page.pick(login.title);
  await until(() => page.value('password'), 'nothing was filled');
  expect([await page.value('username'), await page.value('password')], [login.username, login.password], 'the filled fields');
  await submit('Sign in', { username: login.username, password: login.password });
  await noPrompt();
}

/** Clicks `button`, or presses Enter if there is none. */
async function submit(button, fields) {
  site.submitted();
  await (button ? page.clickButton(button) : page.pressEnter());
  await page.sees('Thank you');
  expect(site.submitted(), [fields], 'what the site received');
}

async function noPrompt() {
  await pause(1.5);
  const windows = (await app.read()).filter((e) => e.window === 'Browser Request').map((e) => e.value || e.label);
  expect(windows, [], 'windows asking about the browser');
}

/** Submits a login typed by hand and waits for the app to ask about it. */
async function typeAndSubmit(login, button = 'Sign in') {
  await visit(`${login.url}/login`);
  await page.type('username', login.username);
  await page.type('password', login.password);
  await submit(button, { username: login.username, password: login.password });
  await app.find('Save this login?');
  await app.find(`${login.url}/login`);
}

async function promptCloses() {
  await until(async () => !(await app.read()).some((e) => e.window === 'Browser Request'), 'the app\'s prompt did not close');
}

const badge = () => chrome.worker('chrome.action.getBadgeText({})');

function currentCode() {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
  const mac = createHmac('sha1', codeSecret).update(counter).digest();
  return String((mac.readUInt32BE(mac[19] & 15) & 0x7fffffff) % 1_000_000).padStart(6, '0');
}

async function steps() {
  await step('Chrome says how to set it up while the app is not registered', async () => {
    await unlock();
    const connection = await connect();
    await connection.sees('Chrome is not set up for VaultKeep. In VaultKeep, open Settings, Browser, and click Connect Chrome.');
    await connection.close();
  });

  await step('"Connect Chrome" in the app\'s Settings registers the browser host', async () => {
    await app.menu('Settings…');
    await app.click('Browser');
    await app.click('Connect Chrome');
    const file = `${directory}/Google/Chrome/NativeMessagingHosts/dev.vaultkeep.browser.json`;
    await app.find(file);
    await look('registered');
    expect(JSON.parse(readFileSync(file, 'utf8')).path, `${directory}/VaultKeep.app/Contents/Helpers/vaultkeep-browser-host`, 'the registered host');
  });

  await step('Connecting to a locked vault says to unlock it', async () => {
    await app.menu('Lock Vault');
    const connection = await connect();
    await connection.sees('VaultKeep is locked. Unlock it, then try again.');
    await connection.close();
    await unlock();
  });

  await step('A refused connection leaves Chrome unconnected', async () => {
    const { connection } = await requestConnection();
    await app.click('Deny');
    await connection.sees('Not connected: the request was refused in VaultKeep');
    expect(await app.asked(), [], 'what the system was asked to confirm');
    await connection.close();
  });

  await step('Approving is not enough without the system\'s confirmation', async () => {
    const { connection } = await requestConnection();
    await app.confirms(false);
    await app.click('Approve');
    await connection.sees('Not connected: the request was refused in VaultKeep');
    await app.confirms(true);
    expect((await app.asked()).length, 1, 'times the system was asked to confirm');
    await connection.close();
  });

  await step('Closing the window in Chrome takes the request back', async () => {
    const { connection } = await requestConnection();
    await connection.close();
    await promptCloses();
  });

  await step('Chrome and the app show the same code, and approving it connects', approveConnection);

  await step('The page\'s menu fills a login, which is submitted without a question', () => fillAndSubmit(forum));

  await step('A login saved for https is not offered on http', async () => {
    await visit(`${mail.url.replace('https', 'http')}/login`);
    expect(await page.openMenu('username'), ['No saved logins for this site.'], 'the menu');
  });

  await step('The toolbar popup lists the site\'s login and fills it', async () => {
    await visit(`${mail.url}/login`);
    const popup = await chrome.popup();
    await popup.sees(mail.title);
    await popup.sees(mail.username);
    await popup.clickButton('Fill');
    await until(() => page.value('password'), 'nothing was filled');
    expect([await page.value('username'), await page.value('password')], [mail.username, mail.password], 'the filled fields');
    await until(() => !popup.isOpen, 'the popup did not close');
  });

  await step('The toolbar popup has the app copy a password', async () => {
    await visit(`${mail.url}/login`);
    const popup = await chrome.popup();
    await popup.clickButton('Copy password');
    await popup.sees('Password copied');
    expect(await app.clipboard(), mail.password, 'the clipboard');
    await popup.close();
  });

  await step('A one-time code is filled', async () => {
    await visit(`${mail.url}/code`);
    await page.openMenu('code');
    const before = currentCode();
    await page.pick(mail.title);
    const filled = await until(() => page.value('code'), 'nothing was filled');
    // The code may have changed in between.
    if (filled !== before) expect(filled, currentCode(), 'the filled code');
  });

  await step('A new login is offered to the app, saved, and filled the next time', async () => {
    await typeAndSubmit(shop);
    await look('save');
    await app.click('Save as new');
    await promptCloses();
    await fillAndSubmit(shop);
  });

  await step('A changed password updates the login', async () => {
    shop.password = crypto.randomUUID();
    await typeAndSubmit(shop);
    await look('update');
    await app.click('Update');
    await promptCloses();
    await fillAndSubmit(shop);
  });

  await step('Enter submits too; "Not now" saves nothing and is not reported as a failure', async () => {
    await typeAndSubmit({ ...shop, username: 'someone-else' }, null);
    await app.click('Not now');
    await promptCloses();
    expect(await badge(), '', 'the count on the toolbar button');
    await visit(`${shop.url}/login`);
    expect(await page.openMenu('username'), [shop.title + shop.username], 'the logins offered');
  });

  await step('A page that submits by itself gets no question', async () => {
    site.submitted();
    await visit(`${shop.url}/self-submitting`);
    await page.sees('Thank you');
    expect(site.submitted(), [{ username: 'planted', password: 'planted-by-the-page' }], 'what the site received');
    await noPrompt();
  });

  await step('A strong password is generated on a sign-up page, kept in the app, saved and filled', async () => {
    await visit(`${club.url}/signup`);
    await page.type('email', club.username);
    await page.openMenu('password');
    await look('generate');
    await page.pick('Generate strong password');
    club.password = await until(() => page.value('password'), 'nothing was filled');
    expect(club.password.length, 20, 'the length of the password');
    expect(await page.value('confirm'), club.password, 'the repeated password');
    // Before the form is submitted: it must not be lost if the login is never saved.
    await app.click('Search logins and tools…', { role: 'AXTextField' });
    await app.type('Generated Passwords\r');
    await app.find('club.example');
    await app.click('Show password', { window: 'Generated Passwords' });
    await app.find(club.password, { window: 'Generated Passwords' });
    await look('generated');
    await submit('Create account', { email: club.username, password: club.password, confirm: club.password });
    await app.find('Save this login?');
    await app.click('Save as new');
    await promptCloses();
    await fillAndSubmit(club);
  });

  await step('While the vault is locked, the page says so and an unsaved login is reported without its password', async () => {
    await app.menu('Lock Vault');
    await visit(`${shop.url}/login`);
    expect(await page.openMenu('username'), ['Unlock VaultKeep to fill passwords.'], 'the menu');
    const lost = { username: 'typed-while-locked', password: crypto.randomUUID() };
    await visit(`${shop.url}/login`);
    await page.type('username', lost.username);
    await page.type('password', lost.password);
    await submit('Sign in', lost);
    await until(async () => await badge() === '1', 'no count on the toolbar button');
    const popup = await chrome.popup();
    await popup.sees('Not checked: VaultKeep was locked.');
    await popup.sees(lost.username);
    if ((await popup.eval('document.documentElement.outerHTML')).includes(lost.password)) throw new Error('the popup holds the password');
    await popup.clickButton('Dismiss');
    await until(async () => await badge() === '', 'the count stayed');
    await popup.close();
  });

  await step('Once unlocked, Chrome is still connected, without another approval', async () => {
    await unlock();
    await fillAndSubmit(shop);
    expect(await app.asked(), [], 'what the system was asked to confirm since Chrome was connected');
  });

  await step('With the app closed, the popup says to open it', async () => {
    await app.quit();
    const popup = await chrome.popup();
    await popup.sees('Open VaultKeep on this Mac to use your passwords.');
    await popup.close();
  });

  await step('After a restart of the app and a new approval, saved logins are still there', async () => {
    app = await App.open(directory, driver);
    await unlock();
    // An unsigned build does not keep approvals. The first answer of the app tells the extension.
    const popup = await chrome.popup();
    await until(async () => /no longer connected|Connect this browser/.test(await popup.text()), 'the popup does not say that Chrome is not connected');
    await popup.close();
    await approveConnection();
    await fillAndSubmit(shop);
    await fillAndSubmit(club);
    await fillAndSubmit(forum);
  });
}

/** The vault, settings, browser profile and what else a run leaves, so that every run starts the same. */
function clean() {
  const names = ['VaultKeep', 'Google', 'settings.plist', 'site.key', 'site.crt',
    // From a build that was stopped.
    ...readdirSync(directory).filter((name) => name.startsWith('bundle.'))];
  for (const name of names) rmSync(`${directory}/${name}`, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}

/** Builds the app with its vault, and the driver. Returns whether that worked; if not, it has printed why. */
async function build() {
  const log = openSync(`${directory}/build.log`, 'w');
  const run = async (program, ...args) => {
    const code = await start(program, args, {
      env: { ...process.env, NO_OPEN: '1', TRIAL_NAME: 'chrome' }, stdio: ['ignore', log, log],
    }).closed;
    if (isStopping()) await stopped;
    return code;
  };
  const code = await run('/bin/sh', 'scripts/trial.sh', '10')
    || await run('clang', '-fobjc-arc', '-Wall', '-dynamiclib', '-framework', 'AppKit', '-framework', 'LocalAuthentication',
      '-o', driver, 'scripts/trial/driver.m');
  closeSync(log);
  if (code !== 0) console.error(`${readFileSync(`${directory}/build.log`, 'utf8')}\nthe build failed (${code})`);
  return code === 0;
}

/** Ends the run before its time, with the exit code a shell gives for that signal. */
async function stop(signalNumber) {
  await stopAll();
  clean();
  process.exit(128 + signalNumber);
}

// Before anything that changes the folder, which may be another run's.
mkdirSync(directory, { recursive: true });
if (!lockFolder(directory)) {
  console.error('this trial is running already');
  process.exit(1);
}
for (const [name, number] of [['SIGHUP', 1], ['SIGINT', 2], ['SIGTERM', 15]]) process.on(name, () => stop(number));
// Nobody reads on, as with `| head`: the same as SIGPIPE, which Node ignores.
for (const output of [process.stdout, process.stderr]) output.on('error', () => stop(13));

const before = registrations();
clean();
rmSync(pictures, { recursive: true, force: true });
if (!await build()) {
  clean();
  process.exit(1);
}
const started = await step('The app and Chrome start', async () => {
  site = await openSite(directory);
  app = await App.open(directory, driver);
  chrome = await Chrome.open({ path: process.env.CHROME_FOR_TESTING, directory, extension, site });
});
if (started) await steps();
await chrome?.quit();
await app?.quit();
site?.close();
await step('The registrations of your own browsers are as they were', async () => { expect(registrations(), before, 'registrations'); });
await stopAll();
clean();

console.log(`\n${passed} of ${passed + failed} steps passed${started ? '' : '; the others need the app and Chrome'}`);
if (existsSync(pictures)) console.log(`pictures: ${pictures}`);
process.exit(failed ? 1 : 0);
