#!/bin/sh
# Builds an unsigned VaultKeep.app for development (no Xcode needed) and optionally registers its native messaging host.
#
#   sh scripts/dev-bundle.sh [options] [path/to/VaultKeep.app]
#
# Layout:
#   Contents/MacOS/VaultKeepMac                 the app
#   Contents/Helpers/vaultkeep-browser-host     the native host the browser launches
#   Contents/Info.plist                         CFBundleIdentifier dev.vaultkeep.devpreview
#
# Unsigned, the app listens on ~/Library/Application Support/VaultKeep/browser.sock and the host finds it there.
# Bundles placed inside temporary directories (/tmp, /private/tmp, /var/folders, $TMPDIR) automatically skip
# NativeMessagingHosts registration unless overridden with --register (or FORCE_REGISTER=1).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)

usage() {
  cat <<'USAGE'
usage: sh scripts/dev-bundle.sh [options] [path/to/VaultKeep.app]

Options:
  --no-register         Skip registering NativeMessagingHosts (env: NO_REGISTER=1)
  --register            Force registering NativeMessagingHosts even in temp dirs (env: FORCE_REGISTER=1)
  --firefox-id <id>     Register Firefox native messaging host for extension <id> (requires host support)
  -h, --help            Show this help message

Environment:
  SKIP_BUILD=1          Reuse existing `swift build` binaries (fails if missing)
  HOST_ONLY=1           Update only Contents/Helpers and host registration
  NO_REGISTER=1         Same as --no-register
  FORCE_REGISTER=1      Same as --register

Default output path: .build/VaultKeep.app
USAGE
}

NO_REGISTER=${NO_REGISTER:-0}
FORCE_REGISTER=${FORCE_REGISTER:-0}
HOST_ONLY=${HOST_ONLY:-0}
SKIP_BUILD=${SKIP_BUILD:-0}
FIREFOX_ID=""
FIREFOX_ID_EXPLICIT=0
BUNDLE=""
BUNDLE_SET=0

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --no-register)
      NO_REGISTER=1
      shift
      ;;
    --register)
      FORCE_REGISTER=1
      shift
      ;;
    --firefox-id)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "error: --firefox-id requires a non-empty <id> argument" >&2
        exit 2
      fi
      case "$2" in
        -*)
          echo "error: --firefox-id requires a non-empty <id> argument" >&2
          exit 2
          ;;
      esac
      FIREFOX_ID=$2
      FIREFOX_ID_EXPLICIT=1
      shift 2
      ;;
    --firefox-id=*)
      FIREFOX_ID=${1#--firefox-id=}
      if [ -z "$FIREFOX_ID" ]; then
        echo "error: --firefox-id requires a non-empty <id> argument" >&2
        exit 2
      fi
      FIREFOX_ID_EXPLICIT=1
      shift
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        if [ "$BUNDLE_SET" = 1 ]; then
          echo "error: unexpected extra positional argument: $1" >&2
          exit 2
        fi
        if [ -z "$1" ]; then
          echo "error: bundle path cannot be empty" >&2
          exit 2
        fi
        BUNDLE=$1
        BUNDLE_SET=1
        shift
      done
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ "$BUNDLE_SET" = 1 ]; then
        echo "error: unexpected extra positional argument: $1" >&2
        exit 2
      fi
      if [ -z "$1" ]; then
        echo "error: bundle path cannot be empty" >&2
        exit 2
      fi
      BUNDLE=$1
      BUNDLE_SET=1
      shift
      ;;
  esac
done

if [ "$NO_REGISTER" = 1 ] && [ "$FORCE_REGISTER" = 1 ]; then
  echo "error: --register (FORCE_REGISTER=1) and --no-register (NO_REGISTER=1) cannot both be set" >&2
  exit 2
fi

if [ "$BUNDLE_SET" != 1 ]; then
  BUNDLE="$ROOT/.build/VaultKeep.app"
fi
BUNDLE=${BUNDLE%/}
if [ -z "$BUNDLE" ]; then
  echo "error: invalid bundle path" >&2
  exit 2
fi
case "$BUNDLE" in
  /*) ;;
  *) BUNDLE="$PWD/$BUNDLE" ;;
esac

TMPDIR_NORM=""
TMPDIR_PHYS=""
if [ -n "${TMPDIR:-}" ]; then
  TMPDIR_NORM=${TMPDIR%/}
  if [ -n "$TMPDIR_NORM" ] && [ -d "$TMPDIR_NORM" ]; then
    TMPDIR_PHYS=$(cd "$TMPDIR_NORM" && pwd -P)
  fi
fi

is_temp_path() {
  case "$1" in
    /tmp|/tmp/*|/private/tmp|/private/tmp/*|/var/folders|/var/folders/*|/private/var/folders|/private/var/folders/*)
      return 0
      ;;
  esac
  if [ -n "$TMPDIR_NORM" ]; then
    case "$1" in
      "$TMPDIR_NORM"|"$TMPDIR_NORM"/*) return 0 ;;
    esac
  fi
  if [ -n "$TMPDIR_PHYS" ]; then
    case "$1" in
      "$TMPDIR_PHYS"|"$TMPDIR_PHYS"/*) return 0 ;;
    esac
  fi
  return 1
}

cd "$ROOT"

if [ "$SKIP_BUILD" != 1 ]; then
  [ "$HOST_ONLY" = 1 ] || swift build --product VaultKeepMac
  swift build --product vaultkeep-browser-host
fi
BIN=$(swift build --show-bin-path)

if [ "$HOST_ONLY" != 1 ] && [ ! -x "$BIN/VaultKeepMac" ]; then
  echo "error: missing built binary $BIN/VaultKeepMac (run without SKIP_BUILD=1 to build)" >&2
  exit 1
fi
if [ ! -x "$BIN/vaultkeep-browser-host" ]; then
  echo "error: missing built binary $BIN/vaultkeep-browser-host (run without SKIP_BUILD=1 to build)" >&2
  exit 1
fi

HOST_SUPPORTS_FIREFOX=0
if "$BIN/vaultkeep-browser-host" --help 2>&1 | grep -q -- '--firefox-id'; then
  HOST_SUPPORTS_FIREFOX=1
fi

if [ "$FIREFOX_ID_EXPLICIT" = 1 ] && [ "$HOST_SUPPORTS_FIREFOX" != 1 ]; then
  echo "error: vaultkeep-browser-host does not support --firefox-id" >&2
  exit 2
fi

mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Helpers"
PHYS_BUNDLE=$(cd "$BUNDLE" && pwd -P)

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
	<string>0.1.0</string>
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
</dict>
</plist>
PLIST

# Chrome extension ID = first 32 hex digits of SHA-256(DER public key), with 0-9a-f mapped to a-p.
KEY=$(sed -n 's/^ *"key": *"\([^"]*\)".*/\1/p' Extensions/Chrome/manifest.json)
[ -n "$KEY" ] || { echo "no \"key\" in Extensions/Chrome/manifest.json" >&2; exit 1; }
EXTENSION_ID=$(printf %s "$KEY" | /usr/bin/base64 -D | shasum -a 256 | cut -c1-32 | tr 0-9a-f a-p)

HOST_BIN="$BUNDLE/Contents/Helpers/vaultkeep-browser-host"

if [ -z "$FIREFOX_ID" ] && [ "$HOST_SUPPORTS_FIREFOX" = 1 ] && [ -f "$ROOT/Extensions/Chrome/manifest.firefox.json" ]; then
  FIREFOX_ID=$(sed -n 's/^ *"id": *"\([^"]*\)".*/\1/p' "$ROOT/Extensions/Chrome/manifest.firefox.json" | head -n 1)
fi

SHOULD_REGISTER=1
SKIP_REASON=""
if [ "$NO_REGISTER" = 1 ]; then
  SHOULD_REGISTER=0
  SKIP_REASON="--no-register"
elif [ "$FORCE_REGISTER" != 1 ] && { is_temp_path "$BUNDLE" || is_temp_path "$PHYS_BUNDLE"; }; then
  SHOULD_REGISTER=0
  SKIP_REASON="temporary directory ($PHYS_BUNDLE); pass --register to override"
fi

if [ "$SHOULD_REGISTER" = 1 ]; then
  if [ -n "$FIREFOX_ID" ]; then
    "$HOST_BIN" install --extension-id "$EXTENSION_ID" --firefox-id "$FIREFOX_ID"
  else
    "$HOST_BIN" install --extension-id "$EXTENSION_ID"
  fi
fi

echo "bundle:       $BUNDLE"
echo "extension ID: $EXTENSION_ID"
if [ -n "$FIREFOX_ID" ]; then
  echo "firefox ID:   $FIREFOX_ID"
fi
if [ "$SHOULD_REGISTER" != 1 ]; then
  echo "registration: skipped ($SKIP_REASON)"
fi
