#!/bin/sh
# Runs `swift test`; with only Command Line Tools installed (no Xcode), Swift Testing needs explicit paths.
set -e
# The tests put their files in a folder of this run, so nothing stays behind, not even of a test that crashes or is
# stopped. A run that was killed leaves its folder to one on a later day. The name is short: a socket's path may have
# only about 100 characters.
base=${TMPDIR:-/tmp}
find "$base" -maxdepth 1 -type d -name 'vkt.??????' -user "$(id -u)" -mtime +0 -exec rm -rf {} + 2>/dev/null || true
TMPDIR=$(mktemp -d "${base%/}/vkt.XXXXXX")
export TMPDIR
trap 'chmod -R u+rwX "$TMPDIR"; rm -rf "$TMPDIR"' EXIT
trap 'exit 130' HUP INT TERM
DEV=/Library/Developer/CommandLineTools/Library/Developer
run() {
  if xcode-select -p | grep -q CommandLineTools; then
    swift test -Xswiftc -F$DEV/Frameworks -Xlinker -F$DEV/Frameworks \
      -Xlinker -rpath -Xlinker $DEV/Frameworks -Xlinker -rpath -Xlinker $DEV/usr/lib "$@"
  else
    swift test "$@"
  fi
}
if [ $# -gt 0 ]; then
  run "$@"
else
  # The tests of VaultCore keep every core busy. On a slow Mac, tests that wait for something run out of time beside them.
  run --filter '^VaultCoreTests\.'
  run --skip '^VaultCoreTests\.'
fi
