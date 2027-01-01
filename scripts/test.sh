#!/bin/sh
# Runs `swift test`; with only Command Line Tools installed (no Xcode), Swift Testing needs explicit paths.
set -e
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
  # The KeePass tests keep every core busy. On a slow Mac, tests with a time limit run out of time beside them.
  run --skip KeePass
  run --filter KeePass
fi
