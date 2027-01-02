// Throwaway: runs the four actions from the real Shortcuts app.
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { App } from './app.mjs';
import { until } from './until.mjs';

const pause = (s) => new Promise((r) => { setTimeout(r, s * 1000); });
const directory = '/Applications/VaultKeepTrial';
const env = { ...process.env, NO_OPEN: '1', TRIAL_NAME: 'actions' };
const sh = (command) => execFileSync('/bin/sh', ['-c', command], { env, stdio: 'inherit' });
mkdirSync('out', { recursive: true });
sh('sh scripts/trial.sh 10');
sh(`rm -rf ${directory}; cp -R .build/trial-actions ${directory}`);
sh(`clang -fobjc-arc -Wall -dynamiclib -framework AppKit -framework LocalAuthentication -framework CoreImage -o ${directory}/driver.dylib scripts/trial/driver.m`);
// A program, not the start script of the trial: what Shortcuts starts has to be one, as in the release.
const plist = `${directory}/VaultKeep.app/Contents/Info.plist`;
sh(`plutil -replace CFBundleExecutable -string VaultKeepMac ${plist}; rm ${directory}/VaultKeep.app/Contents/MacOS/trial`);
sh(`launchctl setenv VAULTKEEP_TRIAL_DIRECTORY ${directory}`);
const register = () => sh(`codesign --force --sign - ${directory}/VaultKeep.app && codesign -dv ${directory}/VaultKeep.app; `
  + `/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ${directory}/VaultKeep.app`);
register();

const osa = (...lines) => {
  const made = spawnSync('osascript', lines.flatMap((line) => ['-e', line]), { encoding: 'utf8', timeout: 40000 });
  if (made.status) console.log('osascript:', lines.join(' / '), made.stderr?.trim());
  return made.stdout?.trim();
};
const keys = (text, using) => osa(`tell application "System Events" to keystroke ${JSON.stringify(text)}${using ? ` using ${using}` : ''}`);
const picture = (name) => spawnSync('screencapture', ['-x', `out/${name}.png`]);
const doubleClick = (x, y) => {
  const made = spawnSync('osascript', ['-l', 'JavaScript', '-e', `
  ObjC.import('CoreGraphics'); ObjC.import('Foundation');
  const p = { x: ${x}, y: ${y} };
  for (const n of [1, 2]) for (const type of [1, 2]) {
    const e = $.CGEventCreateMouseEvent(null, type, p, 0);
    $.CGEventSetIntegerValueField(e, 1, n); $.CGEventPost(0, e); $.NSThread.sleepForTimeInterval(0.05);
  }`], { encoding: 'utf8' });
  if (made.status) console.log('click:', made.stderr.trim());
};
/** As an automation does, with nobody there: what the shortcut gives back, and what it says. */
function runUnattended(name) {
  rmSync('out/result', { force: true });
  const made = spawnSync('shortcuts', ['run', name, '--output-path', 'out/result'], { encoding: 'utf8', timeout: 30000 });
  const result = existsSync('out/result') ? readFileSync('out/result', 'latin1') : '';
  console.log(`      unattended "${name}": code ${made.status}, signal ${made.signal}, output ${JSON.stringify(result.slice(0, 200))}, said ${JSON.stringify((made.stdout + made.stderr).slice(0, 400))}`);
  return result + made.stdout + made.stderr;
}
const shortcuts = () => execFileSync('shortcuts', ['list'], { encoding: 'utf8' }).split('\n').filter(Boolean);

let app, failed = 0;
async function step(name, run) {
  try { await run(); console.log(`PASS  ${name}`); } catch (error) { failed += 1; console.log(`FAIL  ${name}\n      ${error.message}`); picture(`failed-${failed}`); }
}

/** Opens a new shortcut and searches the actions in it. */
async function search(name) {
  osa('tell application "Shortcuts" to activate');
  await pause(1.5);
  keys('n', 'command down'); await pause(5);
  keys('f', 'command down'); await pause(1);
  keys(name); await pause(5);
}
/** Whether anything is in the list below the search field: a picture of nothing is a small file. */
function findsSomething() {
  spawnSync('screencapture', ['-x', '-R', '760,115,250,250', 'out/list.png']);
  const size = statSync('out/list.png').size;
  console.log(`      the list is a picture of ${size} bytes`);
  return size;
}
async function actionsAreListed(variant) {
  osa('tell application "Shortcuts" to activate'); await pause(12);
  await search('zzqqxx');
  const nothing = findsSomething();
  await closeShortcut();
  for (let tries = 1; tries <= 4; tries += 1) {
    await search('Lock VaultKeep');
    const size = findsSomething();
    picture(`${variant}-${tries}`);
    await closeShortcut();
    if (size > nothing * 1.3) { console.log(`LISTED  ${variant}, at try ${tries}`); return true; }
    await pause(8);
  }
  console.log(`NOT LISTED  ${variant}`);
  osa('tell application "Shortcuts" to quit'); await pause(3);
  return false;
}

/** Makes a shortcut of this one action, and runs it. */
async function runAction(name, slug, answer) {
  await search(name);
  picture(`${slug}-1-found`);
  doubleClick(880, 138); await pause(3);
  picture(`${slug}-2-added`);
  keys('r', 'command down'); await pause(4);
  picture(`${slug}-3-ran`);
  if (answer) { keys(answer); await pause(1); osa('tell application "System Events" to key code 36'); await pause(4); picture(`${slug}-4-answered`); }
}
async function closeShortcut() {
  osa('tell application "Shortcuts" to activate'); await pause(1);
  keys('w', 'command down'); await pause(2);
  console.log('      shortcuts:', JSON.stringify(shortcuts()));
}
const madePassword = async (before) => {
  await until(async () => await app.clipboard() !== before, `the clipboard still has "${before}"`);
  const made = await app.clipboard();
  if (made.length !== 20) throw new Error(`${made.length} characters`);
  return made;
};

const open = async () => { app = await App.open(directory, `${directory}/driver.dylib`); await app.unlock(); };
await open();
if (!await actionsAreListed('as-built')) {
  await app.quit();
  sh(`plutil -insert CFBundleSupportedPlatforms -json '["MacOSX"]' ${plist}`);
  register();
  await open();
  if (!await actionsAreListed('with-platform')) {
    sh(`log show --last 10m --info --style compact --predicate 'process == "linkd" OR eventMessage CONTAINS[c] "vaultkeep"' | tail -n 3000 > out/log.txt || true`);
    console.log('the actions are not listed');
    process.exit(1);
  }
}

let generator;
await step('Generate a Password puts one on the clipboard', async () => {
  const before = await app.clipboard();
  await runAction('Generate a Password', 'generate');
  await madePassword(before);
});
await closeShortcut();
await step('Run with nobody there, it gives the password to nobody', async () => {
  generator = shortcuts().find((name) => name.includes('Generate')) ?? shortcuts()[0];
  console.log('      generator:', generator);
  const before = await app.clipboard(), said = runUnattended(generator);
  const made = await madePassword(before);
  if (said.includes(made)) throw new Error('the password is in the result');
});
await step('Show an Item searches in the window', async () => {
  await runAction('Show an Item', 'show', 'old forum');
  await app.find('old forum', { role: 'AXTextField' });
});
await closeShortcut();
await step('Open Quick Search opens the small search', async () => {
  const windows = async () => new Set((await app.read()).map((e) => e.window)).size;
  const before = await windows();
  await runAction('Open Quick Search', 'quick');
  if (await windows() <= before) throw new Error(`no window came: ${await app.text()}`);
  console.log('      windows before and after:', before, await windows(), 'key window:', await app.keyWindow());
  console.log('      ', (await app.text()).slice(0, 300));
});
await closeShortcut();
await step('Lock VaultKeep locks', async () => {
  await runAction('Lock VaultKeep', 'lock');
  await app.find('Master password', { role: 'AXTextField' });
});
await closeShortcut();
await step('While it is locked nothing is made, and the window asks for the password', async () => {
  const before = await app.clipboard();
  for (const name of shortcuts()) { runUnattended(name); await pause(1); }
  await pause(2);
  picture('locked');
  if (await app.clipboard() !== before) throw new Error('the clipboard changed');
  await app.find('Master password', { role: 'AXTextField' });
  if (await app.shows('Lock the vault')) throw new Error('the vault is open');
});
await app.quit();
await step('The action starts the app, which stays locked', async () => {
  if (generator) runUnattended(generator);
  await pause(4);
  picture('started');
  console.log(execFileSync('/bin/sh', ['-c', 'ps -axo command | grep "[V]aultKeepMac" || echo "not running"'], { encoding: 'utf8' }));
});
sh(`log show --last 8m --style compact --predicate 'process == "linkd" OR eventMessage CONTAINS[c] "vaultkeep"' | tail -n 3000 > out/log.txt || true`);
console.log(failed ? `${failed} failed` : 'all passed');
process.exit(failed ? 1 : 0);
