#!/bin/sh
# Ends a program with `kill -9` while it saves, at a random moment, 200 times over, and opens the vault again after every
# time. Prints PASS if it always held every change that was reported as saved: logins that were added, edited with their
# password history or deleted, generated passwords, and the master password. Takes about two minutes after the build.
#
#   sh scripts/try-kill.sh [times]      default: 200; exit code 1 if anything was lost
#
# Real: the files, the backups, SIGKILL, and saving and unlocking as the app does them. Not real: the app's windows.
# It touches nothing of yours: the invented vault is in .build/trial-kill/VaultKeep. It is deleted at the end, but stays
# to be looked at if something was lost, or if this was stopped, until the next run.
set -eu

cd "$(dirname "$0")/.."
VAULTKEEP_TRIAL_DIRECTORY="$(pwd)/.build/trial-kill"
export VAULTKEEP_TRIAL_DIRECTORY
swift build --product KillTrial
mkdir -p "$VAULTKEEP_TRIAL_DIRECTORY"
exec "$(swift build --show-bin-path)/KillTrial" "${1:-200}"
