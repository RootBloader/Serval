#!/bin/sh
# Builds and runs the libFuzzer harnesses for the three parsers that eat
# network input: the RTSP message parser, the video depacketizer (RtpVideoQueue
# feeding VideoDepacketizer), and the audio depacketizer (RtpAudioQueue).
# Harness sources live in Fuzz/; seeds in Fuzz/seeds/<name>/.
#
# Two build modes, picked automatically:
#
#  libFuzzer   If the toolchain ships the fuzzer runtime
#              (libclang_rt.fuzzer_osx.a), each harness links with
#              -fsanitize=fuzzer,address for real coverage-guided fuzzing.
#              Some Xcode toolchains, the Xcode 27 beta among them, don't
#              ship it; a Homebrew LLVM has it.
#
#  standalone  Otherwise each harness links with Fuzz/StandaloneFuzzDriver.c
#              and -fsanitize=address. The driver replays the seeds, then
#              applies bounded random mutations for the time budget. No
#              coverage feedback, but ASan is still the oracle: any
#              memory-safety bug in the parser aborts and is reported.
#
# The harness sources are the same in both modes; only the driver differs.
# Assertions are compiled out (no LC_DEBUG), matching release semantics, so a
# stop means a real memory error rather than a debug invariant that release
# never checks.
#
# Usage: Scripts/fuzz.sh [seconds-per-target]   (default: 60)
# Env:   FUZZ_SECONDS overrides the budget; the argument takes precedence.
set -e
cd "$(dirname "$0")/.."

SECONDS_PER_TARGET="${1:-${FUZZ_SECONDS:-60}}"

V=Core/Sources/CMoonlight/vendor/src
E=Core/Sources/CMoonlight/vendor/enet/include
N=Core/Sources/CMoonlight/vendor/nanors
OUT="${TMPDIR:-/tmp}/serval-fuzz"
mkdir -p "$OUT"

INCLUDES="-I $V -I $E -I $N -I $N/deps -I $N/deps/obl"
COMMON_CFLAGS="-g -O1 -DLC_FUZZING $INCLUDES"

# Vendor sources each harness needs. RtspParser is self-contained; the two
# depacketizers pull the RTP queues, the linked queue, the byte buffer, the
# platform layer, and nanors (Reed-Solomon FEC).
RTSP_SRCS="$V/RtspParser.c"
DEPACK_SUPPORT="$V/Platform.c $V/LinkedBlockingQueue.c $V/ByteBuffer.c \
  $N/rs.c $N/deps/obl/oblas_common.c $N/deps/obl/oblas_lite.c Fuzz/fuzz_stubs.c"
VIDEO_SRCS="$V/VideoDepacketizer.c $V/RtpVideoQueue.c $DEPACK_SUPPORT"
AUDIO_SRCS="$V/RtpAudioQueue.c $DEPACK_SUPPORT"

# Detect a fuzzer runtime by trying to link a trivial target with it.
FUZZER_MODE="standalone"
printf 'int LLVMFuzzerTestOneInput(const unsigned char*b,unsigned long n){return 0;}\n' > "$OUT/probe.c"
if clang -fsanitize=fuzzer,address "$OUT/probe.c" -o "$OUT/probe" 2>/dev/null; then
    FUZZER_MODE="libfuzzer"
fi
rm -f "$OUT/probe.c" "$OUT/probe"

echo "== fuzz mode: $FUZZER_MODE, ${SECONDS_PER_TARGET}s per target =="

STATUS=0

run_target() {
    name="$1"; harness="$2"; srcs="$3"
    bin="$OUT/fuzz_$name"
    seeds="Fuzz/seeds/$name"
    log="$OUT/$name.log"

    echo "== building $name =="
    if [ "$FUZZER_MODE" = "libfuzzer" ]; then
        clang -fsanitize=fuzzer,address $COMMON_CFLAGS "$harness" $srcs -o "$bin"
    else
        clang -fsanitize=address $COMMON_CFLAGS \
            "$harness" Fuzz/StandaloneFuzzDriver.c $srcs -o "$bin"
    fi

    echo "== fuzzing $name (${SECONDS_PER_TARGET}s) =="
    # abort_on_error so ASan stops the process on the first fault; the driver
    # (or libFuzzer) surfaces it. A crash here is a finding, not a script error,
    # so a nonzero exit is recorded and reporting continues to the next target.
    rc=0
    if [ "$FUZZER_MODE" = "libfuzzer" ]; then
        ASAN_OPTIONS=abort_on_error=1:detect_leaks=0 \
            "$bin" -max_total_time="$SECONDS_PER_TARGET" -print_final_stats=1 \
            "$OUT/corpus_$name" "$seeds" > "$log" 2>&1 || rc=$?
    else
        FUZZ_SECONDS="$SECONDS_PER_TARGET" \
        ASAN_OPTIONS=abort_on_error=1:detect_leaks=0 \
            "$bin" "$seeds" > "$log" 2>&1 || rc=$?
    fi

    if [ "$rc" -ne 0 ]; then
        echo "!! $name: FINDING (exit $rc). ASan report:"
        grep -E "ERROR|SUMMARY|#[0-9]|assert" "$log" | head -20 || cat "$log"
        echo "   full log: $log"
        STATUS=1
    else
        tail -1 "$log"
        echo "   $name: no crash"
    fi
}

run_target rtsp  Fuzz/fuzz_rtsp.c  "$RTSP_SRCS"
run_target video Fuzz/fuzz_video.c "$VIDEO_SRCS"
run_target audio Fuzz/fuzz_audio.c "$AUDIO_SRCS"

echo "== fuzz: done (status $STATUS; nonzero means at least one target found a crash) =="
exit "$STATUS"
