#!/bin/sh
# Adds to an app bundle what the Shortcuts app reads to list the actions in Apps/macOS/Actions. Without it the actions
# are in the program, but Shortcuts does not show them. Xcode does this by itself; `swift build` does not.
#
#   sh scripts/add-actions.sh [--if-possible] <path>/VaultKeep.app <folder of swift build --show-bin-path>
#
# Run it after the build and the Info.plist, and before signing. It writes Contents/Resources/Metadata.appintents and
# fails if one of the actions is not in there. The tool for it, appintentsmetadataprocessor, comes with Xcode and not with
# the Command Line Tools: with --if-possible the actions are left out where it is missing.
set -eu

# The names of their types. An action that is renamed or added in Apps/macOS/Actions has to be here too.
ACTIONS="LockVaultKeep GeneratePassword OpenQuickSearch ShowItem"

OPTIONAL=0
if [ "${1:-}" = --if-possible ]; then OPTIONAL=1; shift; fi
[ $# -eq 2 ] || { echo "usage: sh scripts/add-actions.sh [--if-possible] <app bundle> <build folder>" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP=$(cd "$1" && pwd)
BIN=$(cd "$2" && pwd)

if ! xcrun --find appintentsmetadataprocessor > /dev/null 2>&1; then
  if [ "$OPTIONAL" = 1 ]; then
    echo "actions:      left out, because they need a tool of Xcode"
    exit
  fi
  echo "appintentsmetadataprocessor is missing: it comes with Xcode, not with the Command Line Tools" >&2
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' HUP INT TERM

MINIMUM_MACOS=$(sed -n 's/^ *macOS: "\(.*\)"$/\1/p' "$ROOT/project.yml")
TARGET="$(lipo -archs "$BIN/VaultKeepMac")-apple-macos$MINIMUM_MACOS"
# Where the build puts the modules of the package depends on the version of Swift.
MODULES="$BIN/Modules"
[ -d "$MODULES" ] || MODULES=$BIN

# The app's own files are compiled once more, only to write down the titles, parameters and defaults of the actions.
# The module has the name it has in the program, because Shortcuts finds the types by it.
find "$ROOT/Apps/macOS" -name '*.swift' | sort > "$WORK/sources"
echo "$WORK/actions.swiftconstvalues" > "$WORK/values"
cat > "$WORK/protocols.json" <<'JSON'
["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider"]
JSON
# VaultCore needs it. The one of the build is in a place that depends on the version of Swift too.
cat > "$WORK/module.modulemap" <<MAP
module CArgon2 {
    umbrella "$ROOT/Sources/CArgon2/include"
    export *
}
MAP
# One path per line, and a path may have spaces.
set --
while IFS= read -r file; do set -- "$@" "$file"; done < "$WORK/sources"
xcrun swiftc -c -wmo -parse-as-library -module-name VaultKeepMac -swift-version 6 -target "$TARGET" \
  -I "$MODULES" -Xcc "-fmodule-map-file=$WORK/module.modulemap" \
  -emit-const-values-path "$WORK/actions.swiftconstvalues" \
  -Xfrontend -const-gather-protocols-file -Xfrontend "$WORK/protocols.json" \
  -o "$WORK/actions.o" "$@"

RESOURCES="$APP/Contents/Resources"
mkdir -p "$RESOURCES"
rm -rf "$RESOURCES/Metadata.appintents"
xcrun appintentsmetadataprocessor --output "$RESOURCES" \
  --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" --sdk-root "$(xcrun --show-sdk-path)" \
  --xcode-version "$(xcodebuild -version | sed -n 's/^Build version //p')" \
  --platform-family macOS --deployment-target "$MINIMUM_MACOS" --target-triple "$TARGET" \
  --module-name VaultKeepMac --bundle-identifier "$(plutil -extract CFBundleIdentifier raw -o - "$APP/Contents/Info.plist")" \
  --binary-file "$BIN/VaultKeepMac" --source-file-list "$WORK/sources" --swift-const-vals-list "$WORK/values" \
  --compile-time-extraction --deployment-aware-processing --force

# The tool also ends well when it found nothing.
DATA="$RESOURCES/Metadata.appintents/extract.actionsdata"
[ -s "$DATA" ] || { echo "appintentsmetadataprocessor wrote no actions" >&2; exit 1; }
for action in $ACTIONS; do
  found=$(plutil -extract "actions.$action.identifier" raw -o - "$DATA" 2> /dev/null) || found=
  [ "$found" = "$action" ] || { echo "the action $action is not in $DATA" >&2; exit 1; }
done
echo "actions:      $ACTIONS"
