# VaultKeep feature list

Researched December 2026 against 1Password, Bitwarden, Dashlane, Proton Pass, NordPass, Keeper, Enpass,
Strongbox, KeePassium, KeePassXC, Secrets and Apple Passwords, plus the iOS/macOS 26 platform APIs.

Priority: **P0** first release · **P1** next · **P2** later · **Skip** does not fit a local single-user app.
★ = goes beyond Strongbox. "Unverified" = taken from secondary sources, check before relying on it.

## What sets VaultKeep apart

1. ★ Device-to-device sync over Bluetooth / peer-to-peer Wi-Fi (no router, server or cloud).
2. ★ Paste or scan to add, with a chat interface; parsing stays on device.
3. ★ Credential Exchange import from Apple Passwords and other managers.
4. Free and open source, with the core of Strongbox Pro: Chrome AutoFill, Face ID, local sync.

## 1. Vault and security

| Feature | Seen in | Priority |
|---|---|---|
| Per-record AES-GCM, Argon2id master key | all | P0 |
| Face ID / Touch ID: vault key in a biometry-bound Keychain item, invalidated when enrollment changes | Strongbox, Apple | P0 |
| Auto-lock (timer, sleep, background), blurred app-switcher preview, clipboard auto-clear | all | P0 |
| Encrypted versioned automatic backups | Strongbox | P0 |
| Recently Deleted: put a deleted item back within 30 days | 1Password, Bitwarden, Apple | P1 |
| Archive for items no longer in use | 1Password | P1 |
| Daily encrypted copy to a folder the user picks (Mac) | Strongbox | P1 |
| Wipe the app after N failed passcodes | KeePassium | P1 |
| Screenshot / screen-capture blocking | KeePassXC | P1 |
| Apple Watch unlock on Mac | Strongbox, Secrets | P1 |
| Key file or YubiKey as second factor | Strongbox, KeePassium, Enpass | P2 |
| ★ Unlock with a passkey (WebAuthn PRF), Apple OS support unverified | Bitwarden (web) | P2 |
| Duress PIN: decoy vault, fake error or wipe | Strongbox | P2 |
| Travel Mode: hide all but "safe" items | 1Password | P2 |

## 2. Item types

| Feature | Seen in | Priority |
|---|---|---|
| Login with several URLs, custom fields, tags, favorites | all | P0 |
| Password history, including values that lost a sync conflict | Apple 26, NordPass, KeePass | P0 |
| TOTP codes (otpauth URIs, Steam) | Strongbox, Apple, Proton | P0 |
| Set up a code from a window on the screen, an image of its QR code, or an `otpauth` link clicked in a browser | Apple, 1Password | P1 |
| Passkeys: create, store, sign in | all modern | P1 |
| Secure notes (plain text) and cards | Dashlane, Secrets, Strongbox | P1 |
| A password or other secret in large, numbered characters | 1Password | P1 |
| Headings, lists, links and code in notes, from a small part of Markdown | 1Password, Dashlane, Secrets, Strongbox | P2 |
| Identities, bank accounts | Dashlane, Secrets, Strongbox | P2 |
| Ready-made fields for passports, bank accounts, licences, servers and databases, and own templates | 1Password, Dashlane | P2 |
| Wi-Fi item shown as a QR code | Dashlane, Apple | P1 |
| Expiry dates, reminder at unlock | KeePassXC | P1 |
| File attachments | most paid tiers | P2 |
| SSH keys | Strongbox, KeePassXC, 1Password, Bitwarden | P2 |
| Self-destructing / expiring items | Keeper | P2 |

## 3. AutoFill (iOS and macOS credential provider)

| Feature | Seen in | Priority |
|---|---|---|
| QuickType suggestions via `ASCredentialIdentityStore` | all | P0 |
| One-time code fill (`ProvidesOneTimeCodes`) | Apple, 1Password | P0 |
| Save prompt and rule-based generation inside AutoFill (`ASSavePasswordRequest`, `ASGeneratePasswordsRequest`) | KeePassium Premium, 1Password | P0 |
| Learn the URL when the user picks an entry | KeePassium | P0 |
| AutoFill unlocks with biometry only, never runs Argon2 (extension memory limit about 80 MB, unverified figure) | KeePassium, Strongbox issues | P0 |
| ★ Insert any field into any text field (`ProvidesTextToInsert`, iOS 18+) | few | P1 |
| Passkey fill and creation, automatic passkey upgrade (`SupportsConditionalPasskeyRegistration`) | Apple, 1Password | P1 |
| ★ Hide credentials that sites report as unused (`reportUnusedPasswordCredential` and related) | few | P1 |
| Auto-Type into any Mac app (Accessibility) | KeePassium, KeePassXC | P2 |

## 4. Browser

| Feature | Seen in | Priority |
|---|---|---|
| Chrome extension through a native messaging host connected to the Mac app | KeePassXC, Strongbox | P0 |
| Cards filled on payment pages in Chrome, after a question in the app each time | 1Password, Bitwarden | P1 |
| Keyboard shortcut in Chrome: fill the only login, else open the popup (Chrome 127 or later) | 1Password, Bitwarden | P1 |
| Right-click menu in Chrome: fill one field, also one that was not recognized | Bitwarden | P1 |
| Safari through system AutoFill | Apple, 1Password | P0 |
| Fill only on the saved domain or its subdomains (phishing protection) | 1Password, Dashlane | P0 |
| Look-alike domain warning | 1Password, Dashlane | P1 |
| Brave, Arc, Edge, Vivaldi (same Chromium extension); Firefox | KeePassXC | P1 |
| Per-site fill fixes shipped without an app release | Bitwarden Fill Assist | P2 |

## 5. Sync, import, export

| Feature | Seen in | Priority |
|---|---|---|
| ★ Multipeer Connectivity sync (Bluetooth + peer-to-peer Wi-Fi), QR pairing, per-field merge | Strongbox/Enpass do LAN-only Wi-Fi sync | P0 |
| Credential Exchange import (`ASCredentialImportManager`, iOS/macOS 26) | Apple, Bitwarden, Dashlane | P0 |
| Credential Exchange export | Apple, Bitwarden, Dashlane | P1 |
| CSV and 1Password `.1pux` and `.1pif` import, with secure notes, cards and the archive; the CSV files of Chrome, Apple Passwords, Safari, Firefox and LastPass without assigning columns | all | P0 |
| Bitwarden `.json` import, with secure notes, cards, identities and folders | all | P0 |
| Dashlane `.zip` import, with secure notes, cards, bank accounts, IDs and personal info | all | P0 |
| Encrypted copy of the vault, and starting a new Mac from it | KeePassXC, Strongbox | P0 |
| KeePass `.kdbx` import: KDBX 3.1, 4.0 and 4.1 with a password, a key file or both | all | P0 |
| KDBX 4 export, encrypted with a password of its own | all | P1 |
| Mac relays to NAS / SFTP / encrypted iCloud backup | Strongbox | P2 |
| Optional CloudKit sync | Strongbox Sync, Secrets | P2 |

## 6. Security reports

| Feature | Seen in | Priority |
|---|---|---|
| Weak and reused passwords (on device) | all | P1 |
| Breached-password check with HIBP k-anonymity range API (free, no key), only when asked for | Strongbox, KeePassXC, Apple | P1 |
| Open a website's own page to change the password (`/.well-known/change-password`), asked for by a click | Apple | P1 |
| "2FA available but not enabled" | Strongbox, Proton | P1 |
| ★ One-tap password change with on-device AI (Apple iOS 27, announced, shipping status unverified) | Apple | P2 |
| Email breach monitoring (needs paid API and a server) | Dashlane, Proton, NordPass | Skip |

## 7. Input and AI

| Feature | Seen in | Priority |
|---|---|---|
| ★ Paste chat box: rule parser plus on-device Foundation Models (`@Generable`) fallback | none | P0 |
| ★ Duplicate detection on save ("update the existing login?") | partial in most | P0 |
| ★ On-device only: never Private Cloud Compute or third-party models for secrets | none | P0 |
| ★ Chat commands ("show my GitHub login", "which accounts share this password") | none | P1 |
| ★ Scan a screenshot or camera image of a credential sheet or 2FA QR (VisionKit / Vision) | KeePassium (QR only) | P1 |

## 8. Power user and system integration

| Feature | Seen in | Priority |
|---|---|---|
| Mac menu-bar quick search | Apple, 1Password | P0 |
| Actions in the Shortcuts app: lock, generate a password, open the quick search, show an item. None gives out anything from the vault | few | P1 |
| Siri and Spotlight, without items from the vault in them | few | P1 |
| Control Center controls (generate password, open vault) | none | P1 |
| Apple Watch: TOTP and logins | Strongbox, Keeper, Secrets | P2 |
| SSH agent with per-use approval and Git signing | Strongbox, KeePassXC, 1Password, Bitwarden | P2 |
| CLI: read and copy logins, secure notes and cards; TOTP, generate, add and edit logins | KeePassXC, 1Password, Bitwarden | P0 |
| CLI: run a command with secrets from the vault as environment variables | 1Password | P2 |
| CLI: fill secrets into a settings file with placeholders | 1Password | P2 |
| CLI: hiding secrets in output | 1Password | P2 |
| Find plaintext passwords, `.env` files and SSH keys on disk | 1Password | P1 |
| AI-agent sign-in without exposing secrets | 1Password, Bitwarden (alpha) | Skip for now |

## 9. Sharing

Family vaults, share links, Send, emergency access, email aliases, VPN and business administration need a server
or other people: **Skip**. One exception: AirDrop / QR handoff of a single item to a nearby paired device (**P2**).

## P0 release scope

v0.2.0 supports the Mac app, the Chrome extension, CSV, 1Password and KeePass import, and the `vaultkeep` CLI on macOS 15 and later. The iPhone app,
system AutoFill, device sync and Credential Exchange import are in the repository as experimental.

To move to a new Mac, save an encrypted copy on the old one and start from it on the new one: see
[Move to a new Mac](README.md#move-to-a-new-mac).

Vault + Face ID + backups · logins with history and TOTP · iOS and Mac AutoFill with one-time codes and save
prompt · Chrome extension · Multipeer sync · paste chat box with duplicate check · Credential Exchange import ·
Mac menu-bar search.
