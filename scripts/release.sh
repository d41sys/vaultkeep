#!/bin/sh
# Builds a release of VaultKeep: the app with the vaultkeep command and the Chrome native host inside, signed ad hoc with
# the hardened runtime, then the app and extension ZIPs and their SHA-256 checksums. The app is built for the processor
# of this Mac.
#
#   sh scripts/release.sh [output folder]      default: .build/dist
#
# Needs Xcode, for the actions in the Shortcuts app (see add-actions.sh). With Command Line Tools only, set NO_ACTIONS=1:
# everything else is the same, and Shortcuts does not show the actions.
#
# Writes into the output folder, replacing what an earlier run left under the same names:
#   VaultKeep.app                                  move it to Applications
#     Contents/MacOS/VaultKeep                     the app
#     Contents/Helpers/vaultkeep                   the command-line tool
#     Contents/Helpers/vaultkeep-browser-host      the native host Chrome launches
#   VaultKeep-<version>-macos-<processor>.zip
#   VaultKeep-chrome-extension-<version>.zip       unzip and load unpacked
#   SHA256SUMS
#
# Signed ad hoc and not notarized: macOS asks before opening a downloaded copy, and the app has no AutoFill
# and no Touch ID unlock. A release build uses the real vault of whoever opens it.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-"$ROOT/.build/dist"}
case $OUT in /*) ;; *) OUT="$PWD/$OUT" ;; esac
cd "$ROOT"

VERSION=$(sh scripts/check-version.sh)
BUILD=$(sed -n 's/^ *CURRENT_PROJECT_VERSION: "\(.*\)"$/\1/p' project.yml)
MINIMUM_MACOS=$(sed -n 's/^ *macOS: "\(.*\)"$/\1/p' project.yml)
[ -n "$BUILD" ] && [ -n "$MINIMUM_MACOS" ] || { echo "no build number or macOS version in project.yml" >&2; exit 1; }

# Before the build, which takes minutes.
if [ "${NO_ACTIONS:-0}" != 1 ] && ! xcrun --find appintentsmetadataprocessor > /dev/null 2>&1; then
  echo "the actions for the Shortcuts app need Xcode; to build without them, set NO_ACTIONS=1" >&2
  exit 1
fi

for product in VaultKeepMac vaultkeep vaultkeep-browser-host; do
  swift build -c release --product "$product"
done
BIN=$(swift build -c release --show-bin-path)

APP="$OUT/VaultKeep.app"
EXTENSION_ZIP="VaultKeep-chrome-extension-$VERSION.zip"
# Both are added to if they exist; the other two files are overwritten.
rm -rf "$APP" "$OUT/$EXTENSION_ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/VaultKeepMac" "$APP/Contents/MacOS/VaultKeep"
cp "$BIN/vaultkeep" "$BIN/vaultkeep-browser-host" "$APP/Contents/Helpers/"
cp LICENSE NOTICE "$APP/Contents/Resources/"
# Where NOTICE says it is.
mkdir -p "$APP/Contents/Resources/Sources/CArgon2"
cp Sources/CArgon2/LICENSE "$APP/Contents/Resources/Sources/CArgon2/"
mkdir -p "$APP/Contents/Resources/Sources/VaultCore"
cp Sources/VaultCore/PasswordRulesList-LICENSE.txt Sources/VaultCore/CommonPasswordsList-LICENSE.txt \
  Sources/VaultCore/TwoFactorSitesList-LICENSE.txt \
  "$APP/Contents/Resources/Sources/VaultCore/"

# The Info.plist of the Xcode build, with its build settings filled in. Without the app group and keychain group
# keys: an ad-hoc signature grants neither, and the app falls back to its defaults.
PLIST="$APP/Contents/Info.plist"
cp Apps/macOS/Info.plist "$PLIST"
set_key() { plutil -replace "$1" -string "$2" "$PLIST"; }
set_key CFBundleExecutable VaultKeep
set_key CFBundleIdentifier dev.vaultkeep
set_key CFBundleName VaultKeep
set_key CFBundlePackageType APPL
set_key CFBundleShortVersionString "$VERSION"
set_key CFBundleVersion "$BUILD"
set_key LSMinimumSystemVersion "$MINIMUM_MACOS"
plutil -remove VaultKeepAppGroup "$PLIST"
plutil -remove VaultKeepKeychainGroup "$PLIST"
if grep -F '$(' "$PLIST"; then echo "Info.plist has a build setting this script does not fill in" >&2; exit 1; fi

[ "${NO_ACTIONS:-0}" = 1 ] || sh scripts/add-actions.sh "$APP" "$BIN"

# Inside out: the app's signature covers the helpers'. No entitlements, so no sandbox: the vault and the sockets
# are in ~/Library/Application Support/VaultKeep, where the command and the native host look.
sign() { codesign --force --sign - --options runtime "$@"; }
sign --identifier dev.vaultkeep.cli "$APP/Contents/Helpers/vaultkeep"
sign --identifier dev.vaultkeep.browser-host "$APP/Contents/Helpers/vaultkeep-browser-host"
sign "$APP"
codesign --verify --deep --strict "$APP"

built=$("$APP/Contents/Helpers/vaultkeep" --version)
[ "$built" = "$VERSION" ] || { echo "the built command says \"$built\", expected \"$VERSION\"" >&2; exit 1; }

APP_ZIP="VaultKeep-$VERSION-macos-$(lipo -archs "$APP/Contents/MacOS/VaultKeep").zip"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$OUT/$APP_ZIP"
(cd Extensions/Chrome && zip -q -r -X "$OUT/$EXTENSION_ZIP" . -x 'tests/*' README.md '.*' '*/.*')
zip -q -j -X "$OUT/$EXTENSION_ZIP" LICENSE
(cd "$OUT" && shasum -a 256 "$APP_ZIP" "$EXTENSION_ZIP" > SHA256SUMS)

echo "release $VERSION in $OUT"
cat "$OUT/SHA256SUMS"
