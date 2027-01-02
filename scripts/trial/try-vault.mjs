// Goes through what a user does with the vault in the app itself, and says of every step whether it worked. Started by
// scripts/try-vault.sh, which says what is real and what is not.
//
//   node scripts/trial/try-vault.mjs, in the root of the repository

import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { App } from './app.mjs';
import { Trial, expect, invented, pause } from './trial.mjs';
import { until } from './until.mjs';

// More rows would push the last login out of the window, where nothing can find it.
process.env.LOGINS_ONLY = '1';
const trial = new Trial('vault', ['files']);
const { directory } = trial;
const step = (name, run) => trial.step(name, run);
const files = `${directory}/files`;
const copies = `${files}/copies`;
const setup = 'One-Time Code Setup';

/** A picture, once what moves has come to rest. */
async function look(name) {
  if (process.env.PICTURES === '1') await pause(0.8);
  await trial.look(name);
}

const secret = 'GEZDGNBVGY3TQOJQ';
const codeLink = (service, account) => `otpauth://totp/${service}:${account}?secret=${secret}&issuer=${service}`;

let app;
const open = async () => { app = trial.app = await App.open(directory, trial.driver); };

// Starting again closes every sheet and window, and undoes what was set for the panels and dialogs.
trial.tidy = async () => {
  await app.quit();
  await open();
  if (existsSync(`${directory}/VaultKeep/vault.vaultkeep`)) await app.unlock();
};

await trial.run(async () => {
  mkdirSync(copies, { recursive: true });
  if (!await step('The app starts', async () => {
    await open();
    await app.unlock();
    await look('main');
  })) return 'the others need the app';

  const gone = (text) => until(async () => !await app.shows(text), `the app still shows "${text}"`);
  const windows = async () => [...new Set((await app.read()).map((e) => e.window))];
  const closed = (title) => until(async () => !(await windows()).includes(title), `the window "${title}" is still open`);
  /** The value of the field for a one-time code. */
  const codeField = async () => (await app.find('One-time code secret', { role: 'AXTextField' })).value;

  /** Types over what a field holds. */
  async function retype(field, text) {
    await app.click(field, { role: 'AXTextField' });
    // The click is handled after this, and would take the selection away again.
    await pause(1);
    await app.menu('Select All');
    await app.type(text);
  }

  async function pasteQR(link) {
    await app.copyQR(link);
    await app.click('One-time code secret', { role: 'AXTextField' });
    // Paste is for the field, which has to have the keyboard first.
    await pause(1);
    await app.menu('Paste');
  }

  await step('The list is sorted as the menu says', async () => {
    // In the order that Sources/TrialVault adds them. The favorites have a section of their own.
    const added = ['Home Wi-Fi', 'Paper Lantern Books, mai.tran@example.com', 'Old Forum, mai', 'Cloud Kitchen, mai.tran@example.com'];
    const listed = async () => (await app.read()).map((e) => e.label).filter((label) => added.includes(label));
    for (const [order, wanted] of [
      ['Date Changed', added.toReversed()],
      ['Date Added to VaultKeep', added.toReversed()],
      ['Title', added.toSorted()],
    ]) {
      await app.menu(order);
      await until(async () => JSON.stringify(await listed()) === JSON.stringify(wanted),
        async () => `${order}: expected ${wanted.join(' | ')}, got ${(await listed()).join(' | ')}`);
      await until(async () => (await app.tickedMenus()).includes(`Sort By > ${order}`), `"${order}" has no tick`);
      const ticks = (await app.tickedMenus()).filter((item) => item.startsWith('Sort By > '));
      expect(ticks, [`Sort By > ${order}`], 'the ticks');
    }
  });

  await step('An export that is not confirmed writes nothing', async () => {
    await app.picks(files);
    await app.menu('Export as CSV…');
    await app.find('Export as CSV');
    await look('export');
    await app.asked();
    await app.confirms(false);
    await app.click('Export…');
    await until(async () => (await app.asked()).length === 1, 'nobody was asked');
    await app.confirms(true);
    await pause(1);
    expect(readdirSync(files), ['copies'], 'the files');
    await app.click('Cancel');
    await gone('Export as CSV');
  });

  await step('An export holds the logins', async () => {
    await app.picks(files);
    await app.menu('Export as CSV…');
    await app.click('Export…');
    await app.find('Export Finished');
    await look('export-saved');
    const [name] = readdirSync(files).filter((file) => file.endsWith('.csv'));
    const text = readFileSync(`${files}/${name}`, 'utf8');
    // The password of login 0 was changed twice.
    for (const wanted of ['Ngân hàng Sông Hồng', `${invented(0)}-2`, invented(9)]) expect(text.includes(wanted), true, `"${wanted}" is in it`);
    expect(text.includes(`${invented(0)}-1`), false, 'an earlier password is in it');
    await app.click('Done');
    // A menu command is ignored while a sheet is open.
    await gone('Export Finished');
  });

  await step('A KeePass file opens with the password it was given', async () => {
    await app.picks(files);
    await app.menu('Export to KeePass…');
    await app.find('Export to KeePass');
    // The first field has the keyboard.
    await app.type('for-the-file\tfor-the-file');
    await look('export-keepass');
    await app.click('Export…');
    await app.find('Export Finished');
    await look('export-keepass-saved');
    await app.click('Done');
    await gone('Export Finished');
    const [name] = readdirSync(files).filter((file) => file.endsWith('.kdbx'));
    await app.picks(`${files}/${name}`);
    await app.menu('Import…');
    await app.find('Enter the file’s password');
    await app.type('for-the-file\r');
    // Everything in it is in the vault already.
    await app.find('Finish Without Importing');
    await look('export-keepass-read');
    await app.click('Cancel');
    await gone('Finish Without Importing');
  });

  await step('An image of a QR code is pasted into a new login', async () => {
    await app.menu('New Login');
    await pasteQR(codeLink('Northwind', 'mai.tran@example.com'));
    await until(async () => (await app.read()).some((e) => e.value.includes(secret)), 'the secret is not in the field');
    await look('new-code');
    await app.click('Cancel');
    await gone('Save Login');
  });

  await step('Another code over a saved one is asked about first', async () => {
    await app.click('Search items and tools', { role: 'AXTextField' });
    await app.type('Northwind');
    // A button misses a click that comes some 30 ms after the typing, while the window is drawn anew. No person is as fast.
    await app.find('Results');
    await app.click('Edit login');
    const before = await codeField();
    await pasteQR(codeLink('Northwind', 'mai.tran@example.com'));
    await app.find('Replace the one-time code?');
    expect(await codeField(), before, 'the code before the answer');
    await look('replace');
    await app.click('Replace');
    await until(async () => (await app.read()).some((e) => e.value.includes(secret)), 'the secret is not in the field');
    await app.click('Cancel');
    await gone('Save Login');
  });

  const forum = 'Old Forum, mai';
  /** Types into the search instead of what is there. */
  async function search(text) {
    await app.menu('Find Items');
    // The field selects what it holds once it has the keyboard.
    await pause(1);
    await app.type(text);
  }

  await step('A deleted login can be put back at once, or from Recently Deleted', async () => {
    await search('Old Forum');
    await app.find(forum);
    await app.menu('Delete Item');
    await app.find('Moved to Recently Deleted');
    await gone(forum);
    await look('deleted-undo');
    await app.click('Undo');
    await app.find(forum);
    await app.menu('Delete Item');
    await gone(forum);
    await search('Recently Deleted\r');
    await until(async () => (await app.read()).some((e) => e.label.includes('30 days left')), 'the days left are not shown');
    await look('recently-deleted');
    await app.hover('Delete Now…', { role: 'AXButton' });
    await look('recently-deleted-hovered');
    await app.click('Put Back');
    // The title and the sentence below it are one element.
    await until(async () => (await app.read()).some((e) => (e.label || e.value).startsWith('Nothing deleted')), 'the page is not empty');
    await app.click('Back');
    await search('Old Forum');
    await app.find(forum);
  });

  await step('All one-time codes are on one page, and Return copies one', async () => {
    const harbor = /^Harbor Code, maitran, Code/;
    await search('One-Time Codes\r');
    await app.find('Search one-time codes', { role: 'AXTextField' });
    await app.find(harbor);
    await look('codes');
    await app.type('Northwind');
    await gone(harbor);
    await app.type('\r');
    await app.find('Copied code of “Northwind Mail”');
    await until(async () => /^[0-9]{6}$/.test(await app.clipboard()), 'no code was copied');
    // Esc empties the search, then leaves the page.
    await app.press(53, 0, '\x1b');
    await app.find(harbor);
    await app.press(53, 0, '\x1b');
    await app.find('Search items and tools', { role: 'AXTextField' });
  });

  await step('A copy of a login is a second login', async () => {
    await search('Old Forum');
    await app.find(forum);
    await app.menu('Duplicate Item…');
    await app.find('New Login');
    await look('duplicate');
    // The username has the keyboard, and is selected.
    await app.type('mai2');
    await app.click('Save Login');
    await gone('Save Login');
    await app.find('Old Forum copy, mai2');
    await app.find(forum);
    await app.menu('Delete Item');
    await gone('Old Forum copy, mai2');
  });

  await step('A tag gets another name everywhere, until that is undone', async () => {
    await app.menu('Manage Tags…');
    await app.find('Tags');
    await app.pick('personal, 2 items');
    await look('tags');
    // Of the tag that is chosen now, not of the one that was when the sheet opened.
    await app.type('\r');
    await app.find('Rename “personal”');
    await retype('Name', 'work');
    await app.click('Rename');
    await app.find('There is a tag “work” already. Every item with “personal” gets it instead.');
    await look('tags-merge');
    await app.click('Make One Tag');
    await gone('personal, 2 items');
    await look('tags-undo');
    await app.click('Undo');
    await app.find('personal, 2 items');
    await app.click('Done');
    await app.find('Search items and tools', { role: 'AXTextField' });
  });

  await step('The ? beside the search adds a term, and typing goes on after it', async () => {
    await app.click('Clear search');
    await gone('Clear search');
    await app.click('How to search');
    await app.find('Add to the search');
    await look('search-help');
    await app.click('tag:work, has a tag with “work” in it');
    await app.find('tag:', { role: 'AXTextField' });
    await app.type('personal');
    await app.find('tag:personal', { role: 'AXTextField' });
    await look('search-tag');
  });

  await step('A card that runs out is marked, until it has a new date', async () => {
    const now = new Date();
    const expiry = (years) => `${String(now.getMonth() + 1).padStart(2, '0')}/${String((now.getFullYear() + years) % 100).padStart(2, '0')}`;
    await app.menu('New Card');
    await app.click('Title', { role: 'AXTextField' });
    await app.type('Old Visa');
    await app.click('Expiry date', { role: 'AXTextField' });
    await app.type(expiry(0));
    await app.click('Save Card');
    await gone('Save Card');
    await search('is:expiring');
    await app.find(/^Old Visa, Runs out this month/);
    await look('card-runs-out');
    await app.menu('Edit Item…');
    await retype('Expiry date', expiry(3));
    await app.click('Save Card');
    await gone('Save Card');
    await gone(/^Old Visa, Runs out/);
    await search('Old Visa');
    await app.find(/^Old Visa/);
    await app.find(expiry(3));
    await app.menu('Delete Item');
  });

  await step('A search is kept under a name of its own', async () => {
    await search('tag:personal');
    await app.click('Keep This Search…');
    await app.find('Keep This Search');
    await app.type('At home');
    await look('keep-search');
    await app.click('Keep');
    await app.find('Kept the search “At home”');
    // The same name once more, whatever its case.
    await app.click('Keep This Search…');
    await app.find('Keep This Search');
    await app.type('AT HOME');
    await app.find('Give each search a name of its own.');
    await look('keep-search-again');
    await app.click('Cancel');
    await gone('Give each search a name of its own.');
  });

  await step('A passport has its fields from the start, and those left empty are not saved', async () => {
    await app.menu('Passport');
    await app.find('Nationality');
    // The value. The field above it holds the name.
    await app.click('Full name', { role: 'AXTextField', label: 'Full name' });
    await app.type('Mai Tran');
    await app.find('Mai Tran', { label: 'Full name' });
    await look('passport');
    await app.click('Save Secure Note');
    await gone('Save Secure Note');
    await app.find('Mai Tran');
    expect(await app.shows('Nationality'), false, 'an empty field of the note');
    await look('passport-saved');
    await app.menu('Delete Item');
  });

  await step('Two logins of one account become one, and two again', async () => {
    await search('Old Forum');
    await app.find(forum);
    await app.menu('Duplicate Item…');
    await app.click('Save Login');
    await gone('Save Login');
    await search('Double Logins');
    await app.type('\r');
    await app.find('1 account is saved more than once');
    await look('doubles');
    await app.type('\r');
    await app.find('Which login stays?');
    await look('doubles-compare');
    await app.click('Make One Login');
    await app.find('Made 2 logins one');
    await app.find(/^No double logins/);
    await app.click('Undo');
    await app.find('1 account is saved more than once');
    await app.click('Back');
    await search('Old Forum copy');
    await app.find('Old Forum copy, mai');
    await app.menu('Delete Item');
    await gone('Old Forum copy, mai');
  });

  await step('A PIN from the generator is listed once it is copied', async () => {
    await app.menu('Password Generator…');
    await app.find('What you copy is listed in Generated Passwords.');
    await look('generator');
    await app.click('PIN', { role: 'AXRadioButton' });
    await app.find('Only for a device or card that stops after a few wrong tries.');
    await look('generator-pin');
    await app.click('Copy');
    await app.find('Copied and listed');
    await app.menu('Close');
    await search('Generated Passwords');
    await app.type('\r');
    await app.find('Made in the app');
    await look('generated-list');
    await app.click('Back');
  });

  await step('The quick search opens over another app and leaves it the keyboard', async () => {
    const script = (text) => execFileSync('osascript', ['-e', `tell application "System Events" to ${text}`],
      { timeout: 20_000, encoding: 'utf8' }).trim();
    const space = 49, option = 1 << 19, command = 1 << 20;
    await app.menu('Settings…');
    await app.click('General');
    await app.click('Set the shortcut for quick search');
    await app.press(8, command, 'c');
    await app.find('Hold two of ⌃, ⌥, ⇧ and ⌘ with a key, one of them ⌃ or ⌘. Or use ⌥ and the space bar, or a function key.');
    await app.press(space, option, ' ');
    await app.find('Shortcut for quick search: Option space. Change');
    await look('quick-keys');

    // The keys are still set after a restart, and need no window.
    await trial.tidy();
    for (const title of await windows()) await app.closeWindow(title);
    const note = `${directory}/typed.txt`;
    writeFileSync(note, '');
    const editors = () => spawnSync('pgrep', ['-x', 'TextEdit'], { encoding: 'utf8' }).stdout.split('\n').filter(Boolean);
    // The step types into it and ends it.
    expect(editors().join(), '', 'the TextEdit that is open already; close it first');
    execFileSync('open', ['-a', 'TextEdit', note]);
    const front = () => script('name of first process whose frontmost is true');
    await until(async () => front() === 'TextEdit', 'TextEdit is not in front');
    const typed = () => script('value of text area 1 of scroll area 1 of window 1 of process "TextEdit"');
    const press = () => script(`key code ${space} using option down`);

    await press();
    await app.find('Search logins', { window: 'Quick Search' });
    await look('quick-search');
    expect(front(), 'TextEdit', 'the app in front');
    script('keystroke "northwind"');
    await app.find(/^Northwind Mail/, { window: 'Quick Search' });
    await look('quick-search-results');
    script(`key code 36`);
    await closed('Quick Search');
    expect((await app.clipboard()).startsWith('Made-up-'), true, 'the password was copied');
    // Digits: TextEdit makes a capital of the first letter.
    script('keystroke "1"');
    await until(async () => typed() === '1', () => `TextEdit got "${typed()}"`);

    // Escape and a second press close it too.
    await press();
    await app.find('Search logins', { window: 'Quick Search' });
    script('key code 53');
    await closed('Quick Search');
    await press();
    await app.find('Search logins', { window: 'Quick Search' });
    await press();
    await closed('Quick Search');
    script('keystroke "2"');
    await until(async () => typed() === '12', () => `TextEdit got "${typed()}"`);

    await press();
    await app.find('Search logins', { window: 'Quick Search' });
    await app.menu('Lock Vault');
    await app.find('VaultKeep is locked', { window: 'Quick Search' });
    await look('quick-search-locked');
    for (const pid of editors()) process.kill(Number(pid), 'SIGKILL');
    await trial.tidy();
    await app.menu('Settings…');
    await app.click('Remove the shortcut');
    await app.find('Set the shortcut for quick search');
    await trial.tidy();
  });

  await step('An archived login leaves the list until that is undone', async () => {
    await search('Old Forum');
    await app.find(forum);
    await app.menu('Archive or Unarchive');
    await app.find('Moved to the archive');
    await gone(forum);
    await look('archived-undo');
    await app.click('Undo');
    await app.find(forum);
  });

  await step('A KeePass file opens with its password and key file', async () => {
    const samples = `${process.cwd()}/Tests/KeePass`;
    await app.picks(`${samples}/both.kdbx`);
    await app.menu('Import…');
    await app.find('Enter the file’s password');
    await app.click('Password', { role: 'AXTextField' });
    await app.type('both');
    await app.click('Open');
    await until(async () => (await app.read()).some((e) => (e.label || e.value).startsWith('Wrong password or key file')),
      async () => `no word of a wrong key, but: ${await app.text()}`);
    await look('keepass-wrong');
    await app.picks(`${samples}/both.keyx`);
    await app.click('Choose Key File…');
    await app.find('both.keyx');
    await app.click('Open');
    await app.find('Import 1 Item');
    await look('keepass-preview');
    await app.click('Import 1 Item');
    await app.click('Done');
    await gone('Done');
  });

  await step('The row under the pointer stands out', async () => {
    await search('mai');
    await app.hover(forum);
    await look('row-hovered');
  });

  await step('The number of a new card is copied with Return, without its gaps', async () => {
    await app.menu('New Card');
    await app.click('Title', { role: 'AXTextField' });
    await app.type('Travel Card');
    await app.click('Number', { role: 'AXTextField' });
    await app.type('4111111111111111');
    await look('new-card');
    await app.click('Save Card');
    await gone('Save Card');
    await search('Travel Card');
    await app.find('Travel Card, Visa, ending in 1111');
    await app.type('\r');
    await until(async () => await app.clipboard() === '4111111111111111', 'the number was not copied');
  });

  await step('The number is shown in large letters, until that is closed or the vault locks', async () => {
    await search('Travel Card');
    const open = async () => {
      await app.menu('Show Password or Number in Large Letters');
      await app.find('1, 4');
      await app.find('16, 1');
    };
    await open();
    await look('large-letters');
    await app.click('Close');
    await gone('16, 1');
    await open();
    await app.menu('Lock Vault');
    // At once, and not only when the sheet has moved away.
    const locked = Date.now();
    await gone('16, 1');
    const shown = Date.now() - locked;
    expect(shown < 250 || `for ${shown} ms`, true, 'how long the locked vault still shows the number');
    await app.unlock();
  });

  await step('A username is generated, and Cancel leaves it as it was', async () => {
    const generated = async () => (await app.read()).flatMap((e) => [e.label, e.value]).find((text) => /^[a-z]+\d{4}$/.test(text));
    const username = async () => (await app.find('Username or email', { role: 'AXTextField' })).value;
    await app.menu('New Login');
    await app.click('Title', { role: 'AXTextField' });
    await app.type('Newsletter');
    await app.click('Generate a username');
    const first = await until(generated, 'no username was made');
    await app.click('Regenerate');
    const second = await until(async () => { const text = await generated(); return text !== first && text; }, 'the username stayed the same');
    await look('generate-username');
    await app.click('Use Username');
    await until(async () => await username() === second, 'the username was not taken');
    await app.click('Generate a username');
    await until(generated, 'no username was made the second time');
    // A sheet that is still coming in takes no click.
    await pause(1);
    await app.click('Cancel');
    await gone('Use Username');
    expect(await username(), second, 'the username');
    await app.click('Save Login');
    await gone('Save Login');
  });

  await step('An encrypted copy is saved', async () => {
    await app.picks(files);
    await app.menu('Save an Encrypted Copy…');
    await app.find('Saved an encrypted copy');
    expect(readdirSync(files).filter((file) => file.endsWith('.vaultkeep')), ['VaultKeep Copy.vaultkeep'], 'the copies');
  });

  await step('A link sets up a one-time code, one at a time', async () => {
    await app.link(codeLink('Harbor', 'maitran'));
    await app.find('Service: Harbor', { window: setup });
    await look('link');
    await app.link(codeLink('Other', 'x'));
    await pause(1);
    expect(await app.shows('Service: Harbor'), true, 'the first link is still there');
    await app.minimize(setup);
    await closed(setup);
    await app.link(codeLink('Other', 'x'));
    await app.find('Service: Harbor', { window: setup });
    await app.click('Cancel', { window: setup });
    await closed(setup);
  });

  await step('Closing the window drops the link, and the next one makes a new login', async () => {
    await app.link(codeLink('Harbor', 'maitran'));
    await app.find('Service: Harbor', { window: setup });
    await app.closeWindow(setup);
    await closed(setup);
    await app.link(codeLink('Zebra', 'mai'));
    await app.find('Service: Zebra', { window: setup });
    await app.click('New Login…');
    await look('link-new');
    await app.click('Add Login');
    await closed(setup);
    // Not on disk, it would be lost when the app is closed.
    await trial.tidy();
    await app.find('Zebra, Has one-time code, mai');
  });

  await step('A link waits for a locked vault', async () => {
    await app.menu('Lock Vault');
    await app.find('Master password', { role: 'AXTextField', window: 'VaultKeep' });
    // Right after locking, the window sometimes ignores the first `performClose:` of the driver.
    await until(async () => {
      if (!(await windows()).includes('VaultKeep')) return true;
      await app.closeWindow('VaultKeep');
      return false;
    }, 'the window "VaultKeep" is still open');
    await app.link(codeLink('Harbor', 'maitran'));
    await app.click('Unlock VaultKeep…', { window: setup });
    await until(async () => await app.keyWindow() === 'VaultKeep', 'the window to unlock in does not have the keyboard');
    await pause(1);
    await app.type('trial\r');
    await app.find('Service: Harbor', { window: setup });
    await look('link-unlocked');
    await app.click('Cancel', { window: setup });
    await closed(setup);
  });

  await step('Screenshots leave the app out until that is turned off', async () => {
    // The only switch on that page of a Mac without Touch ID.
    const flip = (from) => app.click(from, { role: 'AXCheckBox', window: 'General' });
    await app.menu('Settings…');
    await app.click('General');
    await app.find('Lock vault automatically');
    await look('capture-setting');
    const missing = async () => {
      await pause(1);
      execFileSync('/usr/sbin/screencapture', ['-x', '-m', `${files}/screen.png`]);
      return app.missingFromScreenshot(`${files}/screen.png`);
    };
    const isLeftOut = async (what) => {
      await app.letHide(true);
      const difference = await missing();
      if (difference < 0.2) throw new Error(`${what} is in a screenshot (${difference.toFixed(3)})`);
    };
    await app.rememberWindow();
    const difference = await missing();
    if (difference > 0.1) {
      const problem = `a screenshot does not show the window (${difference.toFixed(3)}): may whatever runs this record the screen?`;
      if (process.env.CI) throw new Error(problem);
      console.log(`      not tried: ${problem}`);
      return;
    }
    try {
      await isLeftOut('Settings');
      await flip('1');
      const shown = await missing();
      if (shown > 0.1) throw new Error(`Settings is not in a screenshot after turning that off (${shown.toFixed(3)})`);
      await flip('0');
      await isLeftOut('Settings, after turning it on again,');
      // A sheet is a window of its own.
      await app.letHide(false);
      await app.closeWindow('General');
      await app.menu('New Login');
      await app.find('One-time code secret', { role: 'AXTextField' });
      await pause(1);
      await app.rememberWindow();
      const sheet = await missing();
      if (sheet > 0.1) throw new Error(`a screenshot does not show the sheet (${sheet.toFixed(3)})`);
      await isLeftOut('The sheet');
    } finally {
      await app.letHide(false);
    }
    await app.click('Cancel');
  });

  await step('A backup folder gets a copy at once', async () => {
    await app.menu('Settings…');
    await app.click('Backups');
    await app.picks(copies);
    await app.click('Choose Folder…');
    await app.find('Copy to a Folder');
    await look('folder-notice');
    await app.click('Choose Folder…');
    await app.find('Stop copying to this folder');
    await until(() => readdirSync(copies).some((file) => file.endsWith('.vaultkeep')), 'there is no copy in the folder');
    await look('folder');
  });

  await step('A backup is checked with its master password', async () => {
    await app.click('Check a Backup…');
    await app.find('Check a Backup');
    await pause(1);
    await app.type('wrong\r');
    await app.find('Wrong master password, or the file is damaged. VaultKeep cannot tell which.');
    await look('check-wrong');
    await app.type('trial\r');
    await app.find('It opens with this password. Every item in it can be read.');
    await look('check-opens');
    await app.picks(`${files}/VaultKeep Copy.vaultkeep`);
    await app.click('Choose File…');
    await app.find('VaultKeep Copy.vaultkeep');
    expect(await app.shows('It opens with this password. Every item in it can be read.'), false, 'the answer for the other file is still there');
    await app.click('Close');
  });

  await step('A Mac without a vault starts from a file', async () => {
    await app.quit();
    rmSync(`${directory}/VaultKeep`, { recursive: true });
    await open();
    await app.find('Welcome to VaultKeep');
    await look('welcome');
    await app.picks(`${files}/VaultKeep Copy.vaultkeep`);
    await app.click('Start from a Backup File…');
    await app.find('Enter its master password');
    await pause(1);
    await look('start-password');
    await app.type('trial\r');
    await app.find('Start with this vault?');
    expect(existsSync(`${directory}/VaultKeep/vault.vaultkeep`), false, 'there is a vault before the answer');
    await look('start-confirm');
    await app.click('Use This Vault');
    await until(() => existsSync(`${directory}/VaultKeep/vault.vaultkeep`), 'there is no vault');
    await app.unlock();
    await app.find('Cloud Kitchen, mai.tran@example.com');
  });
});
