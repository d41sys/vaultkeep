// Goes through what a user does with VaultKeep in Chrome, on the real app, extension and browser host, and says of every
// step whether it worked. Started by scripts/try-chrome.sh, which says what is real and what is not.
//
//   node scripts/trial/try-chrome.mjs, in the root of the repository

import { readFileSync } from 'node:fs';
import { App } from './app.mjs';
import { Chrome } from './chrome.mjs';
import { openSite } from './site.mjs';
import { Trial, currentCode, expect, invented, pause } from './trial.mjs';
import { until } from './until.mjs';

const extension = `${process.cwd()}/Extensions/Chrome`;
const trial = new Trial('chrome', ['Google', 'site.key', 'site.crt']);
const { directory, driver } = trial;
const step = (name, run) => trial.step(name, run);
const look = (name) => trial.look(name);

// The invented vault of Sources/TrialVault.
const forum = { url: 'http://forum.test', title: 'Old Forum', username: 'mai', password: invented(8) };
const mail = { url: 'https://mail.northwind.example', title: 'Northwind Mail', username: 'mai.tran@example.com', password: `${invented(0)}-2` };
const shop = { url: 'https://shop.example', title: 'shop.example', username: 'linh', password: crypto.randomUUID() };
const club = { url: 'https://club.example', title: 'club.example', username: 'linh@example.com' };

const card = { title: 'Everyday Card', number: '5555555555554444', holder: 'MAI TRAN', code: '123' };

let app;
let chrome;
let site;
let page;

trial.pictureMore = async (path, dark) => {
  // While Chrome asks for a password it has drawn nothing yet, and hangs when told to take a picture of that.
  if (page?.isOpen && await page.eval('location.href') !== 'about:blank') { await page.dark(dark); await page.picture(`${path}-chrome.png`); }
};

/** Opens `url` in the tab this step uses. */
async function visit(url) {
  await page?.close();
  page = await chrome.tab(url);
}

trial.tidy = async () => {
  await chrome.closeExtensionPages();
  await app.confirms(true);
  await app.asked();
  for (const button of ['Not now', 'Deny']) {
    if (await app.shows(button)) await app.click(button);
  }
  await app.unlock();
};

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

/** Answers the app's prompt. A button misses a click in the moment its window comes up. No person is as fast. */
async function answer(button) {
  await app.find(button, { role: 'AXButton' });
  await pause(0.5);
  await app.click(button);
  await promptCloses();
}

/**
 * Chooses an item of VaultKeep's menu in Chrome's right-click menu, which cannot be used here. Like the shortcut, it would
 * let the extension see the page, which the toolbar button does as well.
 */
async function chooseInMenu(menuItemId, { inFrame = false } = {}) {
  await (await chrome.popup()).close();
  await chrome.worker(`(async () => {
    const tab = (await chrome.tabs.query({ active: true })).find((t) => t.url);
    if (!tab) throw new Error('the page is not visible to the extension');
    const frames = await chrome.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, func: () => location.href });
    const { frameId, result } = frames.find((f) => (f.frameId !== 0) === ${inFrame});
    chrome.contextMenus.onClicked.dispatch({
      menuItemId: '${menuItemId}', editable: true, frameId, pageUrl: tab.url, ...(frameId && { frameUrl: result }),
    }, tab);
  })()`);
}

/** The toolbar popup that a right click opened says `text`. */
async function popupSays(text) {
  const popup = await chrome.extensionPage('popup.html');
  await popup.sees(text);
  await popup.close();
}

const badge = () => chrome.worker('chrome.action.getBadgeText({})');

async function steps() {
  await step('Chrome says how to set it up while the app is not registered', async () => {
    await app.unlock();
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
    await app.unlock();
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

  await step('A request to connect comes up also while the app is hidden', async () => {
    const { connection } = await app.whileHidden(requestConnection);
    await connection.close();
    await promptCloses();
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

  await step('The shortcut fills the page\'s only login', async () => {
    await visit(`${mail.url}/login`);
    // Nobody can press it here: a key sent to a page does not reach Chrome's own shortcuts. The key would let the
    // extension see the page, which the toolbar button does as well.
    await (await chrome.popup()).close();
    await chrome.worker(`chrome.tabs.query({ active: true }).then((tabs) => {
      const tab = tabs.find((t) => t.url?.startsWith('${mail.url}/'));
      if (!tab) throw new Error('the page is not visible to the extension');
      chrome.commands.onCommand.dispatch('fill-login', tab);
    })`);
    await until(() => page.value('password'), 'nothing was filled');
    expect([await page.value('username'), await page.value('password')], [mail.username, mail.password], 'the filled fields');
  });

  await step('A right click fills that field and no other, also one without a name or hint', async () => {
    const values = () => Promise.all(['a1', 'a2', 'a3'].map((name) => page.value(name)));
    await visit(`${mail.url}/odd`);
    await page.rightClickField('a2');
    await chooseInMenu('username');
    await until(() => page.value('a2'), 'nothing was filled');
    await page.rightClickField('a3');
    await chooseInMenu('password');
    await until(() => page.value('a3'), 'nothing was filled');
    expect(await values(), ['', mail.username, mail.password], 'the fields');
    // This one shows its text.
    await page.rightClickField('a1');
    await chooseInMenu('password');
    await page.pick('Do not fill');
    expect(await values(), ['', mail.username, mail.password], 'the fields');
    await page.rightClickField('a1');
    await chooseInMenu('password');
    await look('visible-field');
    await page.pick('Fill it anyway');
    await until(() => page.value('a1'), 'nothing was filled');
    expect(await values(), [mail.password, mail.username, mail.password], 'the fields');
  });

  await step('A right click fills the clicked field wherever the page moves the cursor, and none that is gone', async () => {
    await visit(`${mail.url}/odd-frame`);
    const inFrame = (code) => page.eval(`{ const d = frames[0].document, field = (name) => d.querySelector('[name=' + name + ']'); ${code} }`);
    const values = () => inFrame('["a1", "a2", "a3"].map((name) => field(name).value)');
    await page.rightClickField('a2');
    await inFrame('field("a3").focus()');
    await chooseInMenu('username', { inFrame: true });
    await until(async () => (await values()).some(Boolean), 'nothing was filled');
    expect(await values(), ['', mail.username, ''], 'the fields');
    await page.rightClickField('a3');
    await inFrame('field("a1").focus(); field("a3").type = "text"');
    await chooseInMenu('password', { inFrame: true });
    await page.pick('Do not fill');
    await page.rightClickField('a3');
    await inFrame('field("a1").focus(); field("a3").remove()');
    await chooseInMenu('password', { inFrame: true });
    await popupSays('VaultKeep cannot fill this field.');
    expect(await inFrame('[field("a1").value, field("a2").value]'), ['', mail.username], 'the fields left');
    await page.rightClickField('a1');
    await page.eval('new Promise((done) => { document.querySelector("iframe").onload = done; frames[0].location.reload(); })');
    await pause(0.5);
    await chooseInMenu('username', { inFrame: true });
    await popupSays('Right-click the field again');
    expect(await values(), ['', '', ''], 'the fields');
  });

  await step('The popup generates what is chosen in it', async () => {
    await visit(`${mail.url}/login`);
    const popup = await chrome.popup();
    await popup.eval('document.getElementById("choose").click()');
    await until(() => popup.eval('!document.getElementById("choices").hidden'), 'the choices did not open');
    await look('choices');
    await popup.eval(`{ const words = document.getElementById("words"); words.value = 4; document.getElementById("kind-words").click(); }`);
    await popup.clickButton('Generate password');
    await popup.sees('New password copied');
    await popup.close();
    const password = await app.clipboard();
    expect(password.replace('Yo-yo', 'Yoyo').split('-').length, 4, 'the words');
  });

  await step('A right click fills the clicked field on a page that keeps the click to itself', async () => {
    await visit(`${mail.url}/odd`);
    await page.rightClickField('a2');
    await page.eval('for (const type of ["contextmenu", "pointerdown"]) document.addEventListener(type, (e) => e.stopImmediatePropagation(), true); '
      + 'addEventListener("contextmenu", (e) => e.stopImmediatePropagation(), true)');
    await page.rightClickField('a3');
    await chooseInMenu('password');
    await until(async () => await page.value('a2') || await page.value('a3'), 'nothing was filled');
    expect([await page.value('a2'), await page.value('a3')], ['', mail.password], 'the fields');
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

  await step('A card is filled once the app has asked, without its security code', async () => {
    await visit(`${shop.url}/pay`);
    expect(await page.openMenu('number'), [`${card.title}•••• 4444`], 'the cards offered');
    await page.pick(card.title);
    await app.find(`Fill “${card.title}”?`);
    await app.find(shop.url);
    await look('card');
    expect(await page.value('number'), '', 'the number before the answer');
    await app.click('Fill card');
    await promptCloses();
    await until(() => page.value('number'), 'nothing was filled');
    expect([await page.value('number'), await page.value('holder'), await page.value('expiry'), await page.value('cvc')],
      [card.number, card.holder, '08/29', ''], 'the filled fields');
    await submit('Pay', { holder: card.holder, number: card.number, expiry: '08/29', cvc: '' });
    await noPrompt();
  });

  await step('Lists of months and years are filled, and the security code if its box is ticked', async () => {
    await visit(`${shop.url}/pay-lists`);
    await page.openMenu('number');
    await page.pick(card.title);
    await app.click('Also fill the security code', { role: 'AXCheckBox' });
    await look('card-code');
    await app.click('Fill card');
    await promptCloses();
    await until(() => page.value('cvc'), 'nothing was filled');
    expect([await page.value('number'), await page.value('month'), await page.value('year'), await page.value('cvc')],
      [card.number, '08', '2029', card.code], 'the filled fields');
    // The security code is a password field here, and no password to save.
    await submit('Pay', { number: card.number, month: '08', year: '2029', cvc: card.code });
    await noPrompt();
  });

  await step('"Not now" fills no card, and a page that clicks by itself gets no question', async () => {
    await visit(`${shop.url}/pay`);
    await page.openMenu('number');
    await page.pick(card.title);
    await answer('Not now');
    await pause(0.5);
    expect(await page.value('number'), '', 'the number');
    await page.openMenu('holder');
    await page.eval(`for (const type of ['mousedown', 'mouseup', 'click']) {
      document.querySelector('vaultkeep-ui').dispatchEvent(new MouseEvent(type, { bubbles: true, composed: true }));
    }`);
    await noPrompt();
  });

  await step('No card is offered on http', async () => {
    await visit(`${shop.url.replace('https', 'http')}/pay`);
    let offered = true;
    await page.openMenu('number').catch((error) => {
      if (!error.message.includes('no VaultKeep button')) throw error;
      offered = false;
    });
    expect(offered, false, 'whether the field has a VaultKeep button');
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

  await step('"Never for this site" ends the questions there until the popup turns them on again', async () => {
    const other = { ...shop, username: 'someone-else' };
    await typeAndSubmit(other);
    await app.click('Never for this site');
    await promptCloses();
    await visit(`${shop.url}/login`);
    await page.type('username', other.username);
    await page.type('password', other.password);
    await submit('Sign in', { username: other.username, password: other.password });
    await noPrompt();
    const popup = await chrome.popup();
    await popup.sees(`VaultKeep does not offer to save logins on ${shop.url}.`);
    await popup.clickButton('Ask to save again');
    await popup.sees('VaultKeep will offer to save here again.');
    await popup.close();
    await typeAndSubmit(other);
    await app.click('Not now');
    await promptCloses();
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
    await app.click('Search items and tools', { role: 'AXTextField' });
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

  await step('A generated password keeps to the limits of the page', async () => {
    await visit(`${club.url}/limited`);
    await page.openMenu('password');
    await page.pick('Generate strong password');
    const made = await until(() => page.value('password'), 'nothing was filled');
    expect([made.length, /^[a-z0-9]+$/.test(made), /[a-z]/.test(made), /[0-9]/.test(made)], [12, true, true, true], 'the password');
    await look('limited');
  });

  await step('The popup warns of an address that only looks like a saved one, until it is trusted', async () => {
    await visit('https://n0rthwind.example/login');
    let popup = await chrome.popup();
    await popup.sees('This is not northwind.example, where you have a login.');
    await look('lookalike');
    await popup.clickButton('Add this site to a login');
    await app.find('Add this site to a login');
    await until(async () => (await app.text()).includes('This is not northwind.example'), 'the app does not warn');
    await look('lookalike-app');
    await app.click('Cancel');
    await promptCloses();
    await popup.clickButton('This is a site I trust');
    await popup.close();
    popup = await chrome.popup();
    await popup.sees('No saved logins for this site.');
    await popup.sees('You trust https://n0rthwind.example, so its address is not compared with your saved sites.');
    await look('lookalike-trusted');
    await popup.clickButton('Warn again');
    await popup.sees('This is not northwind.example, where you have a login.');
    await popup.close();
  });

  await step('The popup adds the site to a login, which is filled there from then on', async () => {
    const also = { ...club, url: 'https://also.example' };
    await visit(`${also.url}/login`);
    const popup = await chrome.popup();
    await popup.clickButton('Add this site to a login');
    await app.find('Add this site to a login');
    await look('add-site');
    await app.click('Search logins', { role: 'AXTextField' });
    await app.type(club.title);
    await pause(0.5);
    await look('add-site-found');
    await app.pick(`${club.title}, ${club.username}`, { window: 'Browser Request' });
    await look('add-site-chosen');
    await app.click('Add site');
    await promptCloses();
    await popup.sees(`Added this site to “${club.title}” (${club.username}).`);
    await popup.close();
    await fillAndSubmit(also);
  });

  await step('A site where one signs in with Google says so from then on, and nothing is filled there', async () => {
    await visit('https://circle.example/login');
    const popup = await chrome.popup();
    await popup.clickButton('I sign in here with…');
    await app.find('How do you sign in here?');
    await look('provider');
    await app.click('Google', { role: 'AXRadioButton' });
    await app.click('Account', { role: 'AXTextField' });
    await app.type('mai.tran@example.com');
    await look('provider-chosen');
    await app.click('Save');
    await promptCloses();
    await popup.sees('Saved. On this site VaultKeep now says: Sign in with Google (mai.tran@example.com).');
    await look('provider-popup');
    await popup.close();
    expect(await page.openMenu('username'), ['circle.exampleSign in with Google (mai.tran@example.com)'], 'what the menu says');
    await look('provider-menu');
    await visit('https://another.example/login');
    expect(await page.openMenu('username'), ['No saved logins for this site.'], 'the menu of another site');
  });

  await step('Where Chrome itself asks for a password, the app is asked only once the popup turns that on', async () => {
    const start = async (url) => {
      await page?.close();
      site.signIns();
      page = await chrome.start(`${url}/private`);
    };
    const turn = async (on) => {
      await visit(`${forum.url}/login`);
      const popup = await chrome.popup();
      await popup.sees('Sign in where Chrome itself asks for a password');
      await popup.clickField('sign-in');
      await until(async () => await chrome.worker("chrome.storage.local.get('signIn').then((kept) => kept.signIn === true)") === on,
        `the switch did not turn ${on ? 'on' : 'off'}`);
      await popup.close();
    };
    const signedInAs = ({ username, password }) => `${username}:${password}`;
    site.letIn(signedInAs(forum));
    await start(forum.url);
    await noPrompt();
    expect(site.signIns(), [''], 'what the site was told while this is off');

    await turn(true);
    await start(forum.url);
    await app.find(`Sign in with “${forum.title}”?`);
    await app.find(forum.url);
    await until(async () => (await app.text()).includes('not encrypted'), 'the app does not warn of http');
    await look('sign-in');
    expect(site.signIns(), [''], 'what the site was told before the answer');
    await answer('Sign in');
    await page.sees('Signed in');
    expect(site.signIns(), [signedInAs(forum)], 'what the site was told');

    // A saved login that the site refuses: then it is Chrome's turn, and the app is not asked again.
    site.letIn('someone:else');
    await start(mail.url);
    await answer('Sign in');
    await noPrompt();
    expect(site.signIns(), ['', signedInAs(mail)], 'what the site was told of a wrong login');

    // Several logins: none is chosen. Closing the tab takes the window down.
    await start('https://code.harbor.example');
    await app.find('Choose a login to sign in with');
    await look('sign-in-several');
    await page.close();
    await promptCloses();

    // After Cancel, a page that loads itself again does not bring the app back.
    await start('https://code.harbor.example');
    await app.find('Choose a login to sign in with');
    await answer('Cancel');
    // The app's window is gone before its answer is in Chrome. Until then a page that loads itself is one to ask about.
    await until(async () => (await chrome.worker("chrome.storage.session.get('leftToChrome').then(JSON.stringify)"))
      .includes('https://code.harbor.example'), 'Chrome did not get the Cancel');
    await page.send('Page.navigate', { url: 'https://code.harbor.example/private?again' });
    await noPrompt();

    // A picture from another site gets nothing.
    site.signIns();
    page = await chrome.start(`${shop.url}/picture`);
    await noPrompt();
    expect(site.signIns(), [''], 'what the site of the picture was told');

    await turn(false);
    await start('https://code.harbor.example');
    await noPrompt();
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
    await app.unlock();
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
    app = trial.app = await App.open(directory, driver);
    await app.unlock();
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

trial.close = async () => {
  await chrome?.quit();
  site?.close();
};

await trial.run(async () => {
  const started = await step('The app and Chrome start', async () => {
    site = await openSite(directory);
    app = trial.app = await App.open(directory, driver);
    chrome = await Chrome.open({ path: process.env.CHROME_FOR_TESTING, directory, extension, site });
  });
  if (!started) return 'the others need the app and Chrome';
  await steps();
});
