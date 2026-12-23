#!/bin/sh
# Runs the Core package tests under Thread Sanitizer to shake races out of the
# session layer: SessionBridge, the audio ring buffer and output workgroup, the
# video pipeline, and the connection-status plumbing all hand data between the
# C core's callback threads and Swift actors. TSan instruments every load and
# store and reports when two threads touch the same memory without ordering.
#
# A separate scratch path from test-core.sh so the instrumented build products
# never mix with the plain ones. Same Command-Line-Tools plugin-path workaround
# as test-core.sh.
#
# Pass a filter through to narrow the run, e.g.
#   Scripts/test-tsan.sh --filter SessionBridge
# With no argument it runs the whole suite; the session-layer suites are the
# ones that actually spawn threads, so they are where a race would surface.
set -e
cd "$(dirname "$0")/../Core"

SCRATCH="${SERVAL_CACHE:-$HOME/Library/Caches/Serval}/core-tsan"
DEVDIR="$(xcode-select -p)"

# Same leftover-fixture sweep as test-core.sh (see its comment): clear what a
# crashed run left behind, keeping anything under an hour old for live runs.
T="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}"
find "${T%/}" -maxdepth 1 \( -name 'serval-hosts-*' -o -name 'serval-identity-*' \
    -o -name 'serval-unreachable-*' -o -name 'serval-wol-*' -o -name 'serval-pairing-*' \) \
    -mmin +60 -exec rm -rf {} + 2>/dev/null || true

# halt_on_error=0 so TSan reports every distinct race in one pass rather than
# stopping at the first; the run still exits nonzero if any fired.
export TSAN_OPTIONS="halt_on_error=0:second_deadlock_stack=1:suppressions='$PWD/../Scripts/tsan-suppressions.txt'"

echo "== Core tests under ThreadSanitizer =="
if [ -d "$DEVDIR/Platforms" ]; then
    exec swift test --sanitize=thread --scratch-path "$SCRATCH" "$@"
fi

exec swift test --sanitize=thread --scratch-path "$SCRATCH" \
    -Xswiftc -plugin-path -Xswiftc "$DEVDIR/usr/lib/swift/host/plugins/testing" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/Frameworks" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/usr/lib" \
    "$@"
