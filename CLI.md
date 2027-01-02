# vaultkeep command line reference

For VaultKeep 0.2 on macOS 15 or later. See the [README](README.md#command-line) to install it.

`vaultkeep` works in two ways:

- **Through the app.** It asks the running VaultKeep app, which must be unlocked with Command-line access turned on (Settings, Command Line). You approve each terminal session.
- **From a file.** With `--vault <file>`, it reads a vault, backup or encrypted copy file you name, with the master password. It needs no app and never writes. It does not switch to this by itself.

## Commands

| Command | What it does | Through the app | With `--vault` |
|---|---|---|---|
| `status` | Says whether the app is reachable and unlocked, and whether this session is approved | yes, no approval | no |
| `list [<text>]` | Lists logins, secure notes and cards | yes | yes |
| `get <item>` | Shows one login, secure note or card, or one field | yes | yes |
| `totp <login>` | Prints the current one-time code | yes | yes |
| `copy <item>` | Copies a field to the clipboard | yes | no |
| `run -- <command>` | Starts a command with values from the vault as environment variables | yes | yes |
| `inject` | Puts values from the vault into a file with placeholders | yes | yes |
| `check` | Lists logins with a weak or repeated password or an unprotected website, and cards that run out | yes | yes |
| `import-env <file>` | Moves the secrets of an `.env` file into a new login | yes | no |
| `add` | Saves a new login, secure note or card | yes | no |
| `edit <item>` | Changes a login, secure note or card | yes | no |
| `archive <item>...` | Puts items in the archive | yes | no |
| `unarchive <item>...` | Takes items out of the archive | yes | no |
| `delete <item>...` | Moves items to Recently Deleted | yes, asks every time | no |
| `git-credential <operation>` | Gives git the username and password of a website | yes | no |
| `docker-credential <operation>` | Gives Docker the username and password of a registry | yes | no |
| `aws-credential <login>` | Gives the AWS command line its access key | yes | no |
| `generate` | Prints a new password or passphrase | needs neither | needs neither |
| `lock` | Locks the vault | yes, no approval | no |

`vaultkeep --version` prints the version. `vaultkeep --help` and `vaultkeep help <command>` print help. `vaultkeep` without a command is wrong usage.

There is no command that removes an item for good, puts a deleted one back or unlocks the vault.

What is in Recently Deleted is never listed or found.

The command and the app of version 0.1 do not work with those of 0.2: the command says so and exits with 1. After an update, quit VaultKeep and open it again.

## Naming an item

`<login>` or `<item>` is the full title, ignoring case, or the identifier. Partial titles work only with `list`. If two logins share a title, add `--username <username>`, which ignores case and spaces around the name, or use the identifier. When more than one login matches, the command fails with code 14 and lists the matches, with identifiers, on standard error.

`run` and `inject` take secure notes only by their identifier, and a card by its title only for a field that just a card has.

With `get` and `copy`, a login goes before a secure note or card of the same title, so a script that reads a login keeps getting that login. Use `--kind note` or `--kind card` for the other one. `copy` and `get --field` always need `--kind` to take a secure note or card by its title: if the login a script means is gone, they fail with code 13 and do not take another secret. An identifier needs no `--kind`. Items in the archive are found only with `--archived`. `totp` and `edit` find only logins that are not in the archive; `edit` takes a secure note or card with `--kind`. `archive`, `unarchive` and `delete` put no kind before another.

## Output

Results go to standard output. Prompts, hints and errors go to standard error. No error message contains a secret.

In a terminal, control characters and text direction characters are shown as escapes, so a login cannot rewrite your screen. A pipe or a file gets the exact bytes.

## status

```sh
vaultkeep status
vaultkeep status --json
```

It needs no approval.

```text
Vault: unlocked
Terminal approved: no
```

The vault is `unlocked`, `locked`, `none` (no vault yet) or `unreachable` (VaultKeep cannot look into its folder, so it does not know). A damaged or missing vault file that has to be restored from a backup also shows as `locked`. Commands that need the vault then exit with 11 and say that the vault needs recovery: finish it in VaultKeep, or read a backup with `--vault`.

## lock

```sh
vaultkeep lock
```

It needs no approval, succeeds if the vault is already locked, and ends every approval. If changes in the app cannot be saved, it does not lock and exits with 1.

## list

```sh
vaultkeep list
vaultkeep list example
vaultkeep list "example ada"
vaultkeep list "tag:work -site:github"
vaultkeep list --url https://example.com
vaultkeep list --kind card
vaultkeep list --archived
vaultkeep list --search "Work, no code"
vaultkeep list --json
```

Prints one login per line: title, username and first website, separated by tabs. A secure note or card has a fourth value, `note` or `card`; a card has the last four digits of its number in place of a username. Secret fields are never printed. `<text>` can be several words, in quotes: each must be in the title, username, websites or tags, the text of a secure note, or the name on a card or its last digits, ignoring case and accents. It can also have the terms of the search in the app: `tag:work`, `site:github`, `user:ada`, `title:bank`, `kind:card`, `is:favorite`, `has:code` and `has:note`, a minus in front to leave out what a word or term finds, and words in double quotes that belong together. Write `--` before a text that starts with a minus: `vaultkeep list -- "-tag:old"`. `--url` lists the logins Chrome would offer on that address. No match prints nothing and succeeds.

| Option | Meaning |
|---|---|
| `--url <url>` | Only logins for this web address |
| `--kind <kind>` | Only `login`, `note` or `card` |
| `--archived` | The items in the archive, instead of those outside it |
| `--search <name>` | What a search kept in the app finds, ignoring the case of its name. Text and the other options narrow it. It looks in the archive if its words say `is:archived`. The approval window names it. If no kept search has the name, the command fails with code 13 and, once approved, lists the names on standard error. Not with `--vault`, because kept searches are in the app and not in the file |
| `--json` | Print JSON |

## get

```sh
vaultkeep get "Example"
vaultkeep get "Example" --reveal
vaultkeep get "Example" --field username
vaultkeep get "Example" --username ada@example.com --field password
vaultkeep get "My card" --kind card --field number
vaultkeep get "Wi-Fi" --kind note --field notes
```

Without `--reveal`, the password, the one-time code and its secret, the number, security code and PIN of a card, the text of a secure note and secret custom fields are shown as `(hidden)`. `--field` prints only the value, secret or not, followed by one newline. A field with several values, such as `urls`, prints one per line.

| Option | Meaning |
|---|---|
| `--username <username>` | Only the login with this username |
| `--kind <kind>` | Only a `login`, `note` or `card` |
| `--archived` | Look in the archive instead |
| `--field <field>` | Print one field. Not with `--json` |
| `--reveal` | Show secret fields and the current code |
| `--json` | Print JSON |

Field names: `title`, `username`, `password`, `urls`, `notes`, `tags`, `totp` (the current code), `totp-secret` and `custom:<name>`. The text of a secure note is `notes`. A card also has `holder` (the name on it), `number`, `expiry`, `code` (the security code) and `pin`. A field without a value fails with code 13, so a script does not continue with an empty password.

## totp

```sh
vaultkeep totp "Example"
```

Prints the code on standard output and the seconds it has left on standard error. Options: `--username`, `--json`. A login without a one-time-code secret, or with one that cannot be used, fails with code 13.

## copy

```sh
vaultkeep copy "Example"
vaultkeep copy "Example" --field username
vaultkeep copy "My card" --kind card
```

The app copies the field. Without `--field` that is the password of a login, the number of a card or the text of a secure note. The value does not pass through the command. It is cleared like a value copied in the app. Options: `--username`, `--kind`, `--archived`, `--field`.

## run

```sh
vaultkeep run --env API_KEY="My API" -- ./deploy.sh
vaultkeep run --env DB_USER:username="Database" --env DB_PASSWORD="Database" -- psql
vaultkeep run --env-file deploy.env -- ./deploy.sh
```

Starts the command after `--` with values from the vault as environment variables, so that no password has to be in a file. `NAME=<item>` is the password of a login. `NAME:<field>=<item>` is another field, with the names that `get --field` takes, such as `username`, `totp` or `custom:<name>`. A field with several values has one per line.

| Option | Meaning |
|---|---|
| `--env <NAME=item>` | Set this variable. Can be given more than once |
| `--env-file <file>` | Set the variables the file names, one `NAME=<item>` on each line. Empty lines and lines that start with `#` are skipped. Quotes are not taken off |
| `--hide` | Show `<hidden by VaultKeep>` in place of these values in what the command prints |

The file holds names of items and no secrets, so you can keep it with your project:

```
# deploy.env
API_KEY=My API
DB_USER:username=Database
```

All values are read before the command starts, and you approve them once. If one is missing, or a title fits more than one item, nothing is started and the exit code is the one `get` uses. Otherwise `vaultkeep` becomes the command: input, Ctrl-C and the exit code are those of the command. If it cannot be started, the code is 127 when it is not found and 126 for any other reason. With `--password-stdin` the command gets no input, because the password was read from there.

**What this does not protect.** The values are never in an argument, and your shell does not get them. The command does, everything it starts does, and other programs that run as you can read them while it runs. Without `--hide`, a secret that the command prints is shown.

**With `--hide`,** the output and the error output of the command go through `vaultkeep`, which looks for every value it gave, usernames too. This guards against a mistake, such as a debug line in a log, and not against a command that wants to show a secret:

- A value in another form is not found, such as Base64, in capitals, or with other line breaks. Values under 4 characters are not looked for; `vaultkeep` names their variables on standard error.
- The command does not see a terminal as its output. It may leave out colors, and some programs then print in larger pieces. For one that draws on the whole screen, do not use `--hide`.
- Text at the very end of the output that could be the start of a value is shown with what follows it.
- `vaultkeep` waits until everything that the command started has closed its output. Ctrl-C, other signals and the exit code pass through. In a terminal, `kill -INT` and `kill -QUIT` sent to `vaultkeep` alone do not reach the command, because those come from the keyboard, which reaches both; use `kill -TERM`. If the output cannot be written, for example on a full disk, `vaultkeep` says so and does not end with code 0.

## inject

```sh
vaultkeep inject -i app.yml.tpl -o app.yml
vaultkeep inject -i app.yml.tpl -o app.yml --force
vaultkeep inject < app.yml.tpl | kubectl apply -f -
```

Makes a file from one that has placeholders where its secrets belong. The one with the placeholders has no secrets, so you can keep it with your project:

```yaml
# app.yml.tpl
database:
  user: {{ vaultkeep:Database/username }}
  password: "{{ vaultkeep:Database }}"
github: {{ vaultkeep:GitHub/custom:Token }}
```

`{{ vaultkeep:<item> }}` is the password of a login. `{{ vaultkeep:<item>/<field> }}` is another field, with the names that `get --field` takes. The spaces beside the braces can be left out. Everything else stays byte for byte, also placeholders of other programs.

| Option | Meaning |
|---|---|
| `-i`, `--input <file>` | The file with the placeholders. Without it, standard input |
| `-o`, `--output <file>` | The file to write. Without it, standard output |
| `--force` | Replace the output file if there is one. Without it that is an error, with code 1 |

You approve all values at once. If one is missing, a title fits more than one item, or you do not approve, nothing is written and an old file stays as it was. The message names the placeholder and its line, and the exit code is the one `get` uses. A placeholder that is not complete is wrong usage (code 64).

Values are put in as they are: put quotes around a placeholder if the format needs them. A value with more than one line gives a warning.

The new file can be read only by you (`0600`), and holds the secrets in plain text. Keep it out of version control, and delete it when it is no longer needed. Where a program takes its secrets from environment variables, `run` leaves no file behind.

## import-env

```sh
vaultkeep import-env .env --dry-run
vaultkeep import-env .env --title "Shop, test" --output deploy.env
vaultkeep run --env-file deploy.env -- ./deploy.sh
```

Saves one new login with the title you give. Each variable becomes a secret custom field of it, with the name of the variable. Only the identifier of the login is printed, never a value. VaultKeep asks you first and shows the names.

| Option | Meaning |
|---|---|
| `--title <title>` | Required. If a login has this title already, the command exits with 15 and saves nothing |
| `--only <names>` | Take only these variables, with commas between them |
| `--output <file>`, `-o` | Also write a file for `run --env-file`, with the names of the fields and no secret |
| `--force` | Replace that file if there is one |
| `--dry-run` | Print the names that would be taken, and save nothing |

- It reads `NAME=value` with or without `export`, comments, and values in double, single or back quotes, which can have more than one line. In double quotes, `\n`, `\r`, `\t`, `\"`, `\\` and `\$` are escapes. Without quotes, a `#` starts a comment only after a space. If a name is set twice, the last value counts.
- A line in any other form stops the command with code 64. Only its number is shown, because it can be a secret.
- `${NAME}` inside a value is saved as it stands. Some programs put another variable there; `vaultkeep run` does not, and the command names the variables that have one.
- Variables without a value, and those you leave out with `--only`, are comments in the new file. `run` does not set them, so give them to your program another way.
- The `.env` file is not changed. It still holds the secrets until you delete it. Copies of it, for example in backups or version control, are not found.

## check

```sh
vaultkeep check
vaultkeep check --breaches
vaultkeep check --only weak,reused --json
```

Finds what [Password Check](README.md#check-your-passwords) in the app finds, by the same rules, and cards that run out. Each finding is one line, with its group, the title, the username and the reason set apart by tabs. A card has the last four digits of its number in place of a username:

| Group | Found |
|---|---|
| `breached` | The password is in a known data breach. Only with `--breaches` |
| `reused` | Logins with the same password. They have the same number: `reused 1`, `reused 2` |
| `weak` | The password is common, like the username or the name of the site, or too easy to guess |
| `websites` | The address is saved with `http`, so the connection is not protected |
| `codes` | The site takes one-time codes, and the login has none |
| `cards` | The card ran out, or does so this month or in the next two. Cards in the archive are left out |

It never prints a password or how long one is. How many logins were checked is on standard error.

It exits with 0 if nothing was found and with 17 if something was, so a script can act on it. Any other code means that the check did not take place.

| Option | |
|---|---|
| `--only <groups>` | Only these groups, with commas between them. The exit code is for them alone |
| `--breaches` | Also look for passwords in data breaches. This needs the Internet: for each different password, `api.pwnedpasswords.com` gets the first 5 of the 40 characters of its SHA-1 hash, never a password. If one question fails, the command exits with 1 and prints no findings |
| `--json` | Print JSON |

Logins for which you chose I Have It Elsewhere in the app are not in `codes`. With `--vault` they are, because that choice is not in the file.

## add

```sh
vaultkeep add --title "Example" --username ada@example.com --url https://example.com --generate
printf '%s\n' "$NEW_PASSWORD" | vaultkeep add --title "Other" --password-stdin
pbpaste | vaultkeep add --kind note --title "Router" --notes-stdin
vaultkeep add --kind card --title "Blue card" --name-on-card "ADA LOVELACE" --expiry 08/2027
```

Prints only the identifier of the new item. No option takes a secret as an argument. Without `--password-stdin` or `--generate`, it asks for the password twice without showing it. Where there is no terminal to ask on, such as in a scheduled job, it exits with 64, so give one of the two options.

| Option | Meaning |
|---|---|
| `--title <title>` | Required |
| `--kind <kind>` | `login`, `note` or `card`. Without it, a login |
| `--username <username>` | |
| `--url <url>` | A website. Can be repeated |
| `--tag <tag>` | Can be repeated |
| `--password-stdin` | Read the password from standard input. At a terminal it is asked for twice |
| `--generate` | Make a password. Takes the options of `generate` |
| `--totp-stdin` | Read a one-time-code secret or `otpauth://` link from standard input |
| `--notes-stdin` | Read notes from standard input, up to 1 MiB |
| `--name-on-card <name>` | Of a card |
| `--expiry <date>` | Of a card, as `08/2027` or `08/27` |
| `--card-stdin` | Read the secret values of a card from standard input |
| `--allow-duplicate` | Save it even if it is already saved |

**A secure note** takes its text from `--notes-stdin`, which it needs. Lines and characters stay exactly as they are, except for one newline at the end.

**A card** has its number, security code and PIN asked for without showing them; press Return to leave one out. A script gives them with `--card-stdin` as JSON, of which one value is enough:

```json
{"number": "4111 1111 1111 1111", "code": "123", "pin": "0000"}
```

If the number does not look like one of a card, the command says so and saves it as it is. A secure note or card takes none of the options for a username, website, password or one-time code.

Only one of `--password-stdin`, `--totp-stdin`, `--notes-stdin`, `--card-stdin`, `--stdin` and `--fields-stdin` can be used at a time. One newline at the end of standard input is removed. Empty input is wrong usage and nothing changes. An item that is already saved fails with code 15 and lists the existing ones on standard error.

When VaultKeep asks you to approve `add` or `edit`, the prompt names every website and custom field you give, and no values. If there are too many to show, the command exits with 64 and nothing changes. Set them in the app instead.

## edit

```sh
vaultkeep edit "Example" --new-username ada@example.org
vaultkeep edit "Example" --generate
printf '%s\n' "$NOTES" | vaultkeep edit "Example" --notes-stdin
vaultkeep edit "Blue card" --kind card --expiry 08/2031 --card-prompt
```

Changes only the fields you give and prints the identifier. A replaced password stays in the login's history. Earlier texts of a secure note and values of a card are only in backups. Without `--kind`, only a login is found, so a script never changes a secure note or card that has the title of a login that is gone. An edit whose values are already saved succeeds and says that nothing changed. `edit` without any change option is wrong usage (code 64).

| Option | Meaning |
|---|---|
| `--username <username>` | Only the login with this username |
| `--kind <kind>` | `login`, `note` or `card`. Without it, a login |
| `--new-title <title>` | A title cannot be cleared |
| `--new-username <username>` | An empty value clears it |
| `--url <url>` | Replaces all websites. Can be repeated. One empty value clears them |
| `--tag <tag>` | Replaces all tags. Can be repeated. One empty value clears them |
| `--password-prompt` | Ask for a new password, twice. Needs a terminal, else code 64 |
| `--password-stdin` | Read the password from standard input |
| `--generate` | Make a password. Takes the options of `generate` |
| `--totp-stdin` | Set the one-time-code secret from standard input. It replaces the saved one, which is not kept |
| `--notes-stdin` | Set the notes from standard input |
| `--name-on-card <name>`, `--expiry <date>`, `--card-stdin` | Of a card, as for `add`. An empty value clears it |
| `--card-prompt` | Ask for the number, security code and PIN of a card. Return alone leaves one as it is |
| `--clear-notes` | Remove the notes, except the text of a secure note |
| `--clear-totp` | Remove the one-time-code secret |
| `--field <name>`, `--stdin`, `--visible`, `--fields-stdin` | Set custom fields. See [Custom fields](#custom-fields) |
| `--remove-field <name>` | Remove a custom field. Can be repeated |

### Custom fields

```sh
printf '%s' "$KEY" | vaultkeep edit "Stripe" --field "Secret key" --stdin
vaultkeep add --title "Stripe" --generate --field Account --visible
vaultkeep edit "Stripe" --remove-field "Old key"
vaultkeep get "Old Stripe" --reveal --json | jq .custom | vaultkeep edit "Stripe" --fields-stdin
```

`add` and `edit` set a custom field of a login, secure note or card with `--field <name>`. The value is never an argument, which other programs could read. You type it, and it is not shown, or you give it on standard input with `--stdin`.

- A field of that name gets the new value and keeps its place. Otherwise a new one is put at the end. The other fields do not change. The old value is not kept, except in backups.
- A new field is secret unless you add `--visible`. One that is there stays what it is.
- Names must fit exactly. Two fields of one name cannot be told apart: the command fails with code 14. Removing one that is not there fails with code 13. In both cases nothing is changed.
- `--field password` and the names of the other built-in fields are refused. For a custom field with such a name, write `custom:password`.
- `--fields-stdin` sets several at once: a JSON array of objects with `name`, `value` and, if you like, `secret`.

## archive, unarchive, delete

```sh
vaultkeep archive "Old mail"
vaultkeep unarchive "Old mail"
vaultkeep delete "Old router" "Old card"
vaultkeep delete "Old router" --username admin
```

`archive` puts items in the archive, where they are not listed with the others, filled in or suggested. `unarchive` takes them out. `delete` moves items to Recently Deleted, in the archive or not. They stay there for 30 days, and you put them back in the app.

Each takes one or more logins, secure notes or cards, and prints their identifiers. If one name matches nothing (code 13) or more than one item (code 14), nothing is changed. A login and a secure note of the same title are more than one: use `--kind` or the identifier. An item that already is where you want it succeeds and says that nothing changed.

VaultKeep asks before **every** `delete`, also in a terminal you have approved, and the prompt names each item. That approval is for this one command and lets nothing else in. If there are too many items to show, the command exits with 64 and nothing changes: name fewer at a time.

| Option | Meaning |
|---|---|
| `--username <username>` | Only the login with this username. For one item |
| `--kind <kind>` | Only `login`, `note` or `card` |
| `--json` | Print JSON |

## generate

```sh
vaultkeep generate
vaultkeep generate --length 32 --no-symbols
vaultkeep generate --words 5
```

| Option | Meaning |
|---|---|
| `--length <n>` | 8 to 128. Default 20 |
| `--no-symbols` | No symbols |
| `--no-ambiguous` | Leave out characters that are easy to misread: `I l 1 \| O 0 o` |
| `--words <n>` | A passphrase of 3 to 20 words. Not with the other options |

## Read a file without the app

```sh
vaultkeep list --vault ~/Library/Application\ Support/VaultKeep/vault.vaultkeep
printf '%s\n' "$MASTER_PASSWORD" | vaultkeep get "Example" --field username --vault backup.vaultkeep --password-stdin
```

`list`, `get`, `totp`, `run`, `inject` and `check` take `--vault <file>`. The master password is asked for on the terminal, or read from standard input with `--password-stdin`. It is never taken from an argument or the environment, and never sent to the app. The file and its folder are not changed. The file can be the vault, a backup or an encrypted copy saved with File, Save an Encrypted Copy. Use this over SSH, or to read a backup when the app cannot open the vault. Backups are in `~/Library/Application Support/VaultKeep/Backups` (a signed build keeps them in `~/Library/Group Containers/<team identifier>.dev.vaultkeep/Vault/Backups`).

## JSON

`status`, `list`, `get`, `totp` and `check` take `--json`. Since 0.1, keys may be added but are not renamed or removed.

| Command | Keys |
|---|---|
| `status` | `vault` (`unlocked`, `locked` or `none`), `grant` (true or false) |
| `list` | `logins`, `notes` and `cards`: arrays of `id`, `kind`, `archived` (true or false), `title`, `username`, `urls`, `tags`. A card whose number is known also has `last-digits` |
| `get` | `id`, `kind`, `archived`, `title`, `username`, `urls`, `tags`, `notes`, `custom` (array of `name`, `secret`, `value`), `hidden` (names of what was left out). A card also has `holder` and `expiry`. With `--reveal`, a login also has `password`, `totp-secret`, `totp`, and a card `number`, `code`, `pin` |
| `totp` | `id`, `code`, `remaining` (seconds) |
| `check` | `checked` (how many logins have a password), `breached` (`login`, `times`), `reused` (arrays of logins), `weak` (`login`, `reason`: `common-password`, `own-name` or `simple`), `websites` (`login`, `address`), `codes` (`login`, `site`), `cards` (`login`, `reason`: `ran-out` or `soon`, `expiry` as in `2027-08`). A login has the keys it has in `list`. A group that was not looked for is left out |

Secret values are left out unless you use `--reveal`. A secret custom field that has a value then has no `value` key, and a secure note has no `notes` key. With `--reveal`, `password`, `totp-secret` and `totp` are always there, and are empty strings if the login has none. The keys of a card are too.

```sh
vaultkeep list --json | jq -r '.logins[].title'
```

`archive`, `unarchive` and `delete` print an array with one object for each item: `id` and `changed`, which is false if the item was there already.

## git-credential

Git asks this command for the password or access token of a website, so that no token has to be in a file. Set it for one host, here GitHub:

```sh
git config --global --add credential.https://github.com.helper ""
git config --global --add credential.https://github.com.helper "$(command -v vaultkeep) git-credential"
```

The first line switches off the helpers git would ask before, such as the macOS keychain, for that host only. Without it, the keychain answers first if it has a password, and git also saves there what VaultKeep gives. To undo both lines, run `git config --global --unset-all credential.https://github.com.helper`. If the path of `vaultkeep` has a space in it, write `!` in front of the path and put the path in quotes.

The login must fit the website by the rules for filling in Chrome, and only `https` is answered. A custom field named `token` goes before the password. If two logins fit, none is given and their usernames are on standard error: put the one you want in the address, as in `https://ada@github.com/ada/app.git`. Then only a login with exactly that username fits.

If no login fits, the vault is locked or you refuse, git asks you as usual. Git also tells its helpers to store or erase a password; this command does nothing then, so git never changes the vault. Like `run`, it hands the secret to another program: git, and whatever git passes it on to.

## docker-credential

Docker asks a helper program for the login of a registry, so that no password has to be in its settings file. It finds the helper by its name, so make a link with that name in a folder of your `PATH`:

```sh
ln -s "$(command -v vaultkeep)" /usr/local/bin/docker-credential-vaultkeep
```

Then name the helper for each registry in `~/.docker/config.json`. Keep what else is in that file:

```json
{
  "credHelpers": {
    "ghcr.io": "vaultkeep",
    "https://index.docker.io/v1/": "vaultkeep"
  }
}
```

If you signed in before, run `docker logout <registry>` first: that removes the password Docker kept.

The login must fit the registry by the rules for filling in Chrome, and only `https` is answered. For Docker Hub, whose address is `https://index.docker.io/v1/`, a login saved for `hub.docker.com`, `login.docker.com` or `docker.com` fits too. A custom field named `token` goes before the password. If no login fits, or more than one, Docker is told that there is none, and the reason is on standard error. If the vault is locked or you refuse, the command ends with the code below.

`docker login` and `docker logout` cannot change the vault: both say so and end with an error. Like `run`, this command hands the secret to another program.

## aws-credential

The AWS command line can ask a program for the access key, so that none has to be in `~/.aws/credentials`. Save the key as a login: its identifier as the username and the secret as the password. Or add both to the login you sign in to the console with, as custom fields named `access key id` and `secret access key`. Names such as `AWS_ACCESS_KEY_ID` work too. Then put this in `~/.aws/config`:

```ini
[profile work]
credential_process = vaultkeep aws-credential "AWS Work"
```

Remove the key of that profile from `~/.aws/credentials`, because that file goes first. If AWS does not find `vaultkeep`, write its whole path, in double quotes if there is a space in it.

AWS asks for each command, and your approval of the terminal holds for them as for other commands. On a terminal nothing is printed, so that the secret cannot be read there. If a part of the key is missing, the command names it and ends with code 13. Keys that change with each sign-in, and a code from your phone, are not supported. Like `run`, this command hands the secret to another program.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done |
| 1 | Failed: not saved, output or clipboard could not be written, the request or answer is too large, the file is missing or unreadable, or the app and the command are different versions |
| 10 | VaultKeep is not running, or command-line access is off |
| 11 | The vault is locked or needs recovery, there is no vault yet, or its folder cannot be reached |
| 12 | Refused, the approval timed out, another approval is open, or prompts are paused |
| 13 | No such item, field or kept search, or a one-time-code secret that cannot be used |
| 14 | The name matches more than one item or field |
| 15 | The login already exists |
| 16 | Wrong master password, or a damaged or unsupported file (`--vault`) |
| 17 | `check` found something |
| 126, 127 | The command of `run` could not be started, or was not found. Any other code after the command has started is its own |
| 64 | Wrong usage, including a one-time-code secret that cannot be used as input, a login left without title, username and password, or too many websites, items or custom fields to show |

If `add`, `edit`, `archive`, `unarchive` or `delete` cannot save to disk, the change stays in the app and the command exits with 1. See the app.

## Approvals

The first command that needs the vault makes VaultKeep show a prompt. It names the terminal app, the program that ran `vaultkeep` and what the app will do. Click Allow, then confirm with Touch ID or your Mac password. While it waits, the command says so on standard error.

- An approval belongs to one **terminal session**, usually one tab, window or pane. Everything started there shares it, including scripts, pipes and background jobs.
- It ends after 10 minutes without use, after 12 hours in any case, when the vault locks, when VaultKeep quits, when you turn command-line access off, or when you revoke it in Settings.
- Commands do not count as use of the app. The vault still locks on its own timer (5 minutes by default), and locking ends every approval. Approving a prompt does restart that timer.
- A locked vault fails at once with code 11. The command never unlocks it.
- An unanswered prompt closes after 60 seconds. Ctrl-C closes it.
- After you refuse, or a prompt times out, or you cancel the confirmation, no new prompt opens for 60 seconds, for any terminal. The same happens if two prompts within a minute are given up by the command that asked. Approved terminals keep working. You can end the pause in Settings.
- Only one prompt is open at a time.
- `delete` asks every time. See [archive, unarchive, delete](#archive-unarchive-delete).

### Coding agents and other programs that start new sessions

Many coding agents, and some tools, run each command in a new session. Such a command is **not** covered by your terminal's approval: VaultKeep asks for every command, and each approval then lasts for that program's own session. An agent that runs one command per session therefore needs you at the Mac each time. A program started from the Dock or Finder without a terminal is approved for one command only.

## Shell completion

Print a completion script with `--generate-completion-script`.

zsh:

```sh
mkdir -p ~/.zsh/completions
vaultkeep --generate-completion-script zsh > ~/.zsh/completions/_vaultkeep
```

In `~/.zshrc`, before `compinit`, add `fpath=(~/.zsh/completions $fpath)`, followed by `autoload -U compinit && compinit` if it is not there.

bash:

```sh
vaultkeep --generate-completion-script bash > ~/.vaultkeep-completion.bash
echo 'source ~/.vaultkeep-completion.bash' >> ~/.bash_profile
```

fish:

```sh
mkdir -p ~/.config/fish/completions
vaultkeep --generate-completion-script fish > ~/.config/fish/completions/vaultkeep.fish
```
