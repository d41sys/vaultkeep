#!/bin/sh
# Tries the whole way from Chrome to the vault, and prints PASS or FAIL for every step: connect, approve, fill, one-time
# codes, save, update, generate a password, a locked and a closed app. Takes about a minute after the build. The app's
# windows come to the front while it runs; Chrome stays out of sight.
#
#   sh scripts/try-chrome.sh                  exit code 1 if a step failed
#   PICTURES=1 sh scripts/try-chrome.sh       also takes pictures, light and dark, in .build/trial-chrome/pictures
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
RUNNING=$(ps -axo command=)
case $RUNNING in *"$TRIAL/"*) echo "this trial is running already" >&2; exit 1 ;; esac

command -v node > /dev/null || { echo "Node 22 or later is needed" >&2; exit 2; }
CHROME_FOR_TESTING=${CHROME_FOR_TESTING:-$(node scripts/trial/find-chrome.mjs)}
[ -x "$CHROME_FOR_TESTING" ] || {
  echo "no Chrome for Testing: run \"npx playwright install chromium\", or set CHROME_FOR_TESTING to its program" >&2
  exit 2
}
export CHROME_FOR_TESTING

# Always the same start: a new vault, new settings and a new browser profile.
clean() { rm -rf "$TRIAL/VaultKeep" "$TRIAL/Google" "$TRIAL/settings.plist" "$TRIAL/site.key" "$TRIAL/site.crt"; }
clean
trap clean EXIT
mkdir -p "$TRIAL"

NO_OPEN=1 TRIAL_NAME=chrome sh scripts/trial.sh 10 > "$TRIAL/build.log" 2>&1 || { cat "$TRIAL/build.log" >&2; exit 1; }
clang -fobjc-arc -Wall -dynamiclib -framework AppKit -framework LocalAuthentication -o "$TRIAL/driver.dylib" scripts/trial/driver.m
node scripts/trial/try-chrome.mjs "$TRIAL" "$TRIAL/driver.dylib" "$(pwd)/Extensions/Chrome"
