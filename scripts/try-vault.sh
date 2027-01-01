#!/bin/sh
# Tries what a user does with the vault in the app, and prints PASS or FAIL for every step: sorting, exporting, one-time
# codes from an image and from a link, screenshots that leave the app out, encrypted copies, the backup folder, checking a
# backup, and starting from a file.
# Takes about a minute after the build. The app's windows come to the front while it runs.
#
#   sh scripts/try-vault.sh                  exit code 1 if a step failed
#   PICTURES=1 sh scripts/try-vault.sh       also takes pictures, light and dark, in .build/trial-vault/pictures
#
# Only one run at a time in a checkout. Stopping it (Ctrl-C, kill) ends the app and removes the vault.
#
# Real: the debug app with an invented vault (see scripts/trial.sh), and the files it writes. It touches nothing of yours,
# not even the clipboard. It takes pictures of the main screen, which are deleted at the end.
# Not real: the clipboard, the panels to open and save files, and the system's "Touch ID or password" dialog, which nobody
# could answer. The app is in pictures outside the step about screenshots.
#
# Needs Node 22 or later.
set -eu

cd "$(dirname "$0")/.."
TRIAL="$(pwd)/.build/trial-vault"
# Also the app of an earlier run, opened by hand. Two runs at the same time are told apart by a lock in trial.mjs.
RUNNING=$(ps -axo command=)
case $RUNNING in *"$TRIAL/"*) echo "this trial is running already" >&2; exit 1 ;; esac
command -v node > /dev/null || { echo "Node 22 or later is needed" >&2; exit 2; }

# In place of this shell, so that whoever stops this command stops the script that has to end the app.
exec node scripts/trial/try-vault.mjs
