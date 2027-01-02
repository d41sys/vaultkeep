# VaultKeep

A local-first password manager. One person's logins live in one encrypted file per device, and no login is sent to a server.

## Language

### Vault

**Vault**:
The complete encrypted collection of one person's **Items**. Paired devices each hold a replica of the same Vault.
_Avoid_: Database, store, keychain

**Item**:
One thing saved in the **Vault**: a **Login**, a **Secure Note** or a **Card**. Used only where more than one kind is meant.
_Avoid_: Entry, record

**Login**:
One saved account: title, websites, username, password, one-time-code secret, notes and custom fields.
_Avoid_: Entry, record, credential (in user-facing text)

**Sign-in Provider**:
The service whose account signs the user in to a website in place of a password, such as Google. A **Login** without a password names it in the custom field "Signs in with", and is then shown as a reminder and never filled.
_Avoid_: SSO, social login, identity provider

**Secure Note**:
A text saved under a title, with custom fields.
_Avoid_: Document, memo

**Card**:
A payment card: the name on it, number, expiry, security code, PIN, notes and custom fields.
_Avoid_: Wallet, credit card (it may be a debit card)

**Archive**:
Where an **Item** goes that is no longer in use but worth keeping. It is not listed with the others, filled in or suggested.
_Avoid_: Hidden items, Recently Deleted

**Recently Deleted**:
Where a deleted **Item** stays whole for 30 days, and can be put back from. After that it is removed for good.
_Avoid_: Trash, bin

**Secret Field**:
A field of an **Item** whose value grants access: the password, the one-time-code secret, the number, security code and PIN of a **Card**, and every custom field marked secret.
_Avoid_: Sensitive field, hidden field

**Template**:
The names of the custom fields that a passport, a server or the like needs, and which of them are **Secret Fields**. It never holds a value. Some are built in; the user's own are in the settings of one device, outside the **Vault**, and do not sync. An **Item** made with one is an ordinary **Login** or **Secure Note**.
_Avoid_: Item type, category, form

**Kept Search**:
The words of a search under a name, to choose again. It holds no **Items**: what it finds is looked up each time. It is encrypted with the key of the **Vault** in the settings of one device, outside the **Vault**, and is not synced, exported or in a **Backup**.
_Avoid_: Saved search, smart folder, saved filter

**Master Password**:
The password that opens the **Vault**. Only the Mac or iPhone app, and the CLI in **Direct Mode**, ever ask for it.
_Avoid_: Passphrase, PIN

**Locked / Unlocked**:
Whether the running app currently holds the decrypted **Vault**. Closing a window does not lock.
_Avoid_: Signed in, open

**Generated Password**:
A password made for a web page and stored in the **Vault** before the page gets it, with the site and the date, or one copied from the generator's window or by an **Action**, without a site. It is not a **Login**. The newest 50 are kept, and they do not sync.
_Avoid_: Password history (that is the earlier passwords of one **Login**)

**Backup**:
An earlier encrypted copy of the **Vault** that the app keeps automatically, among others before a new version of it first changes the Vault. It opens with the **Master Password** in force when it was made.
_Avoid_: Snapshot, export

**Backup Folder**:
A folder the user picks, to which the app copies the **Vault** on its own, one file per day and device. Its copies are **Backups** outside the app's own folder.
_Avoid_: Sync folder, export folder

**Encrypted Copy**:
The **Vault** file, saved by the user to a place of their choice to keep or to move to another Mac. It holds everything, the **Generated Passwords** too, and opens with the **Master Password** in force when it was saved. Unlike a **Backup**, the app does not make it by itself and does not look after it.
_Avoid_: Export, encrypted export, backup file

**CSV Export**:
A plain-text file of all **Items**, the **Archive** included, for use in another program, which VaultKeep can also import. Anyone who opens it can read every **Secret Field** and **Secure Note**. It is not a **Backup**: it has no password history, no **Generated Passwords** and nothing of **Recently Deleted**.
_Avoid_: Backup file, encrypted export

**Password Check**:
The page that lists the **Logins** whose current password is an **Exposed**, **Reused** or **Weak Password**. Only looking for exposed ones uses the network, and only when the user asks for it.
_Avoid_: Audit, security report, health score, Watchtower

**Exposed Password**:
A password that Have I Been Pwned has seen in a data breach. It says nothing about whether the **Login** itself was broken into. A password that was not looked up is not checked, never "not exposed".
_Avoid_: Compromised, leaked, hacked, pwned

**Reused Password**:
A password that two or more **Logins** have, byte for byte.
_Avoid_: Duplicate (that is a second **Login** for one account)

**Weak Password**:
A password that the strength meter calls "Weak": easy to guess by its length and characters, or a common password, the username or the site's name with additions. Age does not make a password weak.
_Avoid_: Bad, insecure, old

### Access from other programs

**Browser Client**:
One browser session whose extension the user approved. It can only ask for **Logins** saved for the site it is on, ask the user to attach that site to a Login of their choice, learn the domain of a Login whose address that site only imitates, and, on an `https` page, see the title and last four digits of every **Card** in use and ask the user to fill one in.
_Avoid_: Extension key, association

**Terminal Session**:
The group of processes started from one terminal tab, window or pane, as the operating system reports it. A program started in a session of its own is a different Terminal Session.
_Avoid_: Shell, tty, CLI client

**Grant**:
The user's approval for one **Terminal Session** to read **Items**, and write **Logins**, through the running app. It ends on idle, on age, on lock, on revocation, when command-line access is turned off and when the app quits. Approval of a single command is not a Grant.
_Avoid_: Token, pairing, login session

**Action**:
One of the four things the Shortcuts app can have VaultKeep do: lock, generate a password, open the quick search, show an item. It passes nothing of the **Vault** on.
_Avoid_: Intent, command, shortcut (that is what the user makes with it)

### Command line

**App Mode**:
The CLI's normal way of working: it asks the running, **Unlocked** app and needs a **Grant**.
_Avoid_: Relay mode, connected mode

**Direct Mode**:
The CLI opens one **Vault**, **Backup** or **Encrypted Copy** file that the user names, with the **Master Password**, without the app. It never writes.
_Avoid_: Offline mode, headless mode

### Release

**Signed Build**:
The notarized app the project publishes. It has system AutoFill and Touch ID unlock, and keeps its **Vault** in a folder shared with its AutoFill extension.
_Avoid_: Official build, release build

**Source Build**:
An app a person builds with Command Line Tools. It has neither AutoFill nor Touch ID unlock, and keeps its **Vault** in Application Support, apart from a **Signed Build**'s.
_Avoid_: Development build, unsigned release

**Supported**:
A surface that v0.2.0 tests before release and accepts bug reports for.
_Avoid_: Stable, official

**Experimental**:
A surface whose code is in the repository and compiles, but that a release does not test end to end or promise to work.
_Avoid_: Beta, preview
