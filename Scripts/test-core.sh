#!/bin/sh
# Core tests in unoptimized Debug. Pass Swift Testing arguments to select a suite.
set -eu
cd "$(dirname "$0")/../Core"

SCRATCH="${SERVAL_CACHE:-$HOME/Library/Caches/Serval}/core-build"
mkdir -p "$SCRATCH"
DEVDIR="$(xcode-select -p)"

# Tests remove their fixture directories in deinit, but a crashed or killed
# run never gets there. Clear what such a run left in the user temp directory.
# Only entries over an hour old: an hour-old fixture belongs to no live run,
# so a suite running in parallel with this one keeps its files.
T="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}"
find "${T%/}" -maxdepth 1 \( -name 'serval-hosts-*' -o -name 'serval-identity-*' \
    -o -name 'serval-unreachable-*' -o -name 'serval-wol-*' -o -name 'serval-pairing-*' \
    -o -name 'serval-summary-*' \) \
    -mmin +60 -exec rm -rf {} + 2>/dev/null || true

if [ -d "$DEVDIR/Platforms" ]; then
    # Full Xcode: no workarounds needed beyond the scratch path.
    exec swift test -c debug --scratch-path "$SCRATCH" "$@"
fi

# With only the Command Line Tools, Swift needs to be told where Testing is.
exec swift test -c debug --scratch-path "$SCRATCH" \
    -Xswiftc -plugin-path -Xswiftc "$DEVDIR/usr/lib/swift/host/plugins/testing" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/Frameworks" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/usr/lib" \
    "$@"
