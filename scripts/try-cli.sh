#!/bin/sh
# Tries the vaultkeep command in a terminal, with the app and without it, and prints PASS or FAIL for every step: turning
# access on, approving and refusing a terminal, every command, every exit code, and reading a vault file with --vault.
# Takes about a minute and a half after the build, one minute of it waiting for a prompt to close by itself. The app's
# windows come to the front while it runs.
#
#   sh scripts/try-cli.sh                  exit code 1 if a step failed
#   PICTURES=1 sh scripts/try-cli.sh       also takes pictures, light and dark, in .build/trial-cli/pictures
#
# Only one run at a time in a checkout. Stopping it (Ctrl-C, kill) ends the app and removes the vault.
#
# Real: the debug app with an invented vault (see scripts/trial.sh), the command, its socket, and a shell in a terminal
# session of its own. It touches nothing of yours, not even the clipboard.
# Not real: the terminal's window, the clipboard, and the system's "Touch ID or password" dialog, which nobody could
# answer.
#
# Needs Node 22 or later.
set -eu

cd "$(dirname "$0")/.."
TRIAL="$(pwd)/.build/trial-cli"
# Also the app of an earlier run, opened by hand. Two runs at the same time are told apart by a lock in trial.mjs.
RUNNING=$(ps -axo command=)
case $RUNNING in *"$TRIAL/"*) echo "this trial is running already" >&2; exit 1 ;; esac
command -v node > /dev/null || { echo "Node 22 or later is needed" >&2; exit 2; }

# In place of this shell, so that whoever stops this command stops the script that has to end the app.
exec node scripts/trial/try-cli.mjs
