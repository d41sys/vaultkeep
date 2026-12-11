# VaultKeep for Chrome

Fills and saves logins from the VaultKeep Mac app in Chrome, Chromium, Brave, Edge, Vivaldi and Arc. The extension
has no build step and no dependencies; it talks to the app through the native messaging host
`vaultkeep-browser-host`, which relays each message to the running app over a Unix socket.

## Load the extension

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Click **Load unpacked** and choose this `Extensions/Chrome` folder.
3. Copy the extension ID shown on its card (32 letters, `a` to `p`).

## Install the native messaging host

From the repository root:

```sh
swift build -c release --product vaultkeep-browser-host
.build/release/vaultkeep-browser-host install --extension-id <extension-id>
```

`install` writes `dev.vaultkeep.browser.json` into
`~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`, and into the matching folder of every other
supported browser that is installed. The manifest points at the binary's current path, so run `install` again if you
move it. `vaultkeep-browser-host uninstall` removes the manifests.

The host connects to `~/Library/Group Containers/group.dev.vaultkeep/browser.sock`. To use another socket, start the
browser with `VAULTKEEP_BROWSER_SOCKET=/path/to/socket` in its environment. The app and the host must run as the same
user; for a signed build, give both the same app group.

## Connect

1. Start VaultKeep and unlock it.
2. Click the VaultKeep toolbar button, then **Connect to VaultKeep**, and approve the request in the app.

You connect again each time the browser starts, and after the extension is reloaded or updated. The key the
extension signs its requests with is kept in memory only (`chrome.storage.session`) and never written to the
browser profile, so a program that reads your profile folder cannot use it to ask VaultKeep for logins.

If the popup says the helper is not installed, check that the extension ID passed to `install` matches the one in
`chrome://extensions`. An unpacked extension's ID changes if you load it from another folder.

## What it does

- Shows a VaultKeep button in login, sign-up and one-time-code fields. Choose a login to fill it, pick
  **Generate strong password** on a sign-up or change-password form, or fill a one-time code. To stop a page from
  tricking you into clicking a hidden menu, the menu only accepts a mouse click made at least 0.3 s after it
  appeared, while the page has not covered, faded, clipped or moved it. If the page changes the menu, it closes
  without filling; use the toolbar popup instead.
- The toolbar popup lists the logins saved for the current site. You can search them, copy the username, password
  or current one-time code, and fill the page.
- When you submit a form with a password VaultKeep does not have, the app asks whether to save it or update an
  existing login.

Logins fill only on the site they were saved for and its subdomains. A login saved for an `https` address never fills
on plain `http`. The extension does not fill into frames from another origin.

## Tests

```sh
for f in $(find . -name '*.js'); do node --check "$f"; done
node --test tests/*.test.js
```
