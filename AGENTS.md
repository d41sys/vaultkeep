# VaultKeep Agent Notes

- **Design system:** `design/DESIGN-SYSTEM.md`. Use tokens from `Sources/VaultKeepUI/DesignSystem/`; never hard-code raw colors, corner radii, or animation durations in views.
- **Tests:** Run Swift tests with `sh scripts/test.sh` (works with Command Line Tools without Xcode) and Chrome extension tests with `cd Extensions/Chrome && node --test tests/*.test.js`.
- **Dev bundle:** Build and launch the macOS dev bundle with `sh scripts/dev-bundle.sh <path>/VaultKeep.app`.
- **Trial run:** `sh scripts/trial.sh [number of logins]` opens a debug build with an invented vault and touches nothing of the user's, but takes the screen: see “Not on a Mac in use”.
- **Chrome for real:** `sh scripts/try-chrome.sh` goes through connect, fill, save and generate in Chrome for Testing with the trial app and prints `PASS` or `FAIL` for every step. Run it after a change to the extension, the browser host or the app's browser windows.
- **Killed while saving:** `sh scripts/try-kill.sh [times]` ends a program with `kill -9` while it saves, 200 times by default, and checks that the vault opens with everything that was reported as saved. Run it after a change to how the vault or its backups are written.
- **The command for real:** `sh scripts/try-cli.sh` goes through every `vaultkeep` command in a terminal, with the trial app and with `--vault`, and checks output and exit codes the same way. Run it after a change to the command, its service in the app or the Command Line settings.
- **The vault for real:** `sh scripts/try-vault.sh` sorts, exports, sets up one-time codes, saves and checks backups and starts from a file in the trial app, and checks what is on screen and in the files the same way. Run it after a change to one of these.
- **Not on a Mac in use:** `trial.sh`, `try-chrome.sh`, `try-cli.sh` and `try-vault.sh` open windows that take the screen and the keyboard, and what the user types ends up in them. Do not run them on the user's Mac unless asked to. Run the three `try-` scripts on GitHub: push the commit to a branch named `try/<anything>`, which starts the Trials workflow and not CI, and delete the branch afterwards. The pictures are among the run's artifacts. To look at another screen, add a temporary script there that uses `scripts/trial/`.

## Agent skills

The issue tracker, triage labels, specs and decision records are the maintainer's local working notes and are not part of this repository. Domain terms are in `GLOSSARY.md`.
