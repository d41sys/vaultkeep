#!/bin/sh
# Runs VaultKeep test suites.
# Default (no mode flag or any `swift test` flag): verbatim passthrough to `swift test`
# (with Command Line Tools framework/rpath flags when full Xcode is not selected).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$ROOT"

DEV=/Library/Developer/CommandLineTools/Library/Developer

usage() {
  cat <<'USAGE'
usage: sh scripts/test.sh [mode] [args...]

Modes:
  (default) [swift-test-args...]   Run Swift tests (verbatim passthrough to `swift test`)
  --swift [swift-test-args...]     Run Swift tests with elapsed-time summary
  --extension, --js                Check Chrome extension JS syntax and run extension tests
  --all [swift-test-args...]       Run Swift tests and Chrome extension tests
  -h, --help                       Show this help message
USAGE
}

exec_swift_tests() {
  if xcode-select -p 2>/dev/null | grep -q CommandLineTools; then
    exec swift test -Xswiftc -F"$DEV/Frameworks" -Xlinker -F"$DEV/Frameworks" \
      -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib" "$@"
  fi
  exec swift test "$@"
}

run_swift_tests() {
  if xcode-select -p 2>/dev/null | grep -q CommandLineTools; then
    swift test -Xswiftc -F"$DEV/Frameworks" -Xlinker -F"$DEV/Frameworks" \
      -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib" "$@"
  else
    swift test "$@"
  fi
}

run_extension_tests() {
  if [ ! -d "$ROOT/Extensions/Chrome" ]; then
    echo "test.sh: missing Extensions/Chrome directory" >&2
    return 1
  fi
  find "$ROOT/Extensions/Chrome" -name '*.js' | sort | while IFS= read -r f; do
    node --check "$f" || exit $?
  done || return $?
  (cd "$ROOT/Extensions/Chrome" && node --test tests/*.test.js)
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  --swift)
    shift
    start=$(date +%s)
    status=0
    run_swift_tests "$@" || status=$?
    elapsed=$(($(date +%s) - start))
    if [ "$status" -ne 0 ]; then
      echo "test.sh --swift: failed (exit $status) (${elapsed}s)" >&2
    else
      echo "test.sh --swift: passed (${elapsed}s)"
    fi
    exit "$status"
    ;;
  --extension|--js)
    shift
    if [ $# -gt 0 ]; then
      echo "test.sh: --extension/--js does not accept extra arguments" >&2
      exit 2
    fi
    start=$(date +%s)
    status=0
    run_extension_tests || status=$?
    elapsed=$(($(date +%s) - start))
    if [ "$status" -ne 0 ]; then
      echo "test.sh --extension: failed (exit $status) (${elapsed}s)" >&2
    else
      echo "test.sh --extension: passed (${elapsed}s)"
    fi
    exit "$status"
    ;;
  --all)
    shift
    start=$(date +%s)
    swift_status=0
    run_swift_tests "$@" || swift_status=$?
    ext_status=0
    run_extension_tests || ext_status=$?
    elapsed=$(($(date +%s) - start))
    if [ "$swift_status" -ne 0 ]; then
      echo "test.sh --all: swift failed (exit $swift_status), extension exit $ext_status (${elapsed}s)" >&2
      exit "$swift_status"
    fi
    if [ "$ext_status" -ne 0 ]; then
      echo "test.sh --all: swift passed, extension failed (exit $ext_status) (${elapsed}s)" >&2
      exit "$ext_status"
    fi
    echo "test.sh --all: all suites passed (${elapsed}s)"
    exit 0
    ;;
  *)
    exec_swift_tests "$@"
    ;;
esac
