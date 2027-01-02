# VaultKeep

A password manager that keeps your logins, secure notes and cards in an encrypted file on your Mac. It has no account and no server. It is free and open source under the MIT license.

VaultKeep 0.2 is a preview. It has not had an independent security audit. Read [SECURITY.md](SECURITY.md) for what it protects against and what it does not, and keep another copy of your passwords while you try it.

## What works

| Part | State |
|---|---|
| Mac app, macOS 15 or later | Supported |
| Chrome extension, loaded unpacked, Chrome 127 or later | Supported. Other Chromium browsers are not tested |
| Secure notes, cards, an archive and Recently Deleted | Supported. See [What you can save](#what-you-can-save) |
| CSV, 1Password (`.1pux`, `.1pif`), Bitwarden (`.json`), Proton Pass (`.zip`), Dashlane (`.zip`) and KeePass (`.kdbx`) import in the Mac app | Supported. See [Import your logins](#import-your-logins) |
| CSV and KeePass (`.kdbx`) export in the Mac app | Supported. See [Export your logins](#export-your-logins) |
| Encrypted copy, and starting from it on a new Mac | Supported. See [Move to a new Mac](#move-to-a-new-mac) |
| Password Check: exposed, reused and weak passwords, in the Mac app | Supported. See [Check your passwords](#check-your-passwords) |
| `vaultkeep` command line tool | Supported. See [CLI.md](CLI.md) |
| Sync between your devices | Experimental |
| AutoFill in Safari and apps, Touch ID unlock | Experimental. Not in the preview build |
| Credential Exchange import | Experimental. It cannot be started yet |
| iPhone app | Experimental. Source only |

"Experimental" means the code is in the repository and compiles, but it is not tested end to end and may not work. Passkeys cannot be stored.

## Install the preview build

The preview is for Apple silicon Macs. Apple has not notarized it, and it is signed only "ad hoc", so Apple has not checked it and macOS cannot tell you who built it.

An unsigned build like this one has these limits:

- No AutoFill in Safari or apps, and no Touch ID unlock. You unlock with your master password.
- You approve Chrome again each time VaultKeep or Chrome restarts.
- Device sync, which is experimental, forgets paired devices when VaultKeep quits.

Intel Macs can build from source. That is not tested.

1. From the [releases page](https://github.com/d41sys/vaultkeep/releases), download `VaultKeep-<version>-macos-arm64.zip`, `VaultKeep-chrome-extension-<version>.zip` and `SHA256SUMS` into one folder.
2. Check the downloads. In Terminal, go to that folder and run:

   ```sh
   shasum -a 256 -c SHA256SUMS
   ```

   Both files must say `OK`. If one does not, do not open it. Safari unpacks ZIP files by itself unless you turn off "Open safe files after downloading", and the check needs the ZIP files.
3. Unzip the app and move `VaultKeep.app` to the Applications folder. Do this before anything else.
4. Open VaultKeep once. macOS refuses to open it.
5. Open System Settings, choose Privacy & Security, scroll down to Security and click Open Anyway. Confirm, and open VaultKeep again. Do this only for a download whose checksum matched.

## Build from source

You need Apple's Command Line Tools with the macOS 26 SDK or later (`xcode-select --install`). You do not need an Apple account, and Xcode only for the [actions in Shortcuts](#what-you-can-save). The first build downloads one dependency, [Swift Argument Parser](https://github.com/apple/swift-argument-parser).

```sh
git clone https://github.com/d41sys/vaultkeep.git
cd vaultkeep
NO_ACTIONS=1 sh scripts/release.sh
```

If you have Xcode, leave out `NO_ACTIONS=1`, and the app has its actions in Shortcuts too.

The app is `.build/dist/VaultKeep.app`, with the command line tool and the Chrome helper inside. Move it to the Applications folder. It is built for the processor of your Mac and has the same limits as the preview build. A build you make this way (a source build) keeps its vault in `~/Library/Application Support/VaultKeep`, apart from the one a signed build will keep. The extension is in `Extensions/Chrome`, and also in a ZIP next to the app.

## First start

Create a vault and choose a master password of at least 8 characters. A few unrelated words work well. Nobody can recover it: if you forget it, the vault cannot be opened.

VaultKeep locks after 5 minutes without use, which you can change in Settings, and when your Mac sleeps or the screen locks. Closing the window does not lock it. A copied password is cleared from the clipboard after 90 seconds, when VaultKeep locks and when it quits.

Turn on Open at Login in Settings to have VaultKeep in the menu bar after every restart, so that Chrome can reach it. It starts without a window and stays locked until you unlock it. macOS keeps this switch too, in System Settings, General, Login Items. Move VaultKeep to the Applications folder first.

Screenshots and shared screens leave VaultKeep out, so that a password is not shown by accident in a call. To take a picture of the app, turn this off in Settings. On macOS 15 a screen share can sometimes show it anyway; see [SECURITY.md](SECURITY.md#what-vaultkeep-does-not-protect-against).

## What you can save

- **Logins**, with websites, username, password, one-time code, notes and custom fields. Filled in on their websites.
- **Secure notes**, a text under a title. A long one can have headings, lists, links and code; see below.
- **Cards**, with the name on the card, number, expiry date, security code and PIN. Chrome fills them in on payment pages; see [Pay with a card](#pay-with-a-card). A card that ran out, or does so within two months, has a mark in the list, and its page says when. The list of cards says how many there are; the cross beside it hides that until the date of a card changes.

Each can have custom fields, tags and a favorite mark.

**Passports, bank accounts, servers.** Click + and choose New with Fields for to start with the right fields: bank account, passport, driving licence, identity card, software licence, membership, server or database. Only the values are left to type, and numbers and passwords that should not be seen are hidden. A server or database becomes a login, the others a secure note. In a login or secure note you have already, Add Fields for… under its custom fields adds those that are missing. A new field you leave empty is not saved. To use the fields of an item again, choose Keep These Fields as a Template… in the same menu. A template holds the names of the fields and which are secret, never a value. Yours stay in the settings of this Mac and do not sync; Edit Templates… renames and removes them.

**Large letters.** To type a password on a TV or another computer, or to answer a bank that asks for "the 3rd and 7th character", click the button with the two letters beside it, or press Option-Command-L. Each character stands in a box with its number. Spaces and characters that cannot be seen are marked.

**Wi-Fi for guests.** For a login or secure note with your Wi-Fi password, choose Show Wi-Fi as QR Code in its actions (Command-K). A guest points the phone's camera at it and joins. The command is there if the item has a field called Network or SSID, or if its title or a tag says Wi-Fi. You can correct the name of the network before the phone reads it, and save it in the item. The code has the password in it, so treat a picture of it like the password.

**A password for something else.** Choose Vault, Password Generator, or open it from the menu bar icon, for a Wi-Fi network, a PIN or someone else. The choices are kept for the next time, and what you copy is listed in Generated Passwords. It also works while the vault is locked; then nothing is listed.

**One account saved twice.** Type "double" in the Mac app to open Double Logins. It lists logins with the same username on the same website, shows what differs, and makes them one: the login you keep gets the websites, tags, notes and fields of the others, and their passwords as old passwords. The others move to Recently Deleted, and Undo takes it back. If it is two accounts after all, choose Not a Double.

**Search.** Words find items by title, username, website and tag, whatever the case and accents. To be more exact, type a name and a colon: `tag:work`, `site:github`, `user:ada`, `title:bank`, `kind:card`, `is:favorite`, `is:expiring`, `has:code` or `has:note`. A minus in front leaves items out, as in `tag:work -site:github`, and quotes keep words together. The ? beside the search lists these. They also work in the menu bar window and in `vaultkeep list`, but not in the Chrome popup.

**Kept searches.** To use a search again, choose Keep This Search beside it and give it a name. It is then in the menu beside the search, with the number of items it finds now, and `vaultkeep list --search "Work, no code"` lists the same items. If a filter was chosen, its words are kept too. Archived items are found only if the words say `is:archived`. Choose Edit Kept Searches to change or remove them. You can keep 20. They stay on this device, encrypted with the key of your vault: they are not synced, exported or in a backup.

**What you used last.** The quick search in the menu bar lists the five logins you copied or filled last before you type, then your favorites. The list stays on this Mac, encrypted with the key of your vault, and is not synced or exported. Clear empties it, and a switch in Settings, General, turns it off.

**Quick search from any app.** In Settings, General, set a shortcut, such as ⌥ and the space bar. It opens a small search over the app you are in: type a few letters, press Return, and the password is copied and the window gone, with the keyboard back where you were. Escape, the same keys again or a click elsewhere close it too. VaultKeep needs no permission for this, and it must be running.

**Actions in Shortcuts.** The Shortcuts app of macOS has four actions of VaultKeep: Lock VaultKeep, Generate a Password, Open Quick Search and Show an Item. Put one in a shortcut, and you can give that shortcut a key or run it from Spotlight. A new password is copied to the clipboard and listed in Generated Passwords; no action passes a password, username or title on to the shortcut. Show an Item opens the window with your words in the search. Except for locking, the vault must be unlocked: if it is not, VaultKeep opens so that you can unlock it, and you run the shortcut again. To turn the actions off, use the switch in Settings, General.

**Several items at once.** In the Mac app, hold ⌘ and click items in the list, or hold ⇧ and click or press ↑ and ↓ for a range. ⌘A selects every item the list shows. You can then archive, delete, favorite or tag all of them in one step, and Undo takes that step back for all of them.

**The same again.** Choose Duplicate (⌘D) to start a new item with the values of one you have, for example a second account on the same website. Old passwords and the one-time code are not copied, and nothing is saved until you choose Save.

**Tags of the whole vault.** In the Mac app, choose Manage Tags in the menu beside the search to rename a tag or remove it from every item at once, also from those in the archive and in Recently Deleted. Give it the name of another tag and, after a question, the two become one. Kept searches that name the tag follow a new name. Undo takes it back.

**A username of its own.** Click Generate beside the username of a login to get random words with a number, your own address with a tag, such as `ada+k3v9xq@example.com`, or a new name at a domain of yours. No two websites then have the same one, and an unwanted mail shows which of them passed it on. A tag only works if your mail provider supports it. VaultKeep offers the address that most of your logins use.

**Notes with headings and lists.** Notes are plain text. VaultKeep shows these signs in them as what they stand for:

| Typed | Shown |
|---|---|
| `# Router`, `## Steps` | A heading |
| `**bold**`, `*italic*` | Bold and italic words |
| `- cable`, `1. Turn it off` | A list. Two spaces before it put it one step in |
| `- [ ] call`, `- [x] call` | A list to tick off. Change the tick in the editor |
| `> do not reset` | A quote |
| `` `code` ``, or lines between two lines of ` ``` ` | Code. A block of it has its own copy button |
| `https://example.org`, `[the settings](http://192.168.1.1)` | A link, with its address behind it if the words say something else |

Only `https`, `http` and `mailto` links open, and no picture is loaded. Signs inside a password, such as `pass*word*1`, `*Xk9!*` or `#1`, stay as they are. To see a note exactly as typed, click Show as plain text beside it; VaultKeep then shows all notes on this Mac that way until you change it back. Copying, searching, exports and the command line always use the text as typed.

**Archive.** Put an item there that you no longer use but want to keep. It is not listed with the others, filled in or suggested, until you take it out again.

**Recently Deleted.** A deleted item stays there whole for 30 days. To get it back, open Recently Deleted and click Put Back. After 30 days, or when you choose Delete Now or Empty, it is removed from the vault for good. Until then it is also whole in every backup, encrypted copy and Backup Folder copy you or VaultKeep make. Removing it does not reach copies made earlier: they still hold it.

### If you come from version 0.1

Version 0.2 writes the vault in a new format, from the first change you make. After that, VaultKeep 0.1 cannot open the vault. Before that change VaultKeep makes a backup of the old file, named `vault-<time>-before-<version>.vaultkeep`, in the `Backups` folder ([where that is](#your-data)). VaultKeep 0.1 can open that one.

To pair two devices or sync them, which is experimental, both need the same version of VaultKeep. If the versions do not fit together, the device that shows the pairing code says so: update VaultKeep on both. The `vaultkeep` command of version 0.1 does not work with the app of 0.2, nor the other way round.

Secure notes and cards that version 0.1 imported from 1Password stay logins with a tag. Importing the same file again does not add them a second time.

## Connect Chrome

1. In VaultKeep, open Settings, choose Browser and click Connect Chrome. You do this once, and again if you move the app. If Chrome is set up for another copy of VaultKeep, VaultKeep offers at launch to reconnect it, and changes nothing unless you say yes.
2. Unzip the extension into a folder you will keep, because Chrome loads it from there.
3. In Chrome, open `chrome://extensions`, turn on Developer mode, click Load unpacked and choose that folder.
4. Unlock VaultKeep. Click the VaultKeep button in Chrome's toolbar, then Connect to VaultKeep.
5. A small window shows six digits and VaultKeep shows a request with six digits. If they are the same, click Approve in VaultKeep and confirm with Touch ID or your Mac password. If they differ, or you did not click Connect, click Deny.

If no VaultKeep button appears in a field, right-click it, choose VaultKeep and then what to put there: the username, the password, a one-time code or a new password. Nothing else on the page changes.

If a site has no login because you saved yours for another address, open the VaultKeep button on that site and click Add this site to a login (under ⋯ if the site has a login already). Choose the login in VaultKeep and click Add site. Chrome fills it there from then on. An `http` page is not added to a login with an `https` address.

Repeat steps 4 and 5 after VaultKeep or Chrome restarts, or after the extension reloads. [Extensions/Chrome/README.md](Extensions/Chrome/README.md) says what the extension does.

### Pay with a card

On a payment page, click the VaultKeep button in the card number field and choose a card. VaultKeep comes to the front, shows the address of the page, and asks. Click Fill card: the page gets the number, the name and the expiry date. The security code goes along only if you tick its box, each time anew.

Cards are offered on `https` pages only, and not in a payment form that the shop takes from another company's site, because VaultKeep does not fill there. Cards in the archive are not offered.

## One-time codes

A login can make the codes a website asks for in two-factor authentication. When the website sets this up, give VaultKeep what it shows, in one of these ways:

- **A setup key or link.** Edit the login and type or paste it as the one-time code.
- **A QR code on the screen.** Choose File, Scan Code on Screen, point at the browser window that shows it, and click Share This Window, as macOS calls it. macOS gives VaultKeep a picture of that one window, which is read in memory and dropped. Then choose a login or make a new one.
- **A picture of a QR code.** Edit the login, then drop or paste an image of the QR code, or choose the file.
- **A setup link you can click** (it starts with `otpauth:`). The Mac app opens, asks you to unlock if it is locked, and shows the service and account from the link. Choose a login or make a new one. Nothing is saved until you do. A login that has another code is replaced only after you agree. VaultKeep forgets a link that you have not used after 10 minutes.

Any web page can send such a link, so add the code only if you asked the website for it. Another app on your Mac may also open `otpauth:` links, and then macOS decides which app gets them.

**From Google Authenticator.** In that app, choose Transfer accounts, then Export accounts, and take a picture of each QR code it shows. In VaultKeep for Mac, choose File, Codes from Google Authenticator, and drop, paste or choose the pictures. VaultKeep lists every account with the login it fits; you can choose another one, make a new login or leave it out. It says when a picture is missing. Saving makes a backup first, and a login that has another code is replaced only after you agree. Codes that count up with each use cannot be taken over. Then delete the pictures, also on your phone: who has one can make your codes.

To see every code at once, type One-Time Codes in the search of the Mac app and press Return. Favorites come first. Type to find a login, press Return or click to copy its code, and press Command-Return to open the login. In its last 5 seconds a code turns red, with the next one beside it. Logins in the archive are not listed.

## Import your logins

VaultKeep imports the `.1pux` file of 1Password 8, the `.1pif` file of 1Password 7, the `.json` file of Bitwarden, the `.zip` files of Proton Pass and Dashlane, the `.kdbx` file of KeePass apps and CSV files. A CSV file is UTF-8 text with commas between the values. It recognises its own export and those of Chrome, Apple Passwords, Safari, Firefox and LastPass by their column names, not by their file names.

| File from | State |
|---|---|
| 1Password 8, `.1pux` ([how to export](https://support.1password.com/export/)) | Read as [1Password describes it](https://support.1password.com/1pux-format/). Not yet confirmed with a real export |
| 1Password 7, `.1pif` file or folder | 1Password does not describe it; read as open-source converters show it. Not yet confirmed with a real export |
| Bitwarden, `.json` ([how to export](https://bitwarden.com/help/export-your-data/)) | Read as [Bitwarden describes it](https://bitwarden.com/help/condition-bitwarden-import/). Not yet confirmed with a real export |
| Proton Pass, `.zip` ([how to export](https://proton.me/support/pass-export)) | Proton does not describe what is in it; read as [Proton's open-source apps](https://github.com/ProtonMail/WebClients) write it. Not yet confirmed with a real export |
| Dashlane, `.zip` ([how to export](https://support.dashlane.com/hc/en-us/articles/32905278138002-Export-your-Dashlane-data-to-a-CSV)) | Dashlane does not describe its columns; read as [Buddy describes them](https://pwbuddy.com/export-formats/dashlane) and as open-source importers read them. Not yet confirmed with a real export |
| KeePass, KeePassXC and other KeePass apps, `.kdbx` | Versions 3.1, 4.0 and 4.1. Tested with files saved by KeePassXC 2.8, not with other apps. A file that VaultKeep exported gives back every item as it was |
| VaultKeep ([Export your logins](#export-your-logins)) | Recognised. Every field is read back, with secure notes, cards and what is in the archive |
| Chrome ([how to export](https://support.google.com/chrome/answer/95606)) | Recognised. Confirmed with an export from Chrome 159 on a Mac |
| Apple Passwords and Safari | Recognised by the columns [Apple describes](https://developer.apple.com/documentation/SafariServices/importing-data-exported-from-safari). Not yet confirmed with a real export |
| Firefox | Recognised by the columns [Firefox writes](https://github.com/mozilla-firefox/firefox/blob/main/toolkit/components/passwordmgr/LoginExport.sys.mjs). Its dates, ids and form addresses are left out. Not yet confirmed with a real export |
| LastPass | Recognised. Secure notes become secure notes, and the folder a tag. Empty folders are left out and listed. Forms in notes, such as cards, stay text. Not yet confirmed with a real export |
| Any other CSV file | You say what each column holds |

To export from Chrome, open Google Password Manager, choose Settings and, next to Export Passwords, Download file.

**Safari** exports a ZIP file. Open it in Finder and choose the `Passwords.csv` in it. The payment cards beside it are not imported.

Some things are not in a file, so get them before you leave the other program:

- **LastPass** [leaves out](https://support.lastpass.com/help/export-your-passwords-and-secure-notes-lp040004) the one-time codes of logins and attached files. Set the codes up again and save the files. LastPass can also write `&amp;` for `&` and `&lt;` for `<`, in passwords too. VaultKeep keeps such a value as it is and lists its row, so that you can compare it with LastPass.
- **Apple Passwords and Safari** leave out passkeys. On each site where you use one, create a new passkey elsewhere or set a password.

For any other CSV file, the first row must name the columns. You need a column for the password and one for the title or the website. Columns you do not assign are kept as secret custom fields, unless you choose to leave them out. If VaultKeep does not know the names, it asks whether the first row really names the columns.

1. Unlock VaultKeep and choose File, Import, or Import from Another App in an empty vault.
2. Choose the file. For a KeePass file, enter its password, choose its key file if it has one, and click Open. For a CSV file VaultKeep does not recognise, check what each column holds and click Continue.
3. VaultKeep shows how many items it will add, complete and skip, which ones conflict with a saved item and what it cannot read.
4. A login in the file that only adds to a saved one completes it, unless you choose otherwise. Several that complete the same login count as one and share one choice. For each conflict, keep the default or choose another: the default adds the file's login as a new one, except where the only news cannot be taken by the saved login (see below), which is skipped. Where it is offered, you can update the saved login instead.
5. Import. VaultKeep makes a backup first and saves all items at once, or none.
6. Unless it is a KeePass file, the file still holds your passwords in plain text. Delete it. VaultKeep offers to do that, and the file does not go to the Trash.

Completing and updating never clear anything. An update takes the file's values: the old password goes to the history, and an old username, note or one-time code is kept as a secret field. An `http` address is never added to a login that has an `https` one, unless an `http` address of the login already covers it. Old passwords from a file fill only the free places of the history, which keeps 50, and a login takes custom fields from a file up to 1,000 in all. A login in the file whose only news is an `http` address, old passwords or custom fields that the saved login cannot take is skipped, unless you choose to add it as a new one. Before and after saving, VaultKeep lists the items, values and files it leaves out. The labels of websites, and the name, email address and sign-in address of the 1Password account, are not imported and are not in that list. Another title alone does not add a login that is already saved, and the list names that title.

Secure notes are compared by title and text, and cards by number, or by title if one has no number. A note whose text has changed is a conflict, and two notes of one title are both kept. What is saved stays where it is, in use or in the archive, wherever the file has it.

A CSV file can be at most 20 MB and 20,000 rows. A `.1pux` or Proton Pass `.zip` file can be at most 4 GB, with at most 200 MB of data besides attached files, and 20,000 items. In a Dashlane `.zip` file, each CSV file can be at most 20 MB, and all together 20,000 rows. A `.1pif` file or a Bitwarden `.json` file can be at most 200 MB and 20,000 items. A `.kdbx` file can be at most 256 MB, 512 MB once unpacked, with 20,000 entries and 20,000 groups.

### From 1Password

- **Imported:** logins and passwords with title, websites, username, password, notes, favorite, tags, one-time code, custom fields and old passwords (the newest 50). Secure notes become secure notes, and credit cards become cards; what a card has no place for, such as the bank, is kept as a custom field. Other items, such as identities and bank accounts, become logins without username and password, tagged with their type. Archived items go to the archive. With more than one vault, the vault's name is a tag.
- **Not imported:** passkeys, attached files and documents, the labels of websites, the descriptions of vaults, details of the 1Password account, and items in the trash. VaultKeep names each attached file; save those from 1Password before you leave it.
- **Passkeys** are not in the file. On each site where you use one, create a new passkey elsewhere or set a password before you leave 1Password.
- **1Password 7** exports one vault at a time, so import the file of each vault. Its folders become tags. Choose the `.1pif` folder rather than the `data.1pif` file in it, so that VaultKeep can name the attached files; it never opens them, and Delete File removes only `data.1pif`: the attached files stay on disk, unencrypted, until you delete the folder. An archived item may arrive outside the archive. This import is not yet confirmed with a real export: check your logins before you delete anything.

### From Bitwarden

Choose `.json` as the file format, not `.json (Encrypted)`: VaultKeep cannot open that one and says so. The `.csv` file has no cards and identities.

- **Imported:** logins with websites, username, password, notes, favorite, one-time code, custom fields and old passwords (the newest 50). Secure notes become secure notes, and cards become cards; the brand of a card is kept as a custom field. Identities and SSH keys become secure notes with a field for each value, tagged with their type. The name of a folder becomes a tag. Archived items go to the archive.
- **Websites:** VaultKeep fills a login on its saved websites and their subdomains. How Bitwarden matches a website is not imported. One that is a regular expression, or that Bitwarden never fills on, becomes a custom field, so VaultKeep does not fill there.
- **Not imported:** passkeys, attached files, Sends, items in the trash, and the settings for asking for the master password again and for filling when a page loads. VaultKeep lists the logins with a passkey. It cannot list attached files, because the file does not name them: save those from Bitwarden before you leave it.
- **Passkeys:** on each site where you use one, create a new passkey elsewhere or set a password before you leave Bitwarden.

### From Proton Pass

Choose ZIP without encryption as the file format: VaultKeep cannot open the encrypted one and says so. The `.json` file in the ZIP file can be imported too.

- **Imported:** logins with websites, username, email, password, note, one-time code and extra fields. Notes become secure notes, and cards become cards. An alias becomes a secure note with its address, tagged `alias`. Identities, Wi-Fi networks, SSH keys and custom items become secure notes with a field for each value, tagged with their type. A pinned item is a favorite. The path of an item's folders becomes a tag. With more than one vault, the vault's name is a tag.
- **Websites:** how Proton Pass matches a website is not imported. One that it never fills on, or that is a pattern, becomes a custom field, so VaultKeep does not fill there.
- **Not imported:** passkeys, attached files, items in the trash, the descriptions of vaults, and links to Android apps. VaultKeep lists the logins with a passkey and names each attached file. Vaults that others share with you are not in the file at all.
- **Passkeys:** on each site where you use one, create a new passkey elsewhere or set a password before you leave Proton Pass.

### From Dashlane

In Dashlane on the web, open Settings, choose Export data and then Export to CSV, and pick the ZIP file it saves: there is nothing to unpack and no column to assign. VaultKeep cannot open the encrypted `.dash` file and says so. Each CSV file in the ZIP file can be imported alone too, for example where Safari has unpacked it or the Mac app saved a folder.

- **Imported:** logins with website, username, password, note and one-time code; a second and third username become custom fields. Secure notes become secure notes, and cards become cards; the country and bank of a card are kept as custom fields. Bank accounts, IDs and personal info, such as addresses and phone numbers, become secure notes with a secret custom field for each value, tagged with their type. Categories become tags.
- **Columns VaultKeep does not know** are named before the import, and their values are kept as secret custom fields.
- **Not imported:** other files in the ZIP file, such as Wi-Fi networks. VaultKeep names each one.
- **Not in the file at all:** passkeys, attached files, and logins that others share with you only to fill in. Save the files from Dashlane before you leave it. On each site where you use a passkey, create a new one elsewhere or set a password.

### From KeePass

- **Imported:** every entry, as a login, with title, username, password, websites, notes, tags, one-time code, custom fields and old passwords (the newest 50). The path of an entry's groups becomes one tag, such as `Work/Servers`. An expiry date becomes a custom field; one that cannot be read is listed. A `{REF:…}` reference to another entry is replaced by what it stands for.
- **References that stay text:** one that leads to no entry or to more than one, and one to a password in a title, username, website or note, where it could be seen. In a file with very long notes or very many references, some also stay. VaultKeep lists them.
- **Not imported:** passkeys, attached files, entries in the Recycle Bin, and the notes of groups and of the file. VaultKeep names each of these entries, files and groups. Auto-Type and URL override settings are listed too. Icons, colors, what plugins store, and what earlier versions of an entry had besides the password are left out without a word.
- **Passkeys:** on each site where you use one, create a new passkey elsewhere or set a password before you leave KeePass.
- **Cannot be opened:** files that need a YubiKey or another security key, files encrypted with Twofish, `.kdb` files of KeePass 1, and files whose key takes more than 2 GB of memory or far more time than usual. VaultKeep says what to change in your KeePass app.
- **Limits:** one import takes up to 20,000 entries and 20,000 groups, and from all entries together 1,000,000 fields, 400,000 earlier versions and 200,000 websites and attached files. One entry can have up to 1,000 websites. VaultKeep refuses a file with more, and one with very long names, tags, usernames, passwords or notes.
- VaultKeep only reads the file. It does not change it, offer to delete it, or keep its password.

You can also add logins one at a time, or paste text on the Paste & Parse screen and check what VaultKeep read before you save it. Updating a saved login from pasted text never replaces its one-time code. A different code is kept as a secret field.

## Check your passwords

Open Password Check from the search. It lists:

- **Exposed:** the password is in a data breach that [Have I Been Pwned](https://haveibeenpwned.com/Passwords) knows.
- **Reused:** two or more logins have the same password.
- **Weak:** the password is short or simple, or it is a common password, the username or the site's name with digits, symbols, capitals or swapped letters added. The strength meter uses the same rule.
- **Website without a secure connection:** the address is saved with `http://`, so others on the network can read or change the page. Addresses in a home network are not listed. Use HTTPS changes one address, and Use HTTPS for All shows the list and changes all but those with a port of their own. Undo brings them back. VaultKeep does not ask the websites, and one may not support https. A login saved with an `https` address is not filled on the `http` page.
- **Two-factor sign-in available:** the website takes one-time codes, and the login has none. Open Instructions opens the website's own page about it. I Have It Elsewhere hides the login here on this Mac; Show Hidden brings it back. The list of websites is from [2FA Directory](https://2fa.directory) and is part of the app: nothing is looked up. It does not know every website.

All this is found on your Mac, except for exposed passwords. Exposed ones are looked up only when you press the button. VaultKeep then sends the first 5 characters of each password's SHA-1 hash to `api.pwnedpasswords.com`, and compares the answers on your Mac. It does not send the password, or which login it is for. Besides this, only sync and Change Password on Website use the network, and none of them starts by itself. If a check stops early, VaultKeep says how many passwords were checked. The results are gone when VaultKeep locks or quits.

In a terminal, `vaultkeep check` lists the same; see [CLI.md](CLI.md#check).

To change one, click the lock beside it, or choose Change Password on Website (Option-Command-O) for any login that has a website. VaultKeep asks the website where its page for that is and opens it in your browser. If the website does not say, the website itself opens. [SECURITY.md](SECURITY.md#the-network) says what the website learns from this.

A password that is in none of the lists can still be known to someone. The check covers the current password of each login. It leaves out the archive, Recently Deleted, and old or generated passwords.

## Find passwords in files

Open Passwords in Files from the search and choose a folder, such as Downloads. VaultKeep looks only in that folder and lists the files that hold passwords in plain text:

- exports of 1Password, Bitwarden, Proton Pass, Dashlane, KeePass, Chrome and other tables with a column of passwords
- files with a password that is in your vault, if it has 8 characters or more and is not one of the most common ones
- `.env` files with values for names such as `TOKEN` or `SECRET`; [`vaultkeep import-env`](CLI.md#import-env) moves those into the vault

Each row says what was found and how many, never a value. Show in Finder opens the folder. Delete removes the file at once, not to the Trash; backups and a synced copy can still have it. Text files over 5 MB, other kinds of files such as PDF and Word, `node_modules`, `.git`, the inside of apps, links, and files that are only in iCloud are not looked at. Everything stays on your Mac, and the list is gone when VaultKeep locks.

## Export your logins

Unlock VaultKeep and choose File, then one of two formats. Both hold all logins, secure notes and cards, those in the archive too. You confirm each export with Touch ID or your Mac password.

| | Export to KeePass (`.kdbx`) | Export as CSV |
|---|---|---|
| Encrypted | Yes, with a password you choose for the file | No |
| Old passwords | Yes | No |
| Opens in | KeePassXC and other KeePass apps | Other password managers and any text editor |

Neither has what is in Recently Deleted or the list of generated passwords.

### To KeePass

VaultKeep asks twice for the password of the file, which is not your master password unless you choose the same. Without it nobody can open the file, and VaultKeep does not keep it. The file is KDBX 4, encrypted with ChaCha20, and its key is made with Argon2id.

- One-time codes work in KeePassXC. Old passwords are in the history of an entry.
- A secure note becomes an entry with only notes, and a card one with fields such as Card Number. What is in the archive goes into a group named Archive.
- Only VaultKeep knows a favorite again; KeePass apps do not show it.
- KeePass apps end a tag at a comma or semicolon, so these become spaces in a tag. Two custom fields of one name get a number, as an entry can have only one of each.

VaultKeep opens each file once after writing it, and says so if it could not import it.

### As CSV

VaultKeep saves a file that only your user account can read. On a disk without file permissions, such as one formatted as FAT or exFAT, others can read it too.

The file is plain text: anyone who can open it can read every password, secure note and card number. Delete it after you have used it, and do not open it in a spreadsheet, which can change values or run them as formulas.

The first six columns have the names Apple Passwords uses. Columns for the kind of item, the archive and the values of a card come last, and only if the file has any: a file of logins in use is the same as from version 0.1, which cannot read one with these columns. VaultKeep can import the whole file again, unless it is over 20 MB or 20,000 items or a value holds a NUL character. It still saves such a file, and says that it cannot import it.

## Move to a new Mac

1. On the old Mac, unlock VaultKeep and choose File, Save an Encrypted Copy. The copy is your whole vault in one file, with password history and generated passwords, and it opens with your master password.
2. Bring the file to the new Mac, for example on a USB stick.
3. On the new Mac, open VaultKeep and choose Start from a Backup File. Choose the file and enter the master password. VaultKeep shows the last change and the number of items; click Use This Vault if that is the file you meant.

Any backup from `Backups` works the same way. VaultKeep offers this only while there is no vault and no backup on the Mac. Settings, Touch ID, the connection to Chrome and command-line approvals are not in the file: set them up again. Changes made on the old Mac after you saved the copy are not in it.

The file is encrypted, so it is safe to carry, and only as safe as your master password. Delete it once you no longer need it. It does not follow a later change of the master password.

### Emergency sheet

Choose File, Emergency Sheet to print one page that tells you, or someone you trust, how to open your vault: where the vault and its backups are, what to install, and a line for the master password. Write the password by hand: VaultKeep does not know it and never prints it. You see the page before you print it.

Nothing on the page is secret until you add to it. After you type the master password again you can put up to ten items on it in full, such as your email account. The page goes to the printer only. "Save as PDF" in the print window is part of macOS, and such a file is not encrypted; a printer or its queue may also keep a copy.

## Command line

The tool is inside the app. Put it on your `PATH` with a symbolic link:

```sh
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/VaultKeep.app/Contents/Helpers/vaultkeep /usr/local/bin/vaultkeep
```

Then turn on Command-line access in VaultKeep, under Settings, Command Line. It is off until you do. The first command in a terminal tab makes VaultKeep ask you to approve that tab.

```sh
vaultkeep list
vaultkeep copy "Example"
vaultkeep run --env API_KEY="My API" -- ./deploy.sh
```

[CLI.md](CLI.md) lists every command, how approvals work and how to set up shell completion.

## Your data

The preview build and a build from source keep the vault at `~/Library/Application Support/VaultKeep/vault.vaultkeep`. A signed build, which is not published yet, keeps it in the folder it shares with its AutoFill extension, `~/Library/Group Containers/<team identifier>.dev.vaultkeep/Vault`, and neither kind of build opens the other's vault. Next to it, `Backups` holds up to 30 earlier copies, made when you save changes, at most one every 15 minutes, and before every import. The first time a different version of VaultKeep, newer or older, changes your vault, it makes a backup first, and if it cannot, the change is not saved. VaultKeep does the same when another program has changed the vault file. It marks these backups with the version and keeps up to three of them on top of the 30, holding on longest to the first one made for each version. A backup opens with the master password you had when it was made. A `Kept` folder holds vault files you replaced with a backup and damaged ones; VaultKeep never deletes them. These copies are on the same disk, so they do not replace a backup of your Mac.

For a copy that survives this Mac, open Settings, choose Backups and pick a Backup Folder, such as an external disk or a folder in iCloud Drive. Five minutes after your last change, and when it locks or quits, the Mac app copies the vault there: one file per vault, device and day, keeping the newest 30 of its own and touching nothing else. Each copy is read back and opened before it counts; one made at lock or quit is opened at your next unlock. Changes made by AutoFill are copied at the next unlock. If a week passes with changes and no copy, the window says why. The copies are encrypted, but anyone who gets one can try passwords against it for as long as they like.

To see that your master password still opens a backup, a copy in the Backup Folder or any vault file, choose Check a Backup… there. It shows when the vault in the file was last changed and how many items it holds, and changes nothing.

To bring back something you deleted, look in [Recently Deleted](#what-you-can-save) first. If it is no longer there, open Settings, choose Backups, open a backup and copy it back. An item you overwrote by mistake is marked "Changed since" there. In the Mac app, click Compare to see it then and now, and put back all of its old values or only some. Every backup, encrypted copy and copy in a Backup Folder also holds, whole, what was in Recently Deleted when it was made. If the vault file is damaged or missing, VaultKeep says so and offers to open a backup. You can also read a backup from the terminal; see [CLI.md](CLI.md#read-a-file-without-the-app).

## Development

```sh
sh scripts/test.sh
cd Extensions/Chrome && node --test tests/*.test.js
```

The first command runs the Swift tests, with Command Line Tools or Xcode. The second runs the extension tests and needs Node.

## License

[MIT](LICENSE). Third-party code is listed in [NOTICE](NOTICE).
