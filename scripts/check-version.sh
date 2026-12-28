#!/bin/sh
# Prints the version of VaultKeep, VaultKeepVersion.current. Fails unless every other place that states the version
# agrees with it and, given a release tag, the tag is "v" followed by it.
#
#   sh scripts/check-version.sh [tag]
set -eu
cd "$(dirname "$0")/.."

version=$(sed -n 's/^ *public static let current = "\(.*\)"$/\1/p' Sources/VaultCore/Version.swift)
[ -n "$version" ] || { echo "no version in Sources/VaultCore/Version.swift" >&2; exit 1; }

status=0
expect() { # what, found, expected
  [ "$2" = "$3" ] || { echo "$1 says \"$2\", expected \"$3\"" >&2; status=1; }
}
expect "project.yml (the app bundle)" "$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"$/\1/p' project.yml)" "$version"
expect "scripts/dev-bundle.sh" \
  "$(sed -n '/CFBundleShortVersionString/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' scripts/dev-bundle.sh)" "$version"
expect "Extensions/Chrome/manifest.json" \
  "$(plutil -extract version raw -o - Extensions/Chrome/manifest.json)" "$version"
[ $# -eq 0 ] || expect "the tag" "$1" "v$version"

[ $status -eq 0 ] || exit 1
echo "$version"
