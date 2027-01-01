# VaultKeep for Chrome

Fills and saves logins from the VaultKeep Mac app in Chrome. It can also be registered for Chromium, Brave, Edge,
Vivaldi and Arc, which are not tested. It needs Chrome 127 or later. The extension has no build step and no dependencies; it talks to the app through the native messaging host
`vaultkeep-browser-host`, which relays each message to the running app over a Unix socket.

## Development setup (unsigned Mac bundle)

`Extensions/Chrome/manifest.json` includes a development `"key"`, so Chrome always assigns the unpacked extension the
stable ID `jnpmkdcgfenmdidiklfjlnjbaleolopf` regardless of which folder you load it from.

1. Build the unsigned `VaultKeep.app` bundle (with `Contents/MacOS/VaultKeepMac`, `Contents/Helpers/vaultkeep-browser-host`,
   and `Contents/Info.plist`) and register the native messaging host manifest from the repository root:

```sh
sh scripts/dev-bundle.sh [path/to/VaultKeep.app]
```

   Without an argument this writes `.build/VaultKeep.app`. Registering fails for a bundle in a temporary folder, in
   the Trash or on a read-only volume. With `HOST_ONLY=1` it only refreshes
   `Contents/Helpers/vaultkeep-browser-host` and the registration, leaving an existing bundle's app binary and
   `Info.plist` untouched. It installs
   `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.vaultkeep.browser.json` (and the same file
   for any other installed Chromium browser) pointing at `Contents/Helpers/vaultkeep-browser-host` inside that bundle
   and allowing `chrome-extension://jnpmkdcgfenmdidiklfjlnjbaleolopf/`.

2. Launch the app bundle and create or unlock a vault:

```sh
open path/to/VaultKeep.app
```

3. Load the extension in `/Applications/Google Chrome.app`:
   - Open `chrome://extensions` and turn on **Developer mode**.
   - Click **Load unpacked** and choose this `Extensions/Chrome` folder.
   - Confirm the extension card shows ID `jnpmkdcgfenmdidiklfjlnjbaleolopf`. (If you changed or removed `"key"` in
     `manifest.json`, copy the ID shown on the card and re-run `vaultkeep-browser-host install --extension-id <id>`.)
   - Chrome reads native messaging manifests when it launches the host, so no Chrome restart is needed after
     `dev-bundle.sh`. If Chrome was started before the extension was loaded, reloading the extension is enough.

4. Connect as described under [Connect](#connect). The popup then lists the logins saved for the current site.

To check everything except Chrome itself without a GUI, quit VaultKeep and run
`VAULTKEEP_LIVE_CHROME_TEST=1 sh scripts/test.sh --filter installedChromeHostReachesTheUnsignedAppSocket`. It reads
the installed Chrome manifest, starts the host it names exactly as Chrome does (origin argument, no socket override),
and pairs and looks up a login through it against a server on the unsigned app's socket path.

## Signed / standalone native messaging host

If you are running a signed Xcode build or registering the host manually from the repository root:

```sh
swift build -c release --product vaultkeep-browser-host
.build/release/vaultkeep-browser-host install --extension-id jnpmkdcgfenmdidiklfjlnjbaleolopf
```

`install` writes `dev.vaultkeep.browser.json` into
`~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`, and into the matching folder of every other
supported browser that is installed. The manifest points at the binary's current path, so run `install` again if you
move it. `vaultkeep-browser-host uninstall` removes the manifests.

Socket path. The app and the host each read their own code signature, and a host reaches only an app of its own kind:
- Signed builds listen in their app group's folder:
  `~/Library/Group Containers/<team identifier>.dev.vaultkeep/browser.sock`.
- Source builds and the ad-hoc signed download have no app group, so they listen on
  `~/Library/Application Support/VaultKeep/browser.sock` (where they also store the vault).
- Neither tries the other path. If Chrome is registered for another copy's host, the app offers at launch to reconnect.
- Debug builds of the app and the host use `$VAULTKEEP_BROWSER_SOCKET` instead if it is set, and the host also takes
  `--socket <path>`. Release builds accept no other path.

## Connect

1. Start VaultKeep and unlock it. Once per installation, click **Connect Chrome** in VaultKeep's
   Settings, Browser tab, so that Chrome can find the app. Do it again after moving the app. VaultKeep
   refuses while it runs from a temporary or read-only location, such as the disk image or the Trash.
2. Click the VaultKeep toolbar button, then **Connect to VaultKeep**. A small window opens and shows six digits.
   VaultKeep shows a request with six digits of its own: if they are the same, click **Approve** there and confirm
   with Touch ID or your Mac password. If they differ, or you did not click Connect, click **Deny**. Closing either
   window refuses, and the request ends after a minute.

You connect again each time the browser restarts, in a build that is not signed also each time VaultKeep restarts, and
after the extension is reloaded or updated. The key the extension signs its requests with is kept in memory only
(`chrome.storage.session`) and never written to the browser profile, so a program that reads your profile folder
cannot use it to ask VaultKeep for logins. In a build without a keychain entitlement (development builds and the
ad-hoc signed download), the app cannot persist approved browser keys to the data-protection Keychain (which requires
signing entitlements), so approvals last in memory until VaultKeep quits.

If the popup says Chrome is not set up for VaultKeep, click **Connect Chrome** in VaultKeep's Settings, Browser tab. If it
still says so, check that `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.vaultkeep.browser.json`
exists, its `"path"` points to an existing `vaultkeep-browser-host` binary, and `"allowed_origins"` includes the
extension ID shown in `chrome://extensions` (`chrome-extension://jnpmkdcgfenmdidiklfjlnjbaleolopf/`).

## What it does

- Shows a VaultKeep button in the fields of a payment form on an `https` page. Choose a card, and the app asks whether
  the page may have it. The list on the page holds titles and last four digits only.
- Shows a VaultKeep button in login, sign-up and one-time-code fields. Choose a login to fill it, pick
  **Generate strong password** on a sign-up or change-password form, or fill a one-time code. A generated password
  is stored in your vault before it is filled, and listed in the app under **Generated Passwords**. It follows the
  `passwordrules`, `minlength` and `maxlength` of the new-password fields, and the menu says how long it is when
  the form's rules change that. A page cannot weaken it: rules that lead below 8 characters or 10 different characters,
  or are over 1,000 characters long, are ignored, and so are required kinds of character that are too many for the
  length, while the length limits still hold. The menu says when rules were ignored.
- The app has a copy of Apple's list of the password rules of popular sites
  ([password-manager-resources](https://github.com/apple/password-manager-resources), MIT), updated with releases; it
  never downloads it. On a listed domain and its subdomains the list wins over the page. Only the list's maximum can
  take a password below 8 characters; the menu then says how many characters the site allows. Where the list states no
  maximum, the page's maximum still applies, from 8 characters up and not below the list's minimum. Where it names no
  characters, the usual kinds are used, or the page's if it names any, with the same limits as above. The menu says when
  one of these was ignored. **Generate password** in the toolbar popup follows the list too, but knows no form and no
  page's rules.
- The arrow beside **Generate password** sets the length, whether there are symbols and look-alike characters, or a number
  of words instead. The extension keeps these choices, never a password, and only the popup uses them. The listed rules
  of a site win over them, and the popup says so when they changed the result. An app that is older than the extension
  knows only the length; the popup then says to update it.
- To stop a page from
  tricking you into clicking a hidden menu, the menu only accepts a mouse click made at least 0.3 s after it
  appeared, while the page has not covered, faded, clipped or moved it. If the page changes the menu, it closes
  without filling; use the toolbar popup instead.
- The toolbar popup lists the logins saved for the current site. You can search them by words of the title and username,
  with or without accents, copy the username, password or current one-time code, and fill the page. VaultKeep does the
  copying, so a copy is cleared and kept on this Mac like one made in the app; the popup never writes to the clipboard.
- On a site without a login, the toolbar popup warns when the address only looks like one a login is saved for: a letter
  changed, added, missing or swapped (`paypa1.com`), a letter of another script, or the saved name inside another one
  (`paypal.com.login.example`, `paypal-login.example`). The app compares on this Mac and answers with the saved domain and
  nothing else. **This is a site I trust** ends the warning in the popup for that scheme, host and port, until you click **Warn again**.
  Saved names under five letters give one only for letters that look the same or for the whole saved domain inside the
  address. The same name with another ending, such as `google.de`, gives no warning, and neither does a name that a
  service gives its customers, such as `paypal-team.slack.com`. No warning does not mean that a site is genuine.
- **Add this site to a login**, a button in the popup on a site without a login and otherwise under its **⋯** button,
  adds the page's scheme, host and port to a login you choose in the app. The app gets only that address and answers with
  the chosen login's title and username, never its password. An `http` page is not added to a login with an `https`
  address. The popup closes when the app comes forward; open it again to see what happened.
- **I sign in here with…**, below it on a site without a login, is for sites where you use your account at Google, Apple,
  GitHub or another service. The app asks which service and, if you like, which account there, and saves a login without a
  password, with a plain custom field **Signs in with**. From then on the popup and the button in the page's fields say
  "Sign in with Google (ada@example.com)". VaultKeep presses nothing on the page and never fills such a login. Add the
  field yourself to any login without a password for the same result; once the login has a password, it is filled as usual.
- Command-Shift-L fills the page when exactly one login is saved for it and the page has a login form outside any frame.
  Otherwise, or when VaultKeep is locked or the browser is not connected, it opens the toolbar popup. The same site
  rules apply as for any fill, and only your key press starts it, not a page. You can change the key at
  `chrome://extensions/shortcuts`; the popup shows the one in force once VaultKeep is unlocked. Chrome may leave it unset
  if another extension already has it, and cannot open the popup in a window without a toolbar. Without another login
  form on the page, a lone email field (a newsletter box) or a sign-up form with one password field looks like one and
  is filled.
- A right click in a text field has a **VaultKeep** menu: **Fill Username**, **Fill Password**, **Fill One-Time Code** and
  **Generate Password**. It works on fields the extension did not recognize, and changes that field only, unless each
  digit of a code has a box of its own. With several logins for the site, the toolbar popup opens to choose one. Before a
  password goes into a field that shows its text, the page's menu asks. The same site rules apply as for any fill, also
  in frames, and only your choice in Chrome's menu starts it, not a page. Needs the `contextMenus` permission, for which
  Chrome shows no warning.
- **Sign in where Chrome itself asks for a password**, a switch in the popup that is off at first. Routers, test servers
  and some company pages have no login form; Chrome opens a window of its own instead. With the switch on, VaultKeep asks
  first: it shows the address, warns if the connection is not encrypted, and lists the logins that fit. Choose one, or
  click **Cancel** and Chrome's window opens as before. Chrome's window also comes at once when no login fits, when the app
  is closed or locked or has another question open, for a proxy, for a tab or a Chrome window that is not in front, and
  when the site refuses the login you chose. After **Cancel** or such a refusal, Chrome alone asks for that address in that
  tab for five minutes, so a page that reloads itself cannot bring VaultKeep to the front again and again; turn the switch
  off and on to be asked sooner. Chrome keeps the login you chose until you quit Chrome, also while VaultKeep is locked. An
  address such as `http://192.168.1.1` is another device on another network, and the app says so. Only the page and frames of its own origin get a login, never a picture or a script. This needs
  the permissions `webRequest`, by which Chrome tells the extension about such a page, and `webRequestAuthProvider`, which
  lets it answer. Chrome gives neither without access to all sites (`host_permissions`), which the extension's buttons in
  login forms need as well, so the warning Chrome shows stays the same. The extension listens to no other request.
- When you submit a form with a password VaultKeep does not have, the app asks whether to save it or update an
  existing login. It asks only after you click or press Enter; a page that submits a form by itself does not count.
- **Never for this site** in that prompt stops the offers on exactly that scheme, host and port: the `http` page, another
  port or a subdomain is still offered. Only that address is kept, in the extension's local storage, until you click
  **Ask to save again** in the popup on the site or remove the extension. Filling and generating go on there. The app
  offers this answer only to an extension that can keep it, so update both if you do not see it.
- If a submitted login is not saved (the app is closed or locked, the browser is not connected, another VaultKeep prompt
  is open or the vault cannot be written), the toolbar button shows a count and the popup lists the site, the
  username and why. The password is not kept, and the list is gone
  when you quit the browser or reload the extension. Choosing **Not now** or **Never for this site** in the app is not
  listed, unless Chrome could not store the latter.

Logins fill only on the site they were saved for and its subdomains. A login saved for an `https` address never fills
on plain `http`. The extension does not fill into frames from another origin.

## Tests

```sh
for f in *.js lib/*.js; do
  # Modules are read as such: Node 22 accepts a broken module in `--check file`.
  if [ "$f" = connect.js ] || grep -qE '^(import|export) ' "$f"; then
    node --input-type=module --check < "$f"
  else
    node --check "$f"
  fi
done
node --test tests/*.test.js
```

These run without a browser. To try the extension in a browser with the real app, on an invented vault:

```sh
npx playwright install chromium   # once: Chrome for Testing
sh scripts/try-chrome.sh          # from the repository root
```

It connects, approves, fills, saves, updates and generates like a user, and prints `PASS` or `FAIL` for every step. It does
not touch your vault, browsers or clipboard. The system's Touch ID or password dialog is the one part it answers itself.
