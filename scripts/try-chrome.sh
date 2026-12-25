#!/bin/sh
# Tries the whole way from Chrome to the vault, and prints PASS or FAIL for every step: connect, approve, fill, one-time
# codes, save, update, generate a password, a locked and a closed app. Takes about a minute after the build. The app's
# windows come to the front while it runs; Chrome stays out of sight.
#
#   sh scripts/try-chrome.sh                  exit code 1 if a step failed
#   PICTURES=1 sh scripts/try-chrome.sh       also takes pictures, light and dark, in .build/trial-chrome/pictures
#
# Only one run at a time in a checkout: another one is refused.
#
# Stopping it (Ctrl-C, kill) ends the app and Chrome and removes the vault and the profile. After kill -9 they end too, but
# the next run does the removing, and a build that was going on runs to its end; until then another run is refused.
#
# Real: the debug app with an invented vault (see scripts/trial.sh), the extension, the browser host, and Chrome for
# Testing with a new profile. It touches nothing of yours, not even the clipboard.
# Not real: the web site, the clipboard, and the system's "Touch ID or password" dialog, which nobody could answer.
#
# Needs Node 22 or later and Chrome for Testing (npx playwright install chromium). Google Chrome itself does not work: it
# no longer loads an unpacked extension from the command line.
set -eu

cd "$(dirname "$0")/.."
TRIAL="$(pwd)/.build/trial-chrome"
# Also the app of an earlier run, opened by hand. Two runs at the same time are told apart by a lock in try-chrome.mjs.
RUNNING=$(ps -axo command=)
case $RUNNING in *"$TRIAL/"*) echo "this trial is running already" >&2; exit 1 ;; esac

command -v node > /dev/null || { echo "Node 22 or later is needed" >&2; exit 2; }
CHROME_FOR_TESTING=${CHROME_FOR_TESTING:-$(node scripts/trial/find-chrome.mjs)}
[ -x "$CHROME_FOR_TESTING" ] || {
  echo "no Chrome for Testing: run \"npx playwright install chromium\", or set CHROME_FOR_TESTING to its program" >&2
  exit 2
}
export CHROME_FOR_TESTING

# In place of this shell, so that whoever stops this command stops the script that has to end the app and Chrome.
exec node scripts/trial/try-chrome.mjs
