#ifndef CSERVAL_LOG_H
#define CSERVAL_LOG_H

#include <stdbool.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

/// Bridges moonlight-common-c's logger to Swift.
///
/// The core's `logMessage` callback is a C variadic function, which Swift
/// cannot implement. This formats the varargs into a buffer and hands Swift a
/// plain string. Without it the core's default logger discards every line.
void ServalLogSetSink(void (*sink)(const char *message));

/// With verbose off (Advanced Profiling off), stage bookkeeping, port lines
/// and the per-frame loss-recovery lines are dropped before formatting, and a
/// stage that fails is printed on one line with its result.
void ServalLogSetVerbose(bool verbose);

/// Cumulative counts of the core's loss-recovery lines since the last reset,
/// kept whatever the log level: unrecoverable frames, reference-frame
/// invalidation requests, and keyframe (IDR) requests.
void ServalLogRecoveryCounters(unsigned *unrecoverableFrames,
                               unsigned *frameInvalidations,
                               unsigned *keyframeRequests);
void ServalLogResetRecoveryCounters(void);

void ServalLogMessage(const char *format, ...) __attribute__((format(printf, 1, 2)));

/// ``ServalLogMessage`` as a function pointer. Swift can call a C variadic
/// function but can't take its address, so C hands the pointer back for
/// `CONNECTION_LISTENER_CALLBACKS.logMessage`.
typedef void (*ServalLogFunction)(const char *format, ...);
ServalLogFunction ServalLogMessageFunction(void);

#ifdef __APPLE__
#include <CoreVideo/CVDisplayLink.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/// CoreVideo's display link fires on its own high-priority thread with Mach
/// host-time stamps and needs no NSWindow or main-runloop turn. Kept behind C
/// inlines so Swift does not warn at each call site.
static inline CVReturn ServalDisplayLinkCreateWithCGDisplay(
    CGDirectDisplayID displayID,
    CV_RETURNS_RETAINED_PARAMETER CVDisplayLinkRef _Nullable * _Nonnull displayLinkOut) {
    return CVDisplayLinkCreateWithCGDisplay(displayID, displayLinkOut);
}

static inline CVReturn ServalDisplayLinkCreateWithActiveCGDisplays(
    CV_RETURNS_RETAINED_PARAMETER CVDisplayLinkRef _Nullable * _Nonnull displayLinkOut) {
    return CVDisplayLinkCreateWithActiveCGDisplays(displayLinkOut);
}

static inline CVReturn ServalDisplayLinkSetOutputCallback(
    CVDisplayLinkRef _Nonnull displayLink,
    CVDisplayLinkOutputCallback _Nonnull callback,
    void * _Nullable userInfo) {
    return CVDisplayLinkSetOutputCallback(displayLink, callback, userInfo);
}

static inline CVReturn ServalDisplayLinkStart(CVDisplayLinkRef _Nonnull displayLink) {
    return CVDisplayLinkStart(displayLink);
}

static inline CVReturn ServalDisplayLinkStop(CVDisplayLinkRef _Nonnull displayLink) {
    return CVDisplayLinkStop(displayLink);
}

#ifdef __OBJC__
#import <AVFoundation/AVFoundation.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

/// `AVSampleBufferVideoRenderer.h` marks direct `-enqueueSampleBuffer:`,
/// `-flush`, `-status`, and `-error` deprecated under `#if defined(__swift__)`
/// to steer synchronizer-timed playback to `sampleBufferReceiver(adding:)`,
/// while its own header note advises against combining a render synchronizer
/// with `kCMSampleAttachmentKey_DisplayImmediately`. Our display-link presenter
/// paces one `DisplayImmediately` frame per v-sync without a synchronizer, so
/// these inline wrappers call the non-deprecated Objective-C methods directly.
static inline void ServalVideoRendererFlush(AVSampleBufferVideoRenderer * _Nonnull renderer) {
    [renderer flush];
}

static inline void ServalVideoRendererEnqueue(AVSampleBufferVideoRenderer * _Nonnull renderer,
                                              CMSampleBufferRef _Nonnull sample) {
    [renderer enqueueSampleBuffer:sample];
}

static inline bool ServalVideoRendererFailed(AVSampleBufferVideoRenderer * _Nonnull renderer,
                                             NSError * _Nullable __autoreleasing * _Nullable errorOut) {
    if (renderer.status != AVQueuedSampleBufferRenderingStatusFailed) {
        return false;
    }
    if (errorOut != NULL) {
        *errorOut = renderer.error;
    }
    return true;
}

/// Swift keeps `CALayer` on the main actor. Core Animation takes an explicit
/// transaction from any thread, and the presentation queue has no run loop to
/// commit an implicit one, so it's flushed here.
static inline void ServalLayerShowSurface(CALayer * _Nonnull layer, IOSurfaceRef _Nullable surface) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contents = (__bridge id)surface;
    [CATransaction commit];
    [CATransaction flush];
}
#endif

#endif

#pragma clang diagnostic pop

#endif
