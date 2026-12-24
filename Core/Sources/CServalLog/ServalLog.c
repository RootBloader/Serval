#include "include/CServalLog.h"

#include <stdarg.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

/// Set once during connection setup and cleared on teardown. The core logs
/// from several of its own threads, so the sink must be safe to call from any
/// of them; the Swift side only enqueues. Atomic because Swift sets and clears
/// it on one thread while the core's threads read it on every log line.
static _Atomic(void (*)(const char *message)) gServalLogSink = NULL;

static atomic_bool gVerbose = false;
static atomic_uint gUnrecoverableFrames = 0;
static atomic_uint gFrameInvalidations = 0;
static atomic_uint gKeyframeRequests = 0;

/// A stage line ("Starting RTSP handshake...") held until the same thread
/// says how the stage went, so a quiet log can drop "done" pairs and still
/// print "Starting RTSP handshake... failed: 5" as one line.
static _Thread_local char gPendingStage[160];
static _Thread_local bool gHasPendingStage = false;

void ServalLogSetSink(void (*sink)(const char *message)) {
    atomic_store_explicit(&gServalLogSink, sink, memory_order_release);
}

void ServalLogSetVerbose(bool verbose) {
    atomic_store_explicit(&gVerbose, verbose, memory_order_relaxed);
}

void ServalLogRecoveryCounters(unsigned *unrecoverableFrames,
                               unsigned *frameInvalidations,
                               unsigned *keyframeRequests) {
    *unrecoverableFrames = atomic_load_explicit(&gUnrecoverableFrames, memory_order_relaxed);
    *frameInvalidations = atomic_load_explicit(&gFrameInvalidations, memory_order_relaxed);
    *keyframeRequests = atomic_load_explicit(&gKeyframeRequests, memory_order_relaxed);
}

void ServalLogResetRecoveryCounters(void) {
    atomic_store_explicit(&gUnrecoverableFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gFrameInvalidations, 0, memory_order_relaxed);
    atomic_store_explicit(&gKeyframeRequests, 0, memory_order_relaxed);
}

static bool hasPrefix(const char *text, const char *prefix) {
    return strncmp(text, prefix, strlen(prefix)) == 0;
}

/// Counts the video-recovery lines whatever the log level, so the app can
/// write one line per loss episode instead of the core's hundreds.
static void countRecovery(const char *format) {
    if (hasPrefix(format, "Unrecoverable frame ")) {
        atomic_fetch_add_explicit(&gUnrecoverableFrames, 1, memory_order_relaxed);
    } else if (hasPrefix(format, "Invalidate reference frame request sent")) {
        atomic_fetch_add_explicit(&gFrameInvalidations, 1, memory_order_relaxed);
    } else if (hasPrefix(format, "Requesting IDR frame")) {
        atomic_fetch_add_explicit(&gKeyframeRequests, 1, memory_order_relaxed);
    }
}

/// Lines only Advanced Profiling keeps: connection bookkeeping that says
/// nothing when it goes right. Failures, first packets, termination reasons
/// and control-stream silence always pass.
static bool isQuiet(const char *format) {
    static const char *const exact[] = {
        "done\n",
        "RTSP port: %u\n",
        "Audio port: %u\n",
        "Video port: %u\n",
        "Control port: %u\n",
        "Selected receive buffer size: %d\n",
        "Actual receive buffer size: %d\n",
        "Initial audio resync period: %d milliseconds\n",
    };
    for (size_t i = 0; i < sizeof(exact) / sizeof(exact[0]); i++) {
        if (strcmp(format, exact[i]) == 0) {
            return true;
        }
    }
    return false;
}

/// The per-frame loss-recovery lines, up to 247 in one second. Never logged:
/// most come from the thread that receives packets, which can't afford to
/// format text while it's behind. The counters carry them instead.
static bool isRecoveryChatter(const char *format) {
    static const char *const prefixes[] = {
        "Requesting IDR frame on behalf of",
        "IDR frame request sent",
        "Waiting for IDR frame",
        "Waiting for RFI frame",
        "Invalidate reference frame request sent",
        "Sending RFI request for unrecoverable frame",
        "Sending speculative RFI request",
        "Next post-invalidation frame is",
        "Unrecoverable frame ",
        "Entering speculative RFI mode",
        "Leaving speculative RFI mode",
        "Recovered ",
    };
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        if (hasPrefix(format, prefixes[i])) {
            return true;
        }
    }
    return false;
}

static bool isStage(const char *format) {
    size_t length = strlen(format);
    return length >= 3 && strcmp(format + length - 3, "...") == 0;
}

void ServalLogMessage(const char *format, ...) {
    void (*sink)(const char *message) =
        atomic_load_explicit(&gServalLogSink, memory_order_acquire);
    if (sink == NULL) {
        return;
    }
    countRecovery(format);
    if (isRecoveryChatter(format)) {
        return;
    }

    const bool verbose = atomic_load_explicit(&gVerbose, memory_order_relaxed);
    if (!verbose) {
        if (isStage(format)) {
            va_list arguments;
            va_start(arguments, format);
            vsnprintf(gPendingStage, sizeof(gPendingStage), format, arguments);
            va_end(arguments);
            gHasPendingStage = true;
            return;
        }
        if (gHasPendingStage && strcmp(format, "done\n") == 0) {
            gHasPendingStage = false;
            return;
        }
        // A quiet line inside a stage (the port numbers RTSP reports) is
        // dropped and the stage stays pending for its result.
        if (isQuiet(format)) {
            return;
        }
    }

    // Stack buffer: this is called on the core's connection threads, and a
    // logger that allocates changes the timing of what it observes. The
    // core's lines are short; a truncated tail beats a malloc per message.
    char buffer[1024];
    size_t used = 0;
    if (gHasPendingStage) {
        used = (size_t)snprintf(buffer, sizeof(buffer), "%s ", gPendingStage);
        if (used >= sizeof(buffer)) {
            used = sizeof(buffer) - 1;
        }
        gHasPendingStage = false;
    }
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(buffer + used, sizeof(buffer) - used, format, arguments);
    va_end(arguments);

    sink(buffer);
}

ServalLogFunction ServalLogMessageFunction(void) {
    return ServalLogMessage;
}
