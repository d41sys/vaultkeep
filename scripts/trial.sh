#!/bin/sh
# Builds the Mac app and opens it with an invented vault, for trying it out and for screenshots. It touches nothing of
# yours: no vault, settings, Keychain item or browser registration. Only the clipboard is shared: what you copy in the app
# replaces what was on it. For screenshots, first turn off "Hide VaultKeep in screenshots" in its Settings.
#
#   sh scripts/trial.sh [number of logins]      default: 10; 0 starts without a vault
#
# The vault also has a secure note, a card and an archived login, unless LOGINS_ONLY is set.
#
# Everything is in .build/trial-<number>, which stands in for ~/Library/Application Support:
#   VaultKeep.app               opening it again always opens this vault, not yours
#   VaultKeep/                  the vault, its backups and the sockets
#   settings.plist              the app's settings
#   Google/Chrome/              where "Connect Chrome" in the app registers the browser host
# The next run builds again and keeps the vault. To start over, quit the app and delete the folder.
#
# The command and the browser follow the app if VAULTKEEP_TRIAL_DIRECTORY is set to that folder, by its absolute path.
# A Chrome started with that and --user-data-dir="$VAULTKEEP_TRIAL_DIRECTORY/Google/Chrome" finds the registration.
# Debug builds only: a release build does not know the variable.
#
# For scripts: TRIAL_NAME=<name> uses .build/trial-<name> instead, and NO_OPEN=1 leaves opening the app to the caller.
set -eu

LOGINS=${1:-10}
case $LOGINS in *[!0-9]*) echo "usage: sh scripts/trial.sh [number of logins]" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.."
VAULTKEEP_TRIAL_DIRECTORY="$(pwd)/.build/trial-${TRIAL_NAME:-$LOGINS}"
export VAULTKEEP_TRIAL_DIRECTORY
APP="$VAULTKEEP_TRIAL_DIRECTORY/VaultKeep.app"

RUNNING=$(ps -axo command=)
case $RUNNING in
  *"$APP/Contents/MacOS/VaultKeepMac"*) echo "this trial is running already: quit it first" >&2; exit 1 ;;
esac

# The bundle is put together under a name macOS does not open as an app, and takes its place only when it is complete:
# a run that fails or is stopped half-way must not leave an app that opens your vault.
mkdir -p "$VAULTKEEP_TRIAL_DIRECTORY"
WORK=$(mktemp -d "$VAULTKEEP_TRIAL_DIRECTORY/bundle.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
NEW="$WORK/new"

NO_REGISTER=1 NO_ACTIONS=1 sh scripts/dev-bundle.sh "$NEW"
swift build --product vaultkeep
swift build --product TrialVault
BIN=$(swift build --show-bin-path)
cp -f "$BIN/vaultkeep" "$NEW/Contents/Helpers/vaultkeep"

# The app starts through a script that says where the vault is, so that opening it any other way, from the Finder or
# the Dock, cannot open yours. Its own identifier keeps what macOS remembers, such as window positions, apart.
cat > "$NEW/Contents/MacOS/trial" <<'SH'
#!/bin/sh
MACOS=$(cd "$(dirname "$0")" && pwd)
VAULTKEEP_TRIAL_DIRECTORY=$(cd "$MACOS/../../.." && pwd)
export VAULTKEEP_TRIAL_DIRECTORY
exec "$MACOS/VaultKeepMac"
SH
chmod 0755 "$NEW/Contents/MacOS/trial"
PLIST="$NEW/Contents/Info.plist"
plutil -replace CFBundleExecutable -string trial "$PLIST"
plutil -replace CFBundleIdentifier -string dev.vaultkeep.trial "$PLIST"
plutil -replace CFBundleName -string "VaultKeep Trial" "$PLIST"
plutil -replace CFBundleDisplayName -string "VaultKeep Trial" "$PLIST"
# A set-up link clicked in a browser must reach your app, not the trial.
plutil -remove CFBundleURLTypes "$PLIST"
# With the identifier of the trial.
sh scripts/add-actions.sh --if-possible "$NEW" "$BIN"

if [ -e "$APP" ]; then mv "$APP" "$WORK/old"; fi
mv "$NEW" "$APP"

if [ "$LOGINS" -gt 0 ] && [ ! -e "$VAULTKEEP_TRIAL_DIRECTORY/VaultKeep/vault.vaultkeep" ]; then
  "$BIN/TrialVault" "$LOGINS"
fi
# As a new process: another trial may be running, and macOS takes the two for the same app.
[ "${NO_OPEN:-0}" = 1 ] || open -n "$APP"
echo "app:             $APP"
echo "command:         VAULTKEEP_TRIAL_DIRECTORY='$VAULTKEEP_TRIAL_DIRECTORY' '$APP/Contents/Helpers/vaultkeep' status"
