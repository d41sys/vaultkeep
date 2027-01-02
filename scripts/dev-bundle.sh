#!/bin/sh
# Builds an unsigned VaultKeep.app for development (no Xcode needed) and registers its Chrome native messaging host.
#
#   sh scripts/dev-bundle.sh [path/to/VaultKeep.app]      default: .build/VaultKeep.app
#
# Registering fails for a bundle in a temporary folder, in the Trash or on a read-only volume.
#
# Layout:
#   Contents/MacOS/VaultKeepMac                 the app
#   Contents/Helpers/vaultkeep-browser-host     the native host Chrome launches
#   Contents/Info.plist                         CFBundleIdentifier dev.vaultkeep.devpreview
#   Contents/Resources/Metadata.appintents      the actions for the Shortcuts app, only if Xcode is there
# and ~/Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.vaultkeep.browser.json (plus the same file
# for every other installed Chromium browser), allowing only the unpacked extension in Extensions/Chrome. Its ID is
# derived from the "key" in Extensions/Chrome/manifest.json, so it does not depend on the folder it is loaded from.
#
# Unsigned, the app listens on ~/Library/Application Support/VaultKeep/browser.sock and the host finds it there.
# Set SKIP_BUILD=1 to reuse the last `swift build` output. Quit a running copy first: pkill -f VaultKeepMac
# Set HOST_ONLY=1 to update only Contents/Helpers and the Chrome registration, leaving the app binary and Info.plist
# of an existing bundle alone.
# Set NO_REGISTER=1 to leave every browser's registration as it is. To try the app without touching your own vault either,
# use scripts/trial.sh. Set NO_ACTIONS=1 to leave out the actions for the Shortcuts app.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUNDLE=${1:-"$ROOT/.build/VaultKeep.app"}
BUNDLE=${BUNDLE%/}
case $BUNDLE in /*) ;; *) BUNDLE="$PWD/$BUNDLE" ;; esac

cd "$ROOT"
HOST_ONLY=${HOST_ONLY:-0}
if [ "${SKIP_BUILD:-0}" != 1 ]; then
  [ "$HOST_ONLY" = 1 ] || swift build --product VaultKeepMac
  swift build --product vaultkeep-browser-host
fi
BIN=$(swift build --show-bin-path)

mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Helpers"
if [ "$HOST_ONLY" != 1 ]; then
# Replace, not overwrite in place: a running copy keeps its old (still valid) inode.
cp -f "$BIN/VaultKeepMac" "$BUNDLE/Contents/MacOS/VaultKeepMac.new"
chmod 0755 "$BUNDLE/Contents/MacOS/VaultKeepMac.new"
mv -f "$BUNDLE/Contents/MacOS/VaultKeepMac.new" "$BUNDLE/Contents/MacOS/VaultKeepMac"
fi
cp -f "$BIN/vaultkeep-browser-host" "$BUNDLE/Contents/Helpers/vaultkeep-browser-host.new"
chmod 0755 "$BUNDLE/Contents/Helpers/vaultkeep-browser-host.new"
mv -f "$BUNDLE/Contents/Helpers/vaultkeep-browser-host.new" "$BUNDLE/Contents/Helpers/vaultkeep-browser-host"

[ "$HOST_ONLY" = 1 ] || cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>VaultKeep</string>
	<key>CFBundleExecutable</key>
	<string>VaultKeepMac</string>
	<key>CFBundleIdentifier</key>
	<string>dev.vaultkeep.devpreview</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>VaultKeep</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.2.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSFaceIDUsageDescription</key>
	<string>VaultKeep uses Face ID to unlock your passwords.</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>VaultKeep syncs your vault directly with your other devices nearby. Nothing goes to a server.</string>
	<key>NSBonjourServices</key>
	<array>
		<string>_vaultkeep-sync._tcp</string>
		<string>_vaultkeep-sync._udp</string>
	</array>
	<key>CFBundleURLTypes</key>
	<array>
		<dict>
			<key>CFBundleTypeRole</key>
			<string>Editor</string>
			<key>CFBundleURLName</key>
			<string>One-time code set-up link</string>
			<key>CFBundleURLSchemes</key>
			<array>
				<string>otpauth</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
PLIST
[ "$HOST_ONLY" = 1 ] || [ "${NO_ACTIONS:-0}" = 1 ] || sh scripts/add-actions.sh --if-possible "$BUNDLE" "$BIN"

if [ "${NO_REGISTER:-0}" = 1 ]; then
  echo "bundle:       $BUNDLE"
  exit
fi

# Chrome extension ID = first 32 hex digits of SHA-256(DER public key), with 0-9a-f mapped to a-p.
KEY=$(sed -n 's/^ *"key": *"\([^"]*\)".*/\1/p' Extensions/Chrome/manifest.json)
[ -n "$KEY" ] || { echo "no \"key\" in Extensions/Chrome/manifest.json" >&2; exit 1; }
EXTENSION_ID=$(printf %s "$KEY" | /usr/bin/base64 -D | shasum -a 256 | cut -c1-32 | tr 0-9a-f a-p)

"$BUNDLE/Contents/Helpers/vaultkeep-browser-host" install --extension-id "$EXTENSION_ID"
echo "bundle:       $BUNDLE"
echo "extension ID: $EXTENSION_ID"
