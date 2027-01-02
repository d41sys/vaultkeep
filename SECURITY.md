# Security

This page says what VaultKeep 0.2 protects against and what it does not. VaultKeep has not had an independent security audit.

## In short

VaultKeep keeps the contents of the vault file and its backups secret without the master password. It protects against web pages, against other users of the Mac, and against someone at an unattended Mac with a locked vault. It does not detect someone with write access to the vault file removing logins or putting back an older version. The command line tool adds protection against programs reading the vault outside an approved terminal session. It does not protect against malware running as the same user: such a program can imitate the app's socket, read an approved terminal or wait for the clipboard.

## The vault file

The vault key is a random 256-bit key. It encrypts each item, and the list of generated passwords, with AES-256-GCM. The vault key is itself encrypted with a key derived from your master password with Argon2id (32 MiB of memory, 4 passes).

Someone who gets the file can try to guess your master password on their own computer, so choose a long one. Without the password, the file still shows:

- how many items it holds, counting deleted ones, and the approximate size of each;
- roughly how many generated passwords it keeps;
- roughly when it last changed, and when the master password was last set;
- random identifiers, change counters and the Argon2id settings.

Changing the master password does not change the vault key. Anyone who has the old password and an older copy of the file can still open the current vault. Backups and other copies, such as Time Machine, open with the password they were made with. Next to the vault, a `Kept` folder holds vault files you replaced with a backup and damaged ones. VaultKeep never deletes them, also not when it deletes old backups after a password change. Remove them yourself if the old password is known to someone else.

A Backup Folder gets encrypted copies of the vault file. Whoever can read the folder, or a disk or cloud service it is on, can try passwords against a copy for as long as they like. The app treats what is in the folder as untrusted: it changes and removes only files whose name and contents say they are this device's copies of this vault. The one exception is the unfinished file of an interrupted copy, which is recognised by its exact temporary name alone, as it may be incomplete. After a password change it can delete the older copies this device made; copies other devices made, and earlier versions a cloud service keeps, stay.

### Deleted items

A deleted item goes to Recently Deleted. It stays whole, encrypted and with every value, in the vault file until it is removed: after 30 days, or when you choose Delete Now or Empty. Every backup, encrypted copy and Backup Folder copy made before the removal holds it whole too. The removal does not reach those copies: they keep the item for as long as they exist. The vault keeps only a random identifier and the times of the changes, so that other devices remove the item too. The command line tool and Chrome never get what is in Recently Deleted.

If someone may have seen a password, change it at the website. Deleting the login is not enough.

### Exported files

A CSV export is not encrypted. It holds every password, one-time-code secret, secure note, card number, security code, PIN and custom field, of items in the archive too. It does not hold what is in Recently Deleted, old passwords or generated passwords.

A KeePass export is encrypted with the password you give it, which VaultKeep does not keep, and is only as safe as that password. It holds the same as a CSV export and the old passwords. Its key is made with Argon2id (64 MB of memory, 10 passes) and a new random salt for each file. Anyone with the file can see that it is a KeePass file and how large it is, nothing else. It does not follow a later change of an item or of your master password.

An encrypted copy is the whole vault, with Recently Deleted, and as safe as your master password.

## What VaultKeep does not protect against

- **Malware running as your user.** It can do what you can do: imitate the app, read what you type and what a terminal shows, read the clipboard, or replace the app.
- **A changed or older vault file.** Someone who can write the file can remove logins or put back an earlier version, and VaultKeep does not notice.
- **An unlocked, unattended Mac.** Anyone there can read what is in your vault in the app. Lock the screen, which also locks VaultKeep.
- **Programs that record the screen.** VaultKeep asks macOS to leave its windows out of screenshots, recordings and shared screens, unless you turn that off in Settings. It guards against showing a password by accident, not against malware. Apple does not promise that it works: on macOS 26 and 27 it did in our tests, while on macOS 15 a running screen share could show the window after you changed what you share. It does nothing against a camera, and does not cover the windows that macOS shows for AutoFill.
- **The clipboard.** While a copied password is on it, other programs can read it. VaultKeep clears it after 90 seconds, when it locks and when it quits, and keeps it off your other devices. Programs that record clipboard history may ignore the marks that ask them not to.
- **A forgotten master password.** There is no recovery.

## Where the files are

A source build, and the preview build, keep the vault, its backups and the app's sockets in `~/Library/Application Support/VaultKeep`. A signed build keeps them in its app group's folder, `~/Library/Group Containers/<team identifier>.dev.vaultkeep`, and macOS asks you before a program signed by someone else reaches it. Each program looks only where its own signature says: the Chrome helper and the `vaultkeep` command of one kind of build never talk to the app of the other.

## The command line tool

Command-line access is off until you turn it on. While it is on, the app listens on a socket only your user can open.

VaultKeep asks you before a terminal session can use the vault, and you confirm with Touch ID or your Mac password. If your account has no password, a click is enough.

An approval covers **everything started in that terminal session**, including install scripts and other programs you run there, and lets them read logins, secure notes and cards, those in the archive too, add and change items, and move them into and out of the archive. It does not let them delete: VaultKeep asks about every `vaultkeep delete`, names the items, and only moves them to Recently Deleted. An approval ends after 10 minutes without use, after 12 hours, when the vault locks, when VaultKeep quits, when you turn access off or when you revoke it under Settings, Command Line.

`vaultkeep run` gives the values you name to the command you name, as environment variables. That command, what it starts and any other program running as you can read them while it runs. They are not written to disk or put in an argument, and what the command prints is not filtered.

Reading a file with `--vault` does not use the app or an approval. It needs the master password.

## Chrome

The extension asks only for logins saved for the site of the page, so a web page cannot ask for another site's logins. The app cannot see the page: it trusts an approved browser to say which site that is. A tampered extension, or a program that got hold of its key, could ask for one site after another. Where no login is saved, the extension also learns whether the address only looks like one that is, and then the domain of that login and nothing else of it. Before you approve a browser, compare the six digits in the browser and in VaultKeep. A preview build keeps the approval only until VaultKeep quits.

The VaultKeep item in Chrome's right-click menu needs the permission `contextMenus`, which lets the extension add to that menu and see which field's page you chose it on. Chrome shows no warning for it. It fills only the field you clicked, by the same rules.

Signing in where Chrome itself asks for a password is off until you turn it on in the popup. Its permissions, `webRequest` and `webRequestAuthProvider`, would let an extension watch what every page loads. This one listens only for pages and frames that ask for a username and password, and while VaultKeep asks you about one, for the end of that request. The login goes to the address VaultKeep shows, after you click Sign in there, by the same rules as any other fill. On an `http` page others on the network can read it, and VaultKeep says so. An address such as `http://192.168.1.1` belongs to another device on each network, so a stranger's device can ask for the login saved for yours; VaultKeep warns you, and only you can tell. Chrome remembers the login until you quit Chrome: locking VaultKeep does not sign you out there.

A card belongs to no site, so nothing in the vault says which page may have it. That is why VaultKeep asks you each time, in its own window, and shows the address of the page there. Before you answer, the extension gets only the titles and the last four digits of your cards, and the page itself gets nothing. The number, name and expiry date go out after you click Fill card, the security code only if you ticked its box, and the PIN never. Cards are filled on `https` pages only, and not in a frame from another origin. A name in other letters than a to z is shown in its technical form, which starts with `xn--`, because some of them look the same. Read the address before you click: a page that looks like a shop can be anyone's, and what you fill there is theirs.

## Shortcuts

VaultKeep has four actions in the Shortcuts app of macOS: lock, generate a password, open the quick search and show an item. Any program running as you can start a shortcut, and Shortcuts passes on what an action returns. So no action returns or says a password, username or title, and Show an Item does not say whether it found one. VaultKeep gives nothing of the vault to Siri or Spotlight.

- A generated password goes to the clipboard, as everything you copy does, and is cleared the same way. Until then a later step of the shortcut can read it there, as any program can.
- The words you put in Show an Item are saved in your shortcut by Shortcuts, which may sync it to your other devices.
- No action unlocks the vault or asks before it runs. So another program can lock VaultKeep, and while it is unlocked, replace what is on the clipboard with a new password and, by making many, push older ones out of Generated Passwords, which keeps 50.

The switch "Allow actions in Shortcuts" in Settings, General, turns all four off, locking too.

## The network

Three things can make VaultKeep use the network, and none starts by itself:

- **Device sync,** once you turn it on, and joining a vault from another device. Both are experimental. They need the same version of VaultKeep on both devices. If the versions do not fit together, nothing is exchanged, and the device that shows the pairing code says so.
- **Password Check,** when you press its button to look for exposed passwords, or run `vaultkeep check --breaches`. Opening the page sends nothing, and there is no check on a timer or at unlock.
- **Change Password on Website,** when you choose it for a login.

Password Check asks the Pwned Passwords service of Have I Been Pwned, at `https://api.pwnedpasswords.com/range/`. For each different password it sends the first 5 of the 40 characters of its SHA-1 hash. The service answers with every hash it knows that begins that way, and VaultKeep compares them on your Mac. It sends no password, no whole hash, and no title, username or website.

What others can learn from a check:

- The service sees your IP address, that VaultKeep asks, and the 5 characters for each password. Very many passwords share the same 5 characters, but they narrow down a guess for someone who has other information about you.
- Someone watching your connection sees that you contact the service and roughly how many passwords you check. The connection is encrypted, and the answers are padded so that their size does not tell which one it is.

VaultKeep keeps no cookies or cache for these requests and does not follow redirects. The results are kept in memory until the vault locks or VaultKeep quits, and are not written to disk or to a log.

Change Password on Website asks the website of that login for two addresses: `/.well-known/change-password`, which [websites can offer for this](https://w3c.github.io/webappsec-change-password-url/), and one that cannot exist, to see whether its answers mean anything. It sends the name of the website, and nothing else of the saved address, no username and no cookies. The website sees your IP address and that VaultKeep asks. Only `https` is used, and a redirect is followed only between `example.com` and `www.example.com`. After at most 5 seconds your browser opens the page, or the saved website if none was found.

Open Instructions, in the two-factor part of Password Check, hands an address from a list that came with the app to your browser. VaultKeep itself sends nothing for it, and the list is not updated over the network.

## The preview build

The download is signed ad hoc and not notarized. Apple has not checked it, and the signature does not say who built it. The SHA-256 checksum shows that your download matches the file on the releases page, not that the file is safe. If you prefer, build from source.

## Reporting a vulnerability

Please do not describe a vulnerability in a public issue. Use "Report a vulnerability" on the [Security tab](https://github.com/d41sys/vaultkeep/security) of the repository. If that button is not there, open an issue that only asks for a private way to contact the maintainer, with no details.
