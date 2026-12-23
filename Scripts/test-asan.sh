#!/bin/sh
# Runs the Core package tests under Address Sanitizer, aimed at the C core:
# the CMoonlight sources (RTP queues, depacketizers, RTSP, byte buffers) and
# the vendored opus and nanors code all run with red-zone and use-after-free
# checking. The tests that drive real C parsing (MultistreamOpusDecoder,
# VideoPipeline, the RTSP and depacketizer paths) exercise those allocations.
#
# ASan on the C core complements Scripts/fuzz.sh: fuzz.sh throws hostile input
# at the parsers in isolation; this runs the actual test corpus through the
# whole core with the same instrumentation.
#
# Separate scratch path from the other test scripts. Same Command-Line-Tools
# plugin-path workaround as test-core.sh.
#
# Pass a filter through to narrow the run, e.g.
#   Scripts/test-asan.sh --filter MultistreamOpus
set -e
cd "$(dirname "$0")/../Core"

SCRATCH="${SERVAL_CACHE:-$HOME/Library/Caches/Serval}/core-asan"
DEVDIR="$(xcode-select -p)"

# Same leftover-fixture sweep as test-core.sh (see its comment): clear what a
# crashed run left behind, keeping anything under an hour old for live runs.
T="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR)}"
find "${T%/}" -maxdepth 1 \( -name 'serval-hosts-*' -o -name 'serval-identity-*' \
    -o -name 'serval-unreachable-*' -o -name 'serval-wol-*' -o -name 'serval-pairing-*' \) \
    -mmin +60 -exec rm -rf {} + 2>/dev/null || true

# detect_leaks=0: the tests are not written to be leak-clean on teardown, and a
# leak is not the memory-corruption class this pass is looking for.
export ASAN_OPTIONS="detect_leaks=0:halt_on_error=0"

echo "== Core tests under AddressSanitizer =="
if [ -d "$DEVDIR/Platforms" ]; then
    exec swift test --sanitize=address --scratch-path "$SCRATCH" "$@"
fi

exec swift test --sanitize=address --scratch-path "$SCRATCH" \
    -Xswiftc -plugin-path -Xswiftc "$DEVDIR/usr/lib/swift/host/plugins/testing" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/Frameworks" \
    -Xlinker -rpath -Xlinker "$DEVDIR/Library/Developer/usr/lib" \
    "$@"
