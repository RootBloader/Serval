import AVFoundation
import CMoonlight
import CServalLog
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Synchronization
import VideoToolbox
import os

/// Hardware decode through VideoToolbox onto a Core Animation layer.
///
/// A frame goes: Annex B buffers from the C core, length-prefixed into one
/// `CMSampleBuffer`, through a `VTDecompressionSession` into a `CVPixelBuffer`,
/// then onto ``displayLayer`` at the target display's next `CVDisplayLink`
/// callback. The displayed sample carries the Mac host time at that instant,
/// invalid duration, and a `DisplayImmediately` attachment. The display-link
/// gate paces the stream; the attachment prevents AVFoundation from scheduling
/// that already-paced frame a second time. The host's RTP timestamp reaches the
/// decoder but never becomes a second playback clock in the compositor.
///
/// ### Threading
///
/// `setup`, `start`, `stop`, `cleanup` and `submit` all run synchronously on
/// threads the C core owns, and `submit` runs on its decoder thread once per
/// frame. None of them block on another thread, await, or hop to an actor:
/// the buffers `submit` is given die when it returns, so anything that waited
/// would be reading freed memory by the time it woke, and anything that
/// scheduled would put its delay on every frame of the stream. Decode is
/// asynchronous; its callback retains the decoded pixel buffer in a bounded
/// three-frame presentation queue and returns without waiting for v-sync.
///
/// The only unbounded-looking allocation on that path is the one buffer a
/// frame's converted bitstream needs, which is bounded by the frame.
///
/// Everything that has to happen on the main thread, chiefly putting
/// ``displayLayer`` into a view and laying it out, belongs to the caller.
public final class VideoToolboxRenderer: VideoRenderer {
    /// Pixel dimensions the host actually selected for this stream. These can
    /// differ from the requested size when the host chooses its closest output
    /// mode, and the window must follow this aspect ratio rather than the
    /// request that produced it.
    public struct Dimensions: Sendable, Equatable {
        public let width: Int
        public let height: Int
    }

    public var negotiatedDimensions: Dimensions? {
        dimensions.withLock { $0 }
    }

    /// The formats this renderer accepts. A caller building
    /// ``StreamSettings/supportedVideoFormats`` intersects the host's list with
    /// this one, otherwise the host may negotiate something `setup` refuses and
    /// the connection fails late instead of early.
    ///
    /// H.264 High, HEVC Main, and HEVC Main10 for HDR, always. AV1 Main and
    /// Main10 join them only where this Mac has a hardware AV1 decoder, which is
    /// the M3 generation and later; older Macs have no software fallback worth
    /// offering at streaming resolutions, so advertising AV1 there would
    /// negotiate a format that cannot decode. Asking VideoToolbox directly
    /// rather than reading the chip name keeps the answer right on hardware this
    /// was never tested on. The codec *order* (AV1 ahead of HEVC ahead of
    /// H.264) is the C core's to pick from this set; see `RtspConnection.c`.
    ///
    /// The 4:4:4 profiles join here, gated per codec family the same
    /// way AV1 is. Each is one ``VideoCodec/init(format:)`` maps and
    /// ``makeSession`` has a 4:4:4 pixel format for, so a negotiated 4:4:4
    /// format sets up rather than failing late; they are offered to a host only
    /// when the per-host 4:4:4 opt-in is on (see ``VideoFormatNegotiation``).
    ///
    /// The gate is the coarsest one VideoToolbox exposes.
    /// `VTIsHardwareDecodeSupported` answers per codec type, not per profile:
    /// there is no API that says whether a given Mac's HEVC or AV1 decoder
    /// handles the 4:4:4 chroma sampling specifically, and a decompression
    /// session builds successfully for a 4:4:4 output pixel format regardless,
    /// because VideoToolbox would pixel-transfer if it had to. So whether each
    /// 4:4:4 profile *decodes* on a given chip is a hardware fact this cannot
    /// read; it has to be checked on real hardware, and any profile that fails
    /// there comes off this list. The per-host opt-in defaults off, so nothing
    /// here changes a stream until a user turns it on for a host that
    /// advertises 4:4:4.
    public static var supportedFormats: VideoFormat {
        var formats: VideoFormat = [.h264, .h265, .h265Main10]
        // HEVC and H.264 hardware decode is a given on every Mac Serval runs on.
        formats.formUnion([.h265Rext8_444, .h265Rext10_444, .h264High8_444])
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
            formats.formUnion([.av1Main8, .av1Main10, .av1High8_444, .av1High10_444])
        }
        return formats
    }

    /// The layer to put on screen. It has no bounds and no superlayer until the
    /// app gives it some, and everything about it other than its contents is
    /// the caller's business, on the main actor where `CALayer` lives.
    ///
    /// `nonisolated(unsafe)` because `CALayer` is not `Sendable` while
    /// ``VideoRenderer`` is. This class configures the layer in `init` on the
    /// main actor. Frames go through ``videoRenderer``, the supported
    /// background-thread sink for this layer. Handing the layer reference out
    /// is what the property is for.
    public var displayLayer: AVSampleBufferDisplayLayer { streamLayer }
    private nonisolated(unsafe) let streamLayer: StreamLayer

    /// The Windows SDR brightness that puts Windows' white on SDR white when
    /// ``exactHDR`` is on.
    public static let exactReferenceWhiteNits = StreamLayer.pqReferenceWhiteNits

    /// The brightest PQ level ``exactHDR`` shows without clipping, on a
    /// display with this much headroom.
    public static func exactPeakNits(headroom: Double) -> Int {
        Int((headroom * Double(exactReferenceWhiteNits)).rounded())
    }

    /// Whether a 10-bit stream bypasses the system's tone curve. SDR frames in
    /// that stream take the same path, so a host that switches between the two
    /// never switches layers.
    private let exactHDR: Bool

    /// Frame counters, cheap enough for a HUD to poll every refresh.
    public var statistics: VideoStatistics { counters.snapshot() }

    /// Starts a new measurement window. Call once per statistics sample so the
    /// means and the maxima describe that interval rather than the session,
    /// and only from the 1 Hz sampler: a faster reader that reset the window
    /// would leave the recorder measuring fragments. A faster reader wants
    /// ``instant`` instead, which never touches the window.
    public func beginStatisticsWindow() { counters.beginWindow() }

    /// The between-samples read for an overlay refreshing faster than the
    /// measurement window: pipeline depth now, the last frame's age now, the
    /// cumulative frame counts, whose deltas between two reads are a short
    /// rolling fps, and the open window's maxima and drop count as they
    /// stand. Relaxed loads only; nothing here writes window state, so
    /// polling this at 4 to 8 Hz changes nothing the 1 Hz sample reports.
    public var instant: VideoInstant {
        counters.instant(inFlightFrames: inFlightFrames)
    }

    /// Whether the frames arriving right now resolve to HDR (Rec. 2020 PQ).
    /// The request (``StreamSettings/requestsHDR``) says what was asked for;
    /// this says what the host is actually sending, which differ when a host
    /// answers an HDR request with SDR frames. Written on the submit thread
    /// when the state changes, read by the statistics sampler; relaxed
    /// because nothing sequences against it.
    public var isStreamingHDR: Bool { hdrStreaming.load(ordering: .relaxed) }

    /// Backs ``isStreamingHDR``. The submit thread owns ``wasHDR``; this
    /// atomic is the copy other threads may read.
    private let hdrStreaming = Atomic<Bool>(false)

    /// The layer's current frame sink. Moonlight uses the display layer's
    /// legacy enqueue method; macOS 15 redirects that method here and names
    /// this object as its replacement. The two paths feed the same layer, but
    /// this API remains synchronous and supported from the presentation queue.
    private nonisolated(unsafe) let videoRenderer: AVSampleBufferVideoRenderer

    /// Holds at most three decoded frames until the target display's next
    /// v-sync, then builds and enqueues one display sample on its own queue.
    /// VideoToolbox's output callback never waits for the display.
    private let presenter: DisplayLinkPresenter
    /// Cross-thread handoff for the one first-frame notification per start.
    private let firstFrameSignal: FirstFrameSignal

    /// Describes the decoder's output rather than its input, and is rebuilt
    /// only when the pixel buffers stop matching it. Without the cache every
    /// frame would allocate one.
    ///
    /// `nonisolated(unsafe)` because it is touched only from VideoToolbox's
    /// output callback, and the session serializes those callbacks, so it is
    /// single-threaded even though decode is asynchronous. `setup` and
    /// `cleanup` also clear it, which is safe because the core never overlaps
    /// them with a stream and `invalidateSession` waits out in-flight frames
    /// first.
    private nonisolated(unsafe) var presentedFormatDescription: CMVideoFormatDescription?
    /// Moonlight-Qt supplies a concrete CG color space in addition to the three
    /// CoreVideo color attachments. Cached because CGColorSpace is immutable
    /// and the frame callback must not allocate one at frame rate.
    private nonisolated(unsafe) var presentedColorimetry: Colorimetry?
    private nonisolated(unsafe) var presentedColorSpace: CGColorSpace?

    /// The colorimetry of the frame currently being submitted, written just
    /// before `VTDecompressionSessionDecodeFrame` and snapshotted into that
    /// frame's ``FrameContext``, which is how it reaches the asynchronous
    /// output callback. Submit thread only, which is why it needs no lock.
    private nonisolated(unsafe) var pendingColorimetry: Colorimetry = .rec709

    /// The host's HDR metadata, refreshed when the host pushes an HDR-mode
    /// change over the control stream (``hdrModeDidChange``) or, at most once a
    /// second, while the stream is HDR and none has validated yet or the last
    /// read was rejected. Held across frames otherwise. Nil
    /// when the current frame is SDR or no valid reading has landed. A read
    /// that fails validation (zero mastering luminance mid-transition) never
    /// overwrites a good value here. Submit thread only; frames carry their
    /// own copy in ``FrameContext``.
    private nonisolated(unsafe) var hdrMetadata: HDRMetadata.Blobs?
    /// When the last mastering-metadata read was attempted, whether or not it
    /// produced a blob. Zero means none has been attempted since the stream
    /// entered HDR.
    ///
    /// Retries are paced from this rather than from `hdrMetadata == nil`. A
    /// host that never populates mastering luminance never yields a blob (see
    /// ``VideoColorimetry``, which rejects a zero-luminance reading and treats
    /// that as a supported case), so keying the retry off the missing value
    /// re-read the host metadata and wrote a persisted `os_log` line on every
    /// single HDR frame for the life of the stream. Submit thread only.
    private nonisolated(unsafe) var hdrMetadataReadAtNanoseconds: UInt64 = 0
    /// Rejected reads since the last accepted one, so `HDR-M02` is logged once
    /// per run of rejections rather than on every one-second retry. Submit
    /// thread only.
    private nonisolated(unsafe) var hdrMetadataRejections = 0
    /// Whether the previous frame was HDR. Submit thread only. Still tracked
    /// for the HDR-streaming atomic below, no longer the metadata trigger.
    private nonisolated(unsafe) var wasHDR = false
    /// The core's raw `hdrActive` bit on the previous frame, tracked only so
    /// the colour tape can tell a host that stopped sending HDR from a stream
    /// whose depth never allowed it. Submit thread only.
    private nonisolated(unsafe) var wasHDRBit = false

    /// Set from the control-stream thread when the host pushes `setHdrMode`,
    /// consumed on the submit thread. That push is the one moment the host's
    /// Refresh HDR metadata once it can be read safely. Relaxed ordering
    /// can delay the refresh by at most one frame.
    private let hdrMetadataRefreshPending = Atomic<Bool>(false)

    /// How long an unsuccessful mastering-metadata read waits before it is
    /// tried again. Bounded rather than one-shot because a host can populate
    /// its luminance values after the stream has already gone HDR; one read a
    /// second picks that up without the per-frame cost.
    private static let hdrMetadataRetryNanoseconds: UInt64 = 1_000_000_000


    /// The range the negotiated stream should make the layer report. Serval no
    /// longer writes the layer's dynamic-range property; like Moonlight-Qt it
    /// lets the PQ CG color space and buffer attachments drive that state.
    /// Keeping the expected value lets Advanced Profiling detect a mismatch.
    private nonisolated(unsafe) var layerWantsEDR = false

    private let state = Mutex(State())
    private let dimensions = Mutex<Dimensions?>(nil)
    private let counters: VideoCounters
    /// Every transition on the colour path, recorded where it happens. See
    /// ``ColorTape``: the 1 Hz statistics tape cannot see a signal that
    /// alternates between its samples, which is exactly the shape of the
    /// defect this exists to identify.
    private let colorTape: ColorTape
    /// Reads a fixed, sparse grid from selected decoded HDR frames on its own
    /// bounded queue. Off unless Advanced Profiling enables the colour tape.
    private let lumaProbe: DecodedLumaProbe

    /// The last second of colour-path transitions, reset each call. Drained by
    /// the 1 Hz statistics sampler and nowhere else.
    public func takeColorSample() -> ColorSample { colorTape.take() }

    /// Turns on the instruments that exist only for Advanced Profiling: the
    /// colour transition ring, decoded-luma probe, and CVDisplayLink timing.
    public func setAdvancedProfilingEnabled(_ on: Bool) {
        colorTape.setRecordsEvents(on)
        lumaProbe.setEnabled(on)
        presenter.setRecordsCVTiming(on)
    }

    /// What the display layer's dynamic range reads as right now, as opposed
    /// to what this client last asked for. Main thread, because it touches the
    /// layer. A value that disagrees with ``layerWantsEDR`` means something
    /// outside this client moved it.
    ///
    /// This only became a real comparison once ``applyLayerDynamicRange()``
    /// started writing the property. Before that both branches were constants:
    /// the macOS 26 branch read AVFoundation's `.high` default and so was
    /// always true, reporting a mismatch on every 8-bit stream, and the older
    /// branch read a property nothing in this client ever set and so was
    /// always false.
    @MainActor public var layerIsExtendedRange: Bool {
        displayLayer.preferredDynamicRange != .standard
    }

    /// What the negotiated format says the layer should report after it sees
    /// the frame's color space, for comparison against ``layerIsExtendedRange``.
    public var layerExpectedExtendedRange: Bool { layerWantsEDR }

    // MARK: Asynchronous pipeline flags
    //
    // With CAPABILITY_DIRECT_SUBMIT, `submit` runs on the core's receive
    // thread and must never block on a decode, so frames go to VideoToolbox
    // asynchronously and these atomics are how the callback reports back.

    /// Frames handed to VideoToolbox whose output callback has not finished.
    /// The seatbelt: past ``Self/maxInFlightFrames`` new frames are refused
    /// with a request for an IDR, so a stall converts to one visible refresh
    /// instead of a growing queue of stale frames the player feels as lag.
    private let inFlight = Atomic<Int>(0)
    /// Set by the decode callback or presenter when a frame failure broke the
    /// usable output chain. The next `submit` returns false once, which the
    /// bridge turns into DR_NEED_IDR.
    private let presentationRecovery: PresentationRecovery
    /// Set by the callback on a session-fatal status; the next `submit`
    /// invalidates under the state lock, because the callback must not take
    /// that lock itself.
    private let invalidatePending = Atomic<Bool>(false)

    /// Three frames caps the worst-case standing backlog at 12.5 ms at 240 fps,
    /// against 16.7 ms at four. That backlog is felt as aim lag that "catches
    /// up" when the mouse stops (queue 9-11 at the 95th percentile while
    /// panning, tail past 40 ms). Two would cap it tighter still, at 8.3 ms,
    /// but was rejected: the async decoder needs standing depth to keep
    /// hardware decode saturated, and a ceiling of two risks starving that
    /// pipeline, trading a shorter backlog for lost throughput and more IDR
    /// hitches. Three is the smaller of the two safe steps down from four.
    ///
    /// Public because the overlay shows the window's worst depth against this
    /// ceiling; a bare depth number says nothing about how close a refusal is.
    public static let maxInFlightFrames = 3

    /// The deepest renderer stage right now. Decode and presentation are
    /// bounded independently, so the larger of them is the stage currently
    /// holding the stream back. In particular this exposes decoded frames
    /// waiting for v-sync instead of letting the overlay report 0/3 while the
    /// presenter is carrying two stale pictures.
    public var inFlightFrames: Int {
        max(inFlight.load(ordering: .relaxed), presenter.pendingFrames)
    }
    /// Points of interest for Instruments around submit, decode handoff, and
    /// output-callback work before presentation pacing.
    private let signposter = OSSignposter(
        logger: Logger(subsystem: "com.rootbloader.serval",
                       category: OSLog.Category.pointsOfInterest.rawValue))

    /// Everything the decode path mutates, under one lock.
    ///
    /// `submit` holds it for the whole input-frame handoff. That costs nothing:
    /// the core calls `submit` from one thread, and the only other users are the
    /// lifecycle methods, which the core does not overlap with it. The
    /// asynchronous VideoToolbox output callback must not take this lock.
    private struct State {
        var codec: VideoCodec?
        var parameterSets = ParameterSets()
        var formatDescription: CMVideoFormatDescription?
        var session: VTDecompressionSession?
        /// One frame's worth of time at the negotiated refresh rate, carried on
        /// the compressed sample handed into VideoToolbox. Output presentation
        /// deliberately replaces it with Moonlight's invalid duration.
        var frameDuration: CMTime = .invalid

        mutating func invalidateSession() {
            if let session {
                // Frames are in flight asynchronously; let their callbacks
                // finish so every FrameContext is released and the in-flight
                // count settles before the session that owns them goes away.
                VTDecompressionSessionWaitForAsynchronousFrames(session)
                VTDecompressionSessionInvalidate(session)
            }
            session = nil
        }
    }

    /// Main actor because it builds a `CALayer`, which is where `CALayer`
    /// belongs. Nothing else here needs it, and nothing on the frame path
    /// touches the layer itself.
    @MainActor
    public init(vSyncEnabled: Bool = false, exactHDR: Bool = false) {
        self.exactHDR = exactHDR
        let tape = ColorTape()
        colorTape = tape
        lumaProbe = DecodedLumaProbe(tape: tape)
        let layer = StreamLayer.make()
        layer.videoGravity = .resizeAspect
        // Decoded video is opaque by construction, and `CALayer` defaults this
        // to false, so the compositor was told every frame might carry alpha and
        // blended a surface that never has any. Fullscreen can sidestep the cost
        // by handing the layer straight to the display, but a windowed stream is
        // composited with the rest of the desktop and pays it on every frame.
        layer.isOpaque = true
        streamLayer = layer
        let renderer = layer.sampleBufferRenderer
        videoRenderer = renderer
        let counters = VideoCounters()
        self.counters = counters
        let recovery = PresentationRecovery()
        presentationRecovery = recovery
        let firstFrameSignal = FirstFrameSignal()
        self.firstFrameSignal = firstFrameSignal
        presenter = DisplayLinkPresenter(renderer: renderer,
                                         exact: ExactPresenter(layer: layer.exact),
                                         counters: counters,
                                         recovery: recovery,
                                         colorTape: tape,
                                         vSyncEnabled: vSyncEnabled,
                                         firstFramePresented: {
                                             firstFrameSignal.fire()
                                         })
    }

    deinit {
        // The session holds an unretained pointer back here for its output
        // callback, so it must not outlive this object.
        state.withLock { $0.invalidateSession() }
    }

    // MARK: - Lifecycle

    public func setup(format: VideoFormat, width: Int, height: Int, refreshRate: Int) -> Bool {
        guard let codec = VideoCodec(format: format), width > 0, height > 0 else { return false }
        dimensions.withLock { $0 = Dimensions(width: width, height: height) }
        state.withLock { state in
            state.invalidateSession()
            state.codec = codec
            state.parameterSets = ParameterSets()
            state.formatDescription = nil
            // A refresh rate of zero means the host never said; leaving the
            // duration invalid tells the display layer to hold each frame until
            // the next one is due rather than to invent a length for it.
            state.frameDuration = refreshRate > 0
                ? CMTime(value: 1, timescale: CMTimeScale(refreshRate))
                : .invalid
        }
        presentedFormatDescription = nil
        presentedColorimetry = nil
        presentedColorSpace = nil
        presentationRecovery.needsIDR.store(false, ordering: .releasing)
        // Anchored here rather than at the first frame, so the tape's stamps
        // cover the opening transitions too: the dim-open case happens before
        // any of them.
        colorTape.begin(atNanoseconds: monotonicNanoseconds())
        lumaProbe.beginSession()
        resetColorimetry()
        layerWantsEDR = codec.bitDepth >= 10
        presenter.setExact(exactHDR && layerWantsEDR)
        applyLayerDynamicRange()
        return true
    }

    /// Says out loud what dynamic range this stream needs, rather than
    /// inheriting whatever AVFoundation defaults to.
    ///
    /// Moonlight-Qt does not write it, and the decoded buffer's PQ colour space
    /// opts the layer in by itself, but leaving it alone is not neutral.
    /// Measured on macOS 26: a freshly allocated `AVSampleBufferDisplayLayer`
    /// reports `.high` — unlike a plain `CALayer`, which reports `.standard` —
    /// so an 8-bit SDR stream would inherit an HDR opt-in nobody asked for. EDR
    /// mode is screen-global, stated in `CAMetalLayer.h`: "If any rendering
    /// context on the screen has this enabled, all content will be clamped to
    /// its NSScreen's maximumExtendedDynamicRangeColorComponentValue rather
    /// than 1.0." So an SDR stream would change how every other app on that
    /// display renders.
    ///
    /// `.high` rather than `.constrainedHigh` for the HDR case: the constrained
    /// value exists to dim a layer so it coexists politely with other
    /// composited content, which is the opposite of what a stream wants, and
    /// the header names a fullscreen layer as the case for setting `.high`
    /// explicitly.
    ///
    /// Committed on the main thread, for the reason the earlier EDR opt-in was
    /// fixed for: a Core Animation write from a thread with no runloop sits in
    /// a transaction nothing commits, so the change never reaches the screen.
    /// `setup` runs on the core's thread, and this happens once per stream, so
    /// the hop costs nothing.
    private func applyLayerDynamicRange() {
        let wantsEDR = layerWantsEDR
        let showsExact = exactHDR && wantsEDR
        nonisolated(unsafe) let layer = streamLayer
        let apply: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                layer.preferredDynamicRange = wantsEDR ? .high : .standard
                layer.exact.isHidden = !showsExact
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    public func start() {
        // Clear any failed state left by the prior use of this layer before the
        // first new frame is enqueued, then begin target-display pacing.
        ServalVideoRendererFlush(videoRenderer)
        presenter.start()
    }

    public func stop() {
        presenter.stop()
    }

    public func cleanup() {
        dimensions.withLock { $0 = nil }
        lumaProbe.endSession()
        presenter.stop()
        state.withLock { state in
            state.invalidateSession()
            state.codec = nil
            state.parameterSets = ParameterSets()
            state.formatDescription = nil
        }
        presentedFormatDescription = nil
        presentedColorimetry = nil
        presentedColorSpace = nil
        presentationRecovery.needsIDR.store(false, ordering: .releasing)
        resetColorimetry()
        layerWantsEDR = false
        ServalVideoRendererFlush(videoRenderer)
    }

    /// Selects the display whose v-sync paces presentation. The view calls
    /// this when it enters a window and whenever that window changes screens.
    /// Zero or nil uses a link spanning all active displays, matching
    /// Moonlight-Qt's fallback for a window not currently on a screen.
    public func setPresentationDisplay(_ displayID: CGDirectDisplayID?) {
        presenter.setDisplay(displayID.flatMap { $0 == 0 ? nil : $0 })
    }

    /// Install the notification used by the window to uncover the video layer.
    /// The callback runs on the presentation queue after the first decoded
    /// frame has been handed to the display renderer.
    public func setFirstFramePresentedHandler(_ handler: @escaping @Sendable () -> Void) {
        firstFrameSignal.setHandler(handler)
    }

    /// Whether the current `start()` has handed a frame to the display layer.
    public var hasPresentedFrameInCurrentSession: Bool {
        presenter.hasPresentedFrame
    }

    /// The host pushed an HDR-mode change over the control stream. Flags the
    /// next HDR frame to refresh the mastering metadata; the actual read
    /// happens on the submit thread where the rest of the colour state lives.
    /// Called from the control-stream callback thread.
    public func hdrModeDidChange() {
        hdrMetadataRefreshPending.store(true, ordering: .relaxed)
        colorTape.note(.hostPush, "host announced an HDR-mode change",
                       atNanoseconds: monotonicNanoseconds())
        ServalLog.event(.hdrHostPush, "host pushed an HDR-mode change (setHdrMode)")
    }

    /// Clears the per-stream colour state. Called from `setup` and `cleanup`.
    ///
    /// Safe without a lock for the same reason ``presentedFormatDescription``
    /// is: the core does not overlap setup or cleanup with frame delivery, and
    /// `invalidateSession` waits out in-flight decodes before either runs. It
    /// is *not* safe because the callers hold ``state`` — they have both
    /// released it by the time this runs.
    private func resetColorimetry() {
        pendingColorimetry = .rec709
        hdrMetadata = nil
        hdrMetadataReadAtNanoseconds = 0
        // Without this a stream that ended mid-rejection leaves a count behind:
        // the next stream's first rejection skips its `HDR-M02` line and its
        // first accepted read reports rejections it never had.
        hdrMetadataRejections = 0
        wasHDR = false
        wasHDRBit = false
        hdrStreaming.store(false, ordering: .relaxed)
    }

    // MARK: - Frames

    public func submit(units: [VideoBuffer], timing: VideoFrameTiming) -> Bool {
        let interval = signposter.beginInterval("submit")
        defer { signposter.endInterval("submit", interval) }

        counters.countSubmitted()

        // The asynchronous pipeline's report from earlier frames, handled
        // before this one is committed. A session-fatal status invalidates
        // here, on the submit thread under the state lock, because the
        // callback thread must not take that lock.
        if invalidatePending.exchange(false, ordering: .acquiringAndReleasing) {
            state.withLock { $0.invalidateSession() }
        }
        // A frame that failed to reach the display corrupted the reference
        // chain; asking for an IDR once is the repair, and dropping this frame
        // costs nothing that was not already lost.
        if presentationRecovery.needsIDR.exchange(false, ordering: .acquiringAndReleasing) {
            counters.countDropped()
            return false
        }
        // The seatbelt: refuse to deepen a pipeline that is not draining.
        // False becomes DR_NEED_IDR at the bridge, which both flushes the
        // stall downstream and repairs the reference chain broken by the
        // refusal.
        if inFlight.load(ordering: .relaxed) >= Self.maxInFlightFrames {
            counters.countDropped()
            return false
        }

        // Accepted means handed to VideoToolbox. A decoded frame is counted
        // when the presenter actually enqueues it; a decode failure is counted
        // by the output callback. A synchronous refusal (nothing decodable, no
        // session, VideoToolbox said no) never reaches either, so it is counted
        // here.
        let accepted = state.withLock { state in
            decode(units: units, timing: timing, state: &state)
        }
        if !accepted {
            counters.countDropped()
        }
        return accepted
    }

    /// Blocks until every frame already handed to VideoToolbox has finished
    /// its output callback and every resulting picture has reached the display
    /// layer. Lifecycle and tests only, never the frame path.
    public func drain() {
        state.withLock { state in
            if let session = state.session {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
        presenter.drain()
    }

    /// One frame, start to finish. Returns whether a picture reached the
    /// display layer; false becomes `DR_NEED_IDR` at the bridge.
    ///
    /// The two codec families diverge in exactly two places: how the frame's
    /// configuration is found (separate NAL units for H.264 and HEVC, a
    /// sequence header buried in the picture data for AV1) and how the picture
    /// bytes are packed into a sample buffer (Annex B rewritten to AVCC/HVCC, or
    /// AV1's OBUs copied through untouched). Both build a ``CMSampleBuffer`` and
    /// hand it to the same session, colour and decode tail below.
    private func decode(units: [VideoBuffer],
                        timing: VideoFrameTiming,
                        state: inout State) -> Bool {
        // No setup, or a format setup refused. There is nothing to decode into
        // and an IDR will not change that, but false is still the honest
        // answer: no picture was produced.
        guard let codec = state.codec else { return false }

        let sample: CMSampleBuffer?
        switch codec.family {
        case .h264, .hevc:
            sample = prepareNALFrame(units: units, timing: timing, codec: codec, state: &state)
        case .av1:
            sample = prepareAV1Frame(units: units, timing: timing, codec: codec, state: &state)
        }
        guard let sample, let session = state.session else { return false }

        // Resolve this frame's colour signalling, and refetch the host's HDR
        // metadata on the transition into HDR. The values are snapshotted into
        // the frame's ``FrameContext`` inside `runDecode`, because the output
        // callback that consumes them now runs after this call returns, on
        // VideoToolbox's own thread.
        prepareColorimetry(codec: codec, timing: timing)

        return runDecode(session: session, sample: sample, timing: timing, state: &state)
    }

    /// Builds the sample buffer for an H.264 or HEVC frame, refreshing the
    /// format description and session when the parameter sets change. Returns
    /// nil when there is nothing decodable yet, which the caller turns into a
    /// request for a keyframe.
    private func prepareNALFrame(units: [VideoBuffer],
                                 timing: VideoFrameTiming,
                                 codec: VideoCodec,
                                 state: inout State) -> CMSampleBuffer? {
        var changed = false
        for unit in units where unit.type != .picture {
            changed = state.parameterSets.ingest(unit.type, bytes: unit.bytes) || changed
        }
        if changed, let description = state.parameterSets.makeFormatDescription(codec: codec) {
            state.formatDescription = description
            // The old session was built around the old description.
            state.invalidateSession()
        }

        // A P-frame that arrives before the first complete IDR has no reference
        // frames and no parameter sets behind it. Asking for a keyframe is the
        // only way out of that.
        guard let formatDescription = ensureSession(codec: codec, state: &state) else { return nil }

        let picture = units.lazy.filter { $0.type == .picture }.map(\.bytes)
        let nalUnits = AnnexB.nalUnits(in: picture)
        guard !nalUnits.isEmpty else { return nil }
        return makeSampleBuffer(nalUnits: nalUnits,
                                picture: picture,
                                formatDescription: formatDescription,
                                timing: timing,
                                duration: state.frameDuration)
    }

    /// Builds the sample buffer for an AV1 frame. The frame's OBUs are copied
    /// verbatim into the sample, since VideoToolbox decodes the low-overhead
    /// bitstream format the host sends as-is; the copy also gives a contiguous
    /// buffer to scan for the sequence header that carries the format
    /// description. Returns nil when there is nothing decodable yet.
    private func prepareAV1Frame(units: [VideoBuffer],
                                 timing: VideoFrameTiming,
                                 codec: VideoCodec,
                                 state: inout State) -> CMSampleBuffer? {
        guard let blockBuffer = makeContiguousBlockBuffer(units: units) else { return nil }

        // Find the sequence header in the frame's own bytes. On a key frame it
        // is there and may have changed; on an inter frame there is none and the
        // held one stands.
        let changed = withBlockBufferBytes(blockBuffer) { bytes in
            state.parameterSets.ingestAV1SequenceHeader(in: bytes)
        } ?? false
        if changed, let description = state.parameterSets.makeFormatDescription(codec: codec) {
            state.formatDescription = description
            state.invalidateSession()
        }

        guard let formatDescription = ensureSession(codec: codec, state: &state) else { return nil }
        return makeSampleBuffer(blockBuffer: blockBuffer,
                                formatDescription: formatDescription,
                                timing: timing,
                                duration: state.frameDuration)
    }

    /// Makes sure a session exists for the current format description, building
    /// one when the last was invalidated. Returns the format description, or nil
    /// when there is none yet or the session could not be built.
    private func ensureSession(codec: VideoCodec, state: inout State) -> CMVideoFormatDescription? {
        guard let formatDescription = state.formatDescription else { return nil }
        if state.session == nil {
            state.session = makeSession(formatDescription: formatDescription, codec: codec)
        }
        return state.session == nil ? nil : formatDescription
    }

    /// Resolves this frame's colour signalling into ``pendingColorimetry`` and,
    /// on the transition into HDR, refetches the host's metadata. The output
    /// callback reads both while decoding on this thread.
    private func prepareColorimetry(codec: VideoCodec, timing: VideoFrameTiming) {
        let colorimetry = Colorimetry.forFrame(codec: codec,
                                               hdrActive: timing.hdrActive,
                                               colorSpaceCode: timing.colorSpaceCode)
        // Measured before anything acts on it. The resolved colorimetry and
        // the core's raw bit are recorded separately because an 8-bit stream
        // never resolves to PQ however the bit moves.
        let now = monotonicNanoseconds()
        colorTape.countFrame(isHDR: colorimetry.isHDR)
        if colorimetry != pendingColorimetry {
            colorTape.note(.tag, "\(self.pendingColorimetry) -> \(colorimetry)", atNanoseconds: now)
        }
        if timing.hdrActive != wasHDRBit {
            colorTape.note(.hdrBit, "\(self.wasHDRBit) -> \(timing.hdrActive) cs=\(timing.colorSpaceCode) depth=\(codec.bitDepth)",
                           atNanoseconds: now)
            wasHDRBit = timing.hdrActive
        }
        if colorimetry.isHDR {
            // Refresh the host's mastering metadata when the host announced an
            // HDR-mode change (the race-free instant), or while we hold no
            // valid reading yet, which covers acquiring it at stream start and
            // retrying past a rejected mid-transition read. A rejected read
            // (nil) keeps the last good value rather than blanking it, so a
            // transient zero-luminance beat never blows the picture out.
            let pushed = hdrMetadataRefreshPending.exchange(false, ordering: .relaxed)
            // A host push is the race-free instant and is always honoured.
            // Otherwise this is a retry, and a retry is paced: a host that will
            // never report mastering luminance must cost one read a second, not
            // one per frame.
            // A rejected read retries even when an older reading is held: the
            // held values describe the host's display before the change, and
            // the log line for a rejection promises the retry.
            let retryDue = (hdrMetadata == nil || hdrMetadataRejections > 0)
                && (hdrMetadataReadAtNanoseconds == 0
                    || now &- hdrMetadataReadAtNanoseconds >= Self.hdrMetadataRetryNanoseconds)
            if pushed || retryDue {
                hdrMetadataReadAtNanoseconds = now
                if let fresh = HDRMetadata.current() {
                    hdrMetadata = fresh
                    colorTape.note(.metadataAccepted,
                                   pushed ? "host push" : "acquire",
                                   atNanoseconds: now)
                    let after = hdrMetadataRejections > 0
                        ? " after \(hdrMetadataRejections) rejected read(s)" : ""
                    hdrMetadataRejections = 0
                    ServalLog.event(.hdrMetadataAccepted,
                                    "HDR metadata refreshed via \(pushed ? "host push" : "acquire")\(after)")
                } else {
                    colorTape.note(.metadataRejected,
                                   "holding \(self.hdrMetadata == nil ? "none" : "previous")",
                                   atNanoseconds: now)
                    hdrMetadataRejections += 1
                    if hdrMetadataRejections == 1 {
                        ServalLog.event(.hdrMetadataRejected,
                                        "HDR metadata read rejected (no valid mastering value), holding \(self.hdrMetadata == nil ? "none" : "previous"); retrying each second")
                    }
                }
            }
        } else {
            hdrMetadata = nil
            // Coming back into HDR reads immediately rather than waiting out
            // whatever was left of the retry interval. The SDR stretch is the
            // one thing likely to have changed the host's mastering values.
            hdrMetadataReadAtNanoseconds = 0
        }
        // One store per transition, not per frame; readers only care which
        // side of the transition the stream is on.
        if colorimetry.isHDR != wasHDR {
            hdrStreaming.store(colorimetry.isHDR, ordering: .relaxed)
        }
        wasHDR = colorimetry.isHDR
        pendingColorimetry = colorimetry
    }

    /// Hands one sample to VideoToolbox asynchronously and reports whether it
    /// was accepted. The output callback tags the decoded buffer and transfers
    /// it, with its ``FrameContext`` timing values, to the presenter. The
    /// presenter records successful enqueue and latency at v-sync. Asynchronous
    /// decode is what makes CAPABILITY_DIRECT_SUBMIT honest: this call runs on
    /// the core's receive thread, and a synchronous 2-to-4 ms decode there
    /// would stall packet reception at 240 fps.
    private func runDecode(session: VTDecompressionSession,
                           sample: CMSampleBuffer,
                           timing: VideoFrameTiming,
                           state: inout State) -> Bool {
        let context = FrameContext(colorimetry: pendingColorimetry,
                                   hdrBlobs: pendingColorimetry.isHDR ? hdrMetadata : nil,
                                   receiveTimeUs: timing.receiveTimeUs,
                                   receptionMilliseconds: timing.receptionMilliseconds,
                                   hostProcessingMilliseconds: timing.hostProcessingMilliseconds)
        let refcon = Unmanaged.passRetained(context).toOpaque()
        // The depth including this frame is the window's candidate maximum.
        // Recorded here, on the grow side, because the callback only ever
        // shrinks the count and can never set a new worst.
        counters.recordInFlight(inFlight.wrappingAdd(1, ordering: .relaxed).newValue)

        // This now times the handoff to VideoToolbox, not the decode itself,
        // which runs concurrently and surfaces in the client latency number
        // instead. A rising value here means the submit path, not the decoder.
        let interval = signposter.beginInterval("decode")
        let began = monotonicNanoseconds()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: refcon,
            infoFlagsOut: nil)
        counters.recordDecode(nanoseconds: monotonicNanoseconds() - began)
        signposter.endInterval("decode", interval)

        if status != noErr {
            // A refused frame may or may not have reached the callback first;
            // `completed` decides who balances the books, exactly once. The
            // dropped counter is not touched here: the false return below is
            // counted once by `submit`, and if the callback won the exchange
            // it already counted the frame itself.
            if !context.completed.exchange(true, ordering: .acquiringAndReleasing) {
                inFlight.wrappingSubtract(1, ordering: .relaxed)
                Unmanaged<FrameContext>.fromOpaque(refcon).release()
            }
            // Bad data is this frame's problem and the next IDR fixes it. A
            // malfunctioning or invalidated session is the session's problem,
            // and no frame fed to it will ever decode, so it goes.
            if Self.isSessionFatal(status) {
                state.invalidateSession()
            }
            return false
        }
        return true
    }

    /// Packs an H.264 or HEVC frame's picture data into the sample buffer
    /// VideoToolbox decodes. The parameter sets are not in it; they are in
    /// `formatDescription`, which is what AVCC and HVCC mean.
    private func makeSampleBuffer<Chunks: Sequence>(nalUnits: [AnnexB.NALUnit],
                                                    picture: Chunks,
                                                    formatDescription: CMVideoFormatDescription,
                                                    timing: VideoFrameTiming,
                                                    duration: CMTime) -> CMSampleBuffer?
    where Chunks.Element == UnsafeRawBufferPointer {
        let byteCount = AnnexB.lengthPrefixedByteCount(of: nalUnits)

        // CoreMedia allocates the block and owns it, so the converted frame is
        // written straight into the buffer that will be decoded rather than
        // into an array that would then have to be copied in.
        guard let blockBuffer = makeBlockBuffer(byteCount: byteCount) else { return nil }

        var data: UnsafeMutablePointer<CChar>?
        var length = 0
        guard CMBlockBufferGetDataPointer(blockBuffer,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &length,
                                          dataPointerOut: &data) == kCMBlockBufferNoErr,
              let data, length >= byteCount else { return nil }
        AnnexB.writeLengthPrefixed(nalUnits,
                                   from: picture,
                                   to: UnsafeMutableRawBufferPointer(start: data, count: byteCount))

        return makeSampleBuffer(blockBuffer: blockBuffer,
                                formatDescription: formatDescription,
                                timing: timing,
                                duration: duration)
    }

    /// Wraps a block buffer that already holds a frame's bytes in the sample
    /// buffer VideoToolbox decodes. Shared by the AVCC/HVCC and AV1 paths, which
    /// differ only in how the block buffer was filled.
    private func makeSampleBuffer(blockBuffer: CMBlockBuffer,
                                  formatDescription: CMVideoFormatDescription,
                                  timing: VideoFrameTiming,
                                  duration: CMTime) -> CMSampleBuffer? {
        // The core's epoch is its first captured frame, which is exactly what a
        // presentation timeline wants: differences between timestamps are the
        // intervals the host captured at.
        var sampleTiming = CMSampleTimingInfo(
            duration: duration,
            // 90 kHz, exactly as the RTP clock sent it. Limelight.h names this
            // API and this timescale on the field itself. Rounding to whole
            // milliseconds first quantised a 16.667 ms interval to 16 and 17.
            presentationTimeStamp: CMTime(value: CMTimeValue(timing.rtpTimestamp), timescale: 90_000),
            decodeTimeStamp: .invalid)
        var size = CMBlockBufferGetDataLength(blockBuffer)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                        dataBuffer: blockBuffer,
                                        formatDescription: formatDescription,
                                        sampleCount: 1,
                                        sampleTimingEntryCount: 1,
                                        sampleTimingArray: &sampleTiming,
                                        sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    /// Copies an AV1 frame's OBUs, spread across the core's packet-sized
    /// buffers, into one contiguous block buffer verbatim. Unlike the NAL path
    /// there is no rewriting: the host's low-overhead bitstream is already what
    /// VideoToolbox decodes.
    private func makeContiguousBlockBuffer(units: [VideoBuffer]) -> CMBlockBuffer? {
        let byteCount = units.reduce(0) { $0 + ($1.type == .picture ? $1.bytes.count : 0) }
        guard byteCount > 0, let blockBuffer = makeBlockBuffer(byteCount: byteCount) else { return nil }

        var data: UnsafeMutablePointer<CChar>?
        var length = 0
        guard CMBlockBufferGetDataPointer(blockBuffer,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &length,
                                          dataPointerOut: &data) == kCMBlockBufferNoErr,
              let data, length >= byteCount else { return nil }

        let destination = UnsafeMutableRawBufferPointer(start: data, count: byteCount)
        var offset = 0
        for unit in units where unit.type == .picture {
            let count = unit.bytes.count
            guard count > 0 else { continue }
            UnsafeMutableRawBufferPointer(rebasing: destination[offset..<offset + count])
                .copyMemory(from: unit.bytes)
            offset += count
        }
        return blockBuffer
    }

    /// A CoreMedia-owned block of `byteCount` bytes, ready to be written into.
    private func makeBlockBuffer(byteCount: Int) -> CMBlockBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                 memoryBlock: nil,
                                                 blockLength: byteCount,
                                                 blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil,
                                                 offsetToData: 0,
                                                 dataLength: byteCount,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &blockBuffer) == kCMBlockBufferNoErr else {
            return nil
        }
        return blockBuffer
    }

    /// Runs `body` over a block buffer's contiguous bytes, or returns nil when
    /// the pointer cannot be taken. The pointer is valid only for the call.
    private func withBlockBufferBytes<Result>(_ blockBuffer: CMBlockBuffer,
                                              _ body: (UnsafeRawBufferPointer) -> Result) -> Result? {
        var data: UnsafeMutablePointer<CChar>?
        var length = 0
        guard CMBlockBufferGetDataPointer(blockBuffer,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &length,
                                          dataPointerOut: &data) == kCMBlockBufferNoErr,
              let data else { return nil }
        return body(UnsafeRawBufferPointer(start: data, count: length))
    }

    private func makeSession(formatDescription: CMVideoFormatDescription,
                             codec: VideoCodec) -> VTDecompressionSession? {
        let specification: [CFString: Any] = [
            // Not a hint on Apple silicon, where there is no software decoder
            // worth falling back to at streaming resolutions.
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let attributes: [CFString: Any] = [
            // What the hardware decoder produces and what the display layer
            // takes without a conversion pass in between: 8-bit 4:2:0 for SDR,
            // P010 for 10-bit HDR. Chosen from the negotiated codec so the
            // decoder never has to convert on the way out.
            kCVPixelBufferPixelFormatTypeKey: codec.pixelFormat,
            // Both keep the frame on the GPU: an IOSurface-backed buffer is
            // handed to the compositor by reference rather than copied.
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: videoToolboxOutput,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())

        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                           formatDescription: formatDescription,
                                           decoderSpecification: specification as CFDictionary,
                                           imageBufferAttributes: attributes as CFDictionary,
                                           outputCallback: &record,
                                           decompressionSessionOut: &session) == noErr,
              let session else { return nil }

        // Tells the decoder that frames are arriving as fast as they will ever
        // arrive, so it should not trade latency for throughput.
        VTSessionSetProperty(session,
                             key: kVTDecompressionPropertyKey_RealTime,
                             value: kCFBooleanTrue)
        return session
    }

    /// Whether `status` says the session or its decoder is gone, as opposed to
    /// one frame being bad. Only the first kind is worth tearing the session
    /// down for; bad data and a missing reference
    /// (`kVTVideoDecoderBadDataErr`, `kVTVideoDecoderReferenceMissingErr`) are
    /// repaired by the next IDR on the same session.
    ///
    /// Without a rebuild every later frame fails the same way and the stream
    /// stays frozen while IDR requests repeat. The set is VTErrors.h's:
    /// invalid session, decoder malfunction, decoder removed, session
    /// malfunction, and decoder callback messaging.
    static func isSessionFatal(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr
            || status == kVTVideoDecoderMalfunctionErr
            || status == kVTVideoDecoderRemovedErr
            || status == kVTSessionMalfunctionErr
            || status == kVTVideoDecoderCallbackMessagingErr
    }

    /// Wraps a decoded picture with its timestamp and hands it to the display
    /// layer. Runs on VideoToolbox's asynchronous output thread; the session
    /// serializes these callbacks, which is why ``presentedFormatDescription``
    /// needs no lock, and it must never take ``state``, which the submit
    /// thread may be holding.
    fileprivate func present(status: OSStatus,
                             infoFlags: VTDecodeInfoFlags,
                             imageBuffer: CVImageBuffer?,
                             context: FrameContext) -> Bool {
        // A session-fatal status is repaired on the next submit, under the
        // lock this thread must not take.
        if Self.isSessionFatal(status) {
            invalidatePending.store(true, ordering: .releasing)
        }
        // `.frameInterrupted` is "decoded successfully but the content was not
        // provided"; VTErrors.h says the buffer may then be NULL or all black
        // pixels. Presenting it would flash a black frame and leave the broken
        // reference chain without an IDR request, so it fails like a drop.
        guard status == noErr, let imageBuffer,
              infoFlags.isDisjoint(with: [.frameDropped, .frameInterrupted]) else { return false }

        let interval = signposter.beginInterval("output")
        defer { signposter.endInterval("output", interval) }

        // Tag the decoded buffer with its colour signalling before anything
        // reads it. GameStream parameter sets often omit VUI colour info, so
        // the decoder leaves the buffer untagged and the display layer would
        // guess; setting it here is what makes limited-range Rec.709 look right
        // and drives HDR when the frame is PQ. Attachments are per-buffer and a
        // new buffer comes out of every decode, so this runs each frame.
        // The layer's dynamic range is not touched here. It is a property of
        // the session, set once in `setup`; a frame only carries its own
        // colour tag. Driving it per frame is what produced the flashing this
        // client has now shipped four fixes for.
        tag(imageBuffer: imageBuffer, colorimetry: context.colorimetry, hdrBlobs: context.hdrBlobs)
        lumaProbe.observe(imageBuffer: imageBuffer,
                          isHDR: context.colorimetry.isHDR,
                          atNanoseconds: monotonicNanoseconds())

        if presentedFormatDescription.map({
            !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: imageBuffer)
        }) ?? true {
            var description: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: imageBuffer,
                formatDescriptionOut: &description) == noErr else { return false }
            presentedFormatDescription = description
        }
        guard let description = presentedFormatDescription else { return false }

        return presenter.submit(imageBuffer: imageBuffer,
                                formatDescription: description,
                                receiveTimeUs: context.receiveTimeUs,
                                receptionMilliseconds: context.receptionMilliseconds,
                                hostProcessingMilliseconds: context.hostProcessingMilliseconds)
    }

    /// The end of VideoToolbox's part of one frame's life. A successful output
    /// now belongs to the presenter, which records it at the real layer
    /// enqueue. A failed output repairs its decode chain here.
    fileprivate func finish(presented: Bool) {
        if !presented {
            counters.countDropped()
            // The picture chain is broken from here until an IDR arrives; the
            // next submit turns this into DR_NEED_IDR.
            presentationRecovery.needsIDR.store(true, ordering: .releasing)
        }
        inFlight.wrappingSubtract(1, ordering: .relaxed)
    }

    /// Attaches colour primaries, transfer function and matrix to a decoded
    /// buffer, plus the host's HDR mastering-display and content-light metadata
    /// when the frame is HDR. Runs on the output-callback thread; every value
    /// it writes arrives through the frame's own ``FrameContext``.
    private func tag(imageBuffer: CVImageBuffer, colorimetry: Colorimetry,
                     hdrBlobs: HDRMetadata.Blobs?) {
        // VideoToolbox can attach a pixel aspect ratio derived from the host's
        // coded size. Moonlight-Qt removes it so the stream keeps the geometry
        // selected by the client rather than being rescaled a second time.
        CVBufferRemoveAttachment(imageBuffer, kCVImageBufferPixelAspectRatioKey)

        CVBufferSetAttachment(imageBuffer, kCVImageBufferColorPrimariesKey,
                              colorimetry.colorPrimaries, .shouldPropagate)
        CVBufferSetAttachment(imageBuffer, kCVImageBufferTransferFunctionKey,
                              colorimetry.transferFunction, .shouldPropagate)
        CVBufferSetAttachment(imageBuffer, kCVImageBufferYCbCrMatrixKey,
                              colorimetry.yCbCrMatrix, .shouldPropagate)

        if presentedColorimetry != colorimetry {
            presentedColorimetry = colorimetry
            presentedColorSpace = CGColorSpace(name: colorimetry.cgColorSpaceName)
        }
        if let presentedColorSpace {
            CVBufferSetAttachment(imageBuffer, kCVImageBufferCGColorSpaceKey,
                                  presentedColorSpace, .shouldPropagate)
        }

        // Where the chroma samples actually sit, for whoever upsamples them.
        // Sunshine's NVENC signals left-sited 4:2:0 (chromaSampleLocationFlag
        // type 0, nvenc_base.cpp), the H.264/HEVC default; an upsampler that
        // assumes center smears every colored edge by half a luma pixel.
        // moonlight-qt corrects for exactly this in its Metal shader. Set on
        // 4:2:0 buffers only; siting is meaningless at 4:4:4.
        let pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer)
        if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
            CVBufferSetAttachment(imageBuffer, kCVImageBufferChromaLocationTopFieldKey,
                                  kCVImageBufferChromaLocation_Left, .shouldPropagate)
            CVBufferSetAttachment(imageBuffer, kCVImageBufferChromaLocationBottomFieldKey,
                                  kCVImageBufferChromaLocation_Left, .shouldPropagate)
        }

        // The HDR blobs are written or removed on every frame. Output buffers
        // come from VideoToolbox's recycling pool and CoreVideo does not say a
        // recycled buffer starts without the previous picture's attachments, so
        // an SDR frame (or an HDR frame with no valid reading yet) could
        // otherwise show up carrying mastering values from an earlier frame.
        // Removing an absent key is a no-op.
        if colorimetry.isHDR, let mastering = hdrBlobs?.masteringDisplay {
            CVBufferSetAttachment(imageBuffer, kCVImageBufferMasteringDisplayColorVolumeKey,
                                  mastering as CFData, .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(imageBuffer, kCVImageBufferMasteringDisplayColorVolumeKey)
        }
        if colorimetry.isHDR, let contentLightLevel = hdrBlobs?.contentLightLevel {
            CVBufferSetAttachment(imageBuffer, kCVImageBufferContentLightLevelInfoKey,
                                  contentLightLevel as CFData, .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(imageBuffer, kCVImageBufferContentLightLevelInfoKey)
        }
    }

}

/// Builds the display sample handed to `AVSampleBufferDisplayLayer`: current
/// Mac host time, invalid duration, and immediate display. The presenter has
/// already waited for `CVDisplayLink`, so asking AVFoundation to schedule this
/// frame again only adds a second presentation delay. Internal so the contract
/// can be tested without a running stream or display link.
enum MoonlightDisplaySample {
    static func make(imageBuffer: CVImageBuffer,
                     formatDescription: CMVideoFormatDescription,
                     hostTime: UInt64 = mach_absolute_time()) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(hostTime),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: imageBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                      to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// The one presentation failure that must feed back into the decode path. A
/// failed display renderer has to be flushed and the next submitted frame must
/// request an IDR, matching Moonlight's renderer-reset recovery without making
/// the presentation queue retain its owning `VideoToolboxRenderer`.
fileprivate final class PresentationRecovery: Sendable {
    let needsIDR = Atomic<Bool>(false)
}

/// Stores the app callback without making the presentation path depend on an
/// actor. The presenter copies the closure under the lock and invokes it after
/// releasing the lock.
fileprivate final class FirstFrameSignal: Sendable {
    private let handler = Mutex<(@Sendable () -> Void)?>(nil)

    func setHandler(_ handler: @escaping @Sendable () -> Void) {
        self.handler.withLock { $0 = handler }
    }

    func fire() {
        let callback = handler.withLock { $0 }
        callback?()
    }
}

/// A bounded handoff that can either preserve order for lifecycle draining or
/// discard stale work and take the newest element for a live display tick.
/// Internal so the queue policy can be tested without constructing a display
/// layer or driving a real CVDisplayLink.
struct LowLatencyFrameQueue<Element> {
    private let capacity: Int
    private var elements: [Element] = []

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        elements.reserveCapacity(capacity)
    }

    var count: Int { elements.count }
    var isEmpty: Bool { elements.isEmpty }

    /// Returns the number of already-stale elements evicted to stay bounded.
    mutating func append(_ element: Element) -> Int {
        let evicted = elements.count == capacity ? 1 : 0
        if evicted == 1 { elements.removeFirst() }
        elements.append(element)
        return evicted
    }

    mutating func takeOldest() -> Element? {
        guard !elements.isEmpty else { return nil }
        return elements.removeFirst()
    }

    /// The glass can show one picture at this tick. Returning the newest one
    /// and discarding its predecessors removes latency rather than displaying
    /// a burst of pictures that are already obsolete.
    mutating func takeNewest() -> (element: Element, discarded: Int)? {
        guard let newest = elements.popLast() else { return nil }
        let discarded = elements.count
        elements.removeAll(keepingCapacity: true)
        return (newest, discarded)
    }

    mutating func removeAll() {
        elements.removeAll(keepingCapacity: true)
    }
}

/// With V-Sync on, ``RefreshPacer`` gives each refresh one frame, timed by
/// `CVDisplayLink`. It shows the newest decoded picture and sheds older ones,
/// because the glass cannot display a backlog and replaying it only turns a
/// transient stall into standing latency. With V-Sync off, the queue preserves
/// order and hands frames to the renderer as soon as they arrive. Neither mode
/// blocks VideoToolbox's output callback.
fileprivate final class DisplayLinkPresenter: @unchecked Sendable {
    /// Both Core Foundation objects are immutable while retained here and the
    /// mutex transfers each frame as one value between decoder and presenter.
    private struct PendingFrame: @unchecked Sendable {
        let imageBuffer: CVImageBuffer
        let formatDescription: CMVideoFormatDescription
        let receiveTimeUs: UInt64
        let receptionMilliseconds: Double
        let hostProcessingMilliseconds: Double
        /// Mach host time at decoded-frame submission, or zero while Advanced
        /// Profiling is off.
        let profilingSubmittedHostTime: UInt64
    }

    private struct QueueState: @unchecked Sendable {
        var frames = LowLatencyFrameQueue<PendingFrame>(
            capacity: DisplayLinkPresenter.maximumPendingFrames)
    }

    private static let maximumPendingFrames = 3
    private nonisolated(unsafe) let renderer: AVSampleBufferVideoRenderer
    private let exact: ExactPresenter
    private let showsExact = Atomic<Bool>(false)
    private let counters: VideoCounters
    private let recovery: PresentationRecovery
    private let colorTape: ColorTape
    private let vSyncEnabled: Bool
    private let firstFramePresented: @Sendable () -> Void
    private let queueState = Mutex(QueueState())
    private let acceptsFrames = Atomic<Bool>(false)
    private let linkIsRunning = Atomic<Bool>(false)
    private let presentationScheduled = Atomic<Bool>(false)
    private let pendingFrameCount = Atomic<Int>(0)
    private let firstFrameReported = Atomic<Bool>(false)
    private let recordsCVTiming = Atomic<Bool>(false)
    private let lastCVOutputHostTime = Atomic<UInt64>(0)
    /// The last refresh the link reported, in nanoseconds. Zero until the
    /// current display's link has reported one.
    private let refreshTime = Atomic<Int64>(0)
    private let refreshPeriod = Atomic<Int64>(0)
    private let presentationQueue = DispatchQueue(
        label: "com.rootbloader.serval.video-present",
        qos: .userInteractive)
    private let signposter = OSSignposter(
        logger: Logger(subsystem: "com.rootbloader.serval",
                       category: OSLog.Category.pointsOfInterest.rawValue))

    /// Start, stop, and display changes are rare lifecycle operations. Keeping
    /// the CVDisplayLink reference behind this lock makes a screen change
    /// atomic with a concurrent stream start or stop; the callback never takes
    /// the lock.
    private let linkLock = NSLock()
    private nonisolated(unsafe) var link: CVDisplayLink?
    private nonisolated(unsafe) var selectedDisplay: CGDirectDisplayID?
    private nonisolated(unsafe) var linkStarted = false

    /// Only the presentation queue touches the pacer. The timer ends its holds.
    private nonisolated(unsafe) var pacer = RefreshPacer()
    private nonisolated(unsafe) var holdTimer: (any DispatchSourceTimer)?

    init(renderer: AVSampleBufferVideoRenderer,
         exact: ExactPresenter,
         counters: VideoCounters,
         recovery: PresentationRecovery,
         colorTape: ColorTape,
         vSyncEnabled: Bool,
         firstFramePresented: @escaping @Sendable () -> Void) {
        self.renderer = renderer
        self.exact = exact
        self.counters = counters
        self.recovery = recovery
        self.colorTape = colorTape
        self.vSyncEnabled = vSyncEnabled
        self.firstFramePresented = firstFramePresented
        guard vSyncEnabled else { return }
        link = makeLink(displayID: nil)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: presentationQueue)
        timer.setEventHandler { [weak self] in self?.holdEnded() }
        timer.activate()
        holdTimer = timer
    }

    var hasPresentedFrame: Bool {
        firstFrameReported.load(ordering: .acquiring)
    }

    var pendingFrames: Int {
        pendingFrameCount.load(ordering: .relaxed)
    }

    func setRecordsCVTiming(_ on: Bool) {
        if on {
            lastCVOutputHostTime.store(0, ordering: .relaxed)
            recordsCVTiming.store(true, ordering: .releasing)
        } else {
            recordsCVTiming.store(false, ordering: .releasing)
            lastCVOutputHostTime.store(0, ordering: .relaxed)
        }
    }

    deinit {
        acceptsFrames.store(false, ordering: .releasing)
        holdTimer?.cancel()
        queueState.withLock {
            $0.frames.removeAll()
            pendingFrameCount.store(0, ordering: .relaxed)
        }
        linkLock.lock()
        stopLinkLocked()
        link = nil
        linkLock.unlock()
    }

    func setDisplay(_ displayID: CGDirectDisplayID?) {
        linkLock.lock()
        defer { linkLock.unlock() }
        guard selectedDisplay != displayID else { return }

        stopLinkLocked()
        selectedDisplay = displayID
        guard vSyncEnabled else { return }
        refreshTime.store(0, ordering: .releasing)
        refreshPeriod.store(0, ordering: .relaxed)
        link = makeLink(displayID: displayID)
        if acceptsFrames.load(ordering: .acquiring) {
            startLinkLocked()
        }
    }

    /// Set between streams, while no frame is being presented.
    func setExact(_ on: Bool) {
        showsExact.store(on, ordering: .releasing)
        if !on { presentationQueue.async { [exact] in exact.clear() } }
    }

    func start() {
        queueState.withLock {
            $0.frames.removeAll()
            pendingFrameCount.store(0, ordering: .relaxed)
        }
        firstFrameReported.store(false, ordering: .releasing)
        presentationQueue.async { [weak self] in self?.pacer = RefreshPacer() }
        acceptsFrames.store(true, ordering: .releasing)
        guard vSyncEnabled else { return }
        linkLock.lock()
        if link == nil { link = makeLink(displayID: selectedDisplay) }
        startLinkLocked()
        linkLock.unlock()
    }

    func stop() {
        acceptsFrames.store(false, ordering: .releasing)
        queueState.withLock {
            $0.frames.removeAll()
            pendingFrameCount.store(0, ordering: .relaxed)
        }
        presentationQueue.async { [weak self, exact] in
            self?.pacer = RefreshPacer()
            exact.releaseFrames()
        }
        linkLock.lock()
        stopLinkLocked()
        linkLock.unlock()
    }

    /// Retains up to three decoded frames, the same hard bound as Moonlight's
    /// pacer. If the queue is still full when another decode finishes, the
    /// oldest picture is discarded. That does not break decoder reference
    /// state; it only prevents a stale picture from growing display latency.
    func submit(imageBuffer: CVImageBuffer,
                formatDescription: CMVideoFormatDescription,
                receiveTimeUs: UInt64,
                receptionMilliseconds: Double,
                hostProcessingMilliseconds: Double) -> Bool {
        let result = queueState.withLock {
            state -> (accepted: Bool, evicted: Int) in
            guard acceptsFrames.load(ordering: .acquiring) else { return (false, 0) }
            let evicted = state.frames.append(PendingFrame(
                imageBuffer: imageBuffer,
                formatDescription: formatDescription,
                receiveTimeUs: receiveTimeUs,
                receptionMilliseconds: receptionMilliseconds,
                hostProcessingMilliseconds: hostProcessingMilliseconds,
                profilingSubmittedHostTime: recordsCVTiming.load(ordering: .acquiring)
                    ? mach_absolute_time() : 0))
            let depth = state.frames.count
            pendingFrameCount.store(depth, ordering: .relaxed)
            counters.recordInFlight(depth)
            return (true, evicted)
        }
        guard result.accepted else { return false }
        counters.countDropped(result.evicted)
        // A display-link creation failure must degrade to immediate queued
        // presentation rather than leaving a perfectly decoded stream blank.
        if linkIsRunning.load(ordering: .acquiring) {
            presentationQueue.async { [weak self] in self?.paceNewestFrame() }
        } else {
            schedulePresentation()
        }
        return true
    }

    /// Presents whatever is queued. `VideoToolboxRenderer.drain()` is a
    /// lifecycle/test operation, so bypassing v-sync here cannot alter the live
    /// frame path.
    func drain() {
        presentationQueue.sync {
            while presentNextFrame() {}
        }
    }

    private func paceNewestFrame() {
        // Two frames can arrive before this runs once, and the first pass
        // takes both.
        guard pendingFrameCount.load(ordering: .relaxed) > 0 else { return }
        let now = Int64(monotonicNanoseconds())
        guard let refresh = currentRefresh(at: now) else {
            pacer = RefreshPacer()
            _ = presentNextFrame(newestBefore: .max)
            return
        }
        switch pacer.frameArrived(at: now, refresh: refresh) {
        case .show:
            presentPacedFrame(refresh)
        case .hold(let until):
            holdTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(until)),
                                leeway: .nanoseconds(0))
        case .keepHolding:
            break
        }
    }

    private func holdEnded() {
        let now = Int64(monotonicNanoseconds())
        // A wakeup for an earlier hold can already be queued when a new hold
        // moves the timer.
        guard let until = pacer.heldUntil, now >= until else { return }
        guard let refresh = currentRefresh(at: now) else {
            pacer = RefreshPacer()
            _ = presentNextFrame(newestBefore: .max)
            return
        }
        pacer.holdEnded(at: now, refresh: refresh)
        presentPacedFrame(refresh)
    }

    private func presentPacedFrame(_ refresh: RefreshPacer.Refresh) {
        presentNextFrame(newestBefore: pacer.filledOpening.map(refresh.closing(after:)) ?? .max)
    }

    /// Nil when the link hasn't reported a refresh in the last second.
    private func currentRefresh(at now: Int64) -> RefreshPacer.Refresh? {
        let time = refreshTime.load(ordering: .acquiring)
        let period = refreshPeriod.load(ordering: .relaxed)
        guard time > 0, period > 0, now - time < 1_000_000_000 else { return nil }
        return RefreshPacer.Refresh(time: time, period: period)
    }

    fileprivate func displayLinkFired(now: CVTimeStamp, outputTime: CVTimeStamp) {
        guard acceptsFrames.load(ordering: .acquiring),
              outputTime.flagOptions.contains(.hostTimeValid) else { return }
        let refresh = Int64(machDeltaNanoseconds(later: outputTime.hostTime, earlier: 0))
        let previousRefresh = refreshTime.load(ordering: .relaxed)
        if outputTime.flagOptions.contains(.videoRefreshPeriodValid), outputTime.videoTimeScale > 0 {
            refreshPeriod.store(outputTime.videoRefreshPeriod * 1_000_000_000
                                / Int64(outputTime.videoTimeScale), ordering: .relaxed)
        } else if (2_000_000...50_000_000).contains(refresh - previousRefresh) {
            // Anything longer is a pause in the callbacks, not a refresh.
            refreshPeriod.store(refresh - previousRefresh, ordering: .relaxed)
        }
        refreshTime.store(refresh, ordering: .releasing)
        if recordsCVTiming.load(ordering: .acquiring) {
            let outputHostTime = outputTime.hostTime
            let previous = lastCVOutputHostTime.exchange(outputHostTime, ordering: .relaxed)
            let period = previous > 0 && outputHostTime >= previous
                ? machDeltaNanoseconds(later: outputHostTime, earlier: previous)
                : nil
            let lead = now.flagOptions.contains(.hostTimeValid) && outputHostTime >= now.hostTime
                ? machDeltaNanoseconds(later: outputHostTime, earlier: now.hostTime)
                : 0
            counters.recordCVCallback(periodNanoseconds: period, leadNanoseconds: lead)
        }
    }

    private func schedulePresentation() {
        guard !presentationScheduled.exchange(true, ordering: .acquiringAndReleasing) else { return }
        presentationQueue.async { [weak self] in
            guard let self else { return }
            _ = self.presentNextFrame()
            self.presentationScheduled.store(false, ordering: .releasing)

            // A new frame may have arrived while the scheduled bit was held.
            // Recheck after releasing it so that frame isn't left waiting for
            // the one after it.
            let ready = self.queueState.withLock { !$0.frames.isEmpty }
            if self.acceptsFrames.load(ordering: .acquiring), ready {
                self.schedulePresentation()
            }
        }
    }

    /// Shows the oldest queued frame, or with a `closing` time the newest one,
    /// dropping the rest. `closing` is when the refresh it's meant for stops
    /// taking frames.
    @discardableResult
    private func presentNextFrame(newestBefore closing: Int64? = nil) -> Bool {
        guard acceptsFrames.load(ordering: .acquiring) else {
            queueState.withLock {
                $0.frames.removeAll()
                pendingFrameCount.store(0, ordering: .relaxed)
            }
            return false
        }
        guard let admitted = queueState.withLock({
            state -> (element: PendingFrame, discarded: Int)? in
            let taken = closing == nil
                ? state.frames.takeOldest().map { ($0, 0) }
                : state.frames.takeNewest()
            pendingFrameCount.store(state.frames.count, ordering: .relaxed)
            return taken
        }) else { return false }
        let (frame, discarded) = admitted
        counters.countDropped(discarded)

        var sample: CMSampleBuffer?
        if !showsExact.load(ordering: .acquiring) {
            guard let ready = readySample(for: frame) else { return true }
            sample = ready
        }
        // The sample is marked DisplayImmediately, so AVFoundation replaces its
        // queued image without becoming a second pacing stage.
        let interval = signposter.beginInterval("enqueue")
        if frame.profilingSubmittedHostTime > 0, let closing {
            counters.recordCVPresentation(
                waitNanoseconds: machDeltaNanoseconds(
                    later: mach_absolute_time(), earlier: frame.profilingSubmittedHostTime),
                lateNanoseconds: UInt64(max(0, Int64(monotonicNanoseconds()) - closing)))
        }
        if let sample {
            ServalVideoRendererEnqueue(renderer, sample)
        } else if !exact.present(frame.imageBuffer) {
            signposter.endInterval("enqueue", interval)
            ServalLog.failure(.videoSampleFailed, "decoded frame has no surface to show")
            counters.countDropped()
            return true
        }
        signposter.endInterval("enqueue", interval)
        if !firstFrameReported.exchange(true, ordering: .acquiringAndReleasing) {
            firstFramePresented()
        }
        // Age of the frame at the real layer handoff, measured against the
        // core clock that produced receiveTimeUs. DispatchTime has a different
        // epoch and cannot be compared with it.
        counters.record(clientMicroseconds: LiGetMicroseconds() &- frame.receiveTimeUs,
                        receptionMilliseconds: frame.receptionMilliseconds,
                        hostMilliseconds: frame.hostProcessingMilliseconds)
        counters.countDecoded()
        return true
    }

    /// The frame as a display sample, or nil when it can't be shown. A failed
    /// renderer is flushed and asks for an IDR.
    private func readySample(for frame: PendingFrame) -> CMSampleBuffer? {
        guard let sample = MoonlightDisplaySample.make(
            imageBuffer: frame.imageBuffer,
            formatDescription: frame.formatDescription) else {
            ServalLog.failure(.videoSampleFailed, "could not create paced display sample")
            counters.countDropped()
            return nil
        }

        var rendererError: NSError?
        if ServalVideoRendererFailed(renderer, &rendererError) {
            let reason = rendererError?.localizedDescription ?? "no error given"
            ServalLog.failure(.videoRendererFailed, "paced display renderer failed: \(reason)")
            colorTape.note(.flush,
                           "renderer failed: \(reason)",
                           atNanoseconds: monotonicNanoseconds())
            ServalVideoRendererFlush(renderer)
            counters.countDropped()
            recovery.needsIDR.store(true, ordering: .releasing)
            return nil
        }
        return sample
    }

    private func makeLink(displayID: CGDirectDisplayID?) -> CVDisplayLink? {
        var created: CVDisplayLink?
        var status: CVReturn
        if let displayID {
            status = ServalDisplayLinkCreateWithCGDisplay(displayID, &created)
            if status != kCVReturnSuccess {
                ServalLog.failure(.videoDisplayLinkForDisplayFailed, "could not create display link for \(displayID): \(status); using all displays")
                status = ServalDisplayLinkCreateWithActiveCGDisplays(&created)
            }
        } else {
            status = ServalDisplayLinkCreateWithActiveCGDisplays(&created)
        }
        guard status == kCVReturnSuccess, let created else {
            ServalLog.failure(.videoDisplayLinkFailed, "could not create display link: \(status)")
            return nil
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        status = ServalDisplayLinkSetOutputCallback(created, { _, now, outputTime, _, _, context in
            guard let context else { return kCVReturnError }
            Unmanaged<DisplayLinkPresenter>.fromOpaque(context)
                .takeUnretainedValue().displayLinkFired(
                    now: now.pointee, outputTime: outputTime.pointee)
            return kCVReturnSuccess
        }, context)
        guard status == kCVReturnSuccess else {
            ServalLog.failure(.videoDisplayLinkCallbackFailed, "could not set display-link callback: \(status)")
            return nil
        }
        return created
    }

    /// `linkLock` must be held.
    private func startLinkLocked() {
        guard !linkStarted, let link else { return }
        let status = ServalDisplayLinkStart(link)
        linkStarted = status == kCVReturnSuccess
        linkIsRunning.store(linkStarted, ordering: .releasing)
        if status != kCVReturnSuccess {
            ServalLog.failure(.videoDisplayLinkStartFailed, "could not start display link: \(status)")
        }
    }

    /// `linkLock` must be held.
    private func stopLinkLocked() {
        linkIsRunning.store(false, ordering: .releasing)
        guard linkStarted, let link else {
            linkStarted = false
            return
        }
        _ = ServalDisplayLinkStop(link)
        linkStarted = false
    }
}

/// Samples decoded HDR luma without putting a pixel-buffer lock on
/// VideoToolbox's output callback. The callback only retains a buffer and
/// schedules work when the 30 Hz gate and the one-outstanding-read gate both
/// open. If the background queue falls behind, newer samples are counted and
/// declined rather than allowed to form a queue behind the renderer.
fileprivate final class DecodedLumaProbe: @unchecked Sendable {
    private static let minimumIntervalNanoseconds: UInt64 = 33_333_333
    private static let columns = 12
    private static let rows = 8

    private let tape: ColorTape
    private let enabled = Atomic<Bool>(false)
    private let pending = Atomic<Bool>(false)
    private let lastQueued = Atomic<UInt64>(0)
    private let session = Atomic<UInt64>(0)
    private let queue = DispatchQueue(label: "com.rootbloader.serval.luma-probe", qos: .utility)

    init(tape: ColorTape) {
        self.tape = tape
    }

    func setEnabled(_ on: Bool) {
        enabled.store(on, ordering: .relaxed)
        if !on { lastQueued.store(0, ordering: .relaxed) }
    }

    /// Invalidates a read that the previous stream left on the queue. It may
    /// finish its pixel-buffer lock, but it cannot write into the new stream's
    /// tape after the session number moves.
    func beginSession() {
        enabled.store(false, ordering: .relaxed)
        session.wrappingAdd(1, ordering: .sequentiallyConsistent)
        lastQueued.store(0, ordering: .relaxed)
    }

    func endSession() {
        enabled.store(false, ordering: .relaxed)
        session.wrappingAdd(1, ordering: .sequentiallyConsistent)
        lastQueued.store(0, ordering: .relaxed)
    }

    func observe(imageBuffer: CVPixelBuffer, isHDR: Bool, atNanoseconds now: UInt64) {
        guard isHDR, enabled.load(ordering: .relaxed) else { return }

        var last = lastQueued.load(ordering: .relaxed)
        while now &- last >= Self.minimumIntervalNanoseconds {
            let (exchanged, current) = lastQueued.compareExchange(
                expected: last, desired: now, ordering: .relaxed)
            if exchanged { break }
            last = current
        }
        guard lastQueued.load(ordering: .relaxed) == now else { return }
        guard !pending.exchange(true, ordering: .acquiringAndReleasing) else {
            tape.countLumaSampleSkipped()
            return
        }

        let frame = SendablePixelBuffer(imageBuffer)
        let frameSession = session.load(ordering: .relaxed)
        queue.async { [self, frame] in
            defer { pending.store(false, ordering: .releasing) }
            guard let values = Self.readGrid(from: frame.value) else { return }
            guard session.load(ordering: .relaxed) == frameSession else { return }
            tape.recordLuma(values, atNanoseconds: now)
        }
    }

    /// Reads normalized video-range code values from the luma plane. It does
    /// not attempt PQ-to-nits conversion: the question is whether the decoded
    /// numbers themselves pulse between frames, and code values answer that
    /// without introducing display or mastering assumptions.
    private static func readGrid(from buffer: CVPixelBuffer) -> [Double]? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || format == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(buffer) > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }

        var values: [Double] = []
        values.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y = min(height - 1, (row * 2 + 1) * height / (rows * 2))
            let pixels = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
            for column in 0..<columns {
                let x = min(width - 1, (column * 2 + 1) * width / (columns * 2))
                let code = Double(pixels[x] >> 6)
                values.append(min(1, max(0, (code - 64) / (940 - 64))))
            }
        }
        return values
    }
}

/// CoreVideo's CF type is immutable while retained here, but is not declared
/// `Sendable`, so the explicit box carries it onto the bounded probe queue.
fileprivate struct SendablePixelBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
    init(_ value: CVPixelBuffer) { self.value = value }
}

/// What one decode call reports back from the output callback.
/// Everything the asynchronous output callback needs to finish one frame,
/// carried through VideoToolbox's `sourceFrameRefCon` because with
/// asynchronous decompression the callback runs after `submit` has returned
/// and its stack is gone.
///
/// `@unchecked Sendable` is sound: every stored property is an immutable value
/// type except `completed`, which is an `Atomic`. `completed` is the
/// double-finish guard; whichever side of a decode error wins the exchange is
/// the one that balances the retain and the in-flight count, so a frame can
/// never be finished twice or leaked.
fileprivate final class FrameContext: @unchecked Sendable {
    let colorimetry: Colorimetry
    let hdrBlobs: HDRMetadata.Blobs?
    let receiveTimeUs: UInt64
    let receptionMilliseconds: Double
    let hostProcessingMilliseconds: Double
    let completed = Atomic<Bool>(false)

    init(colorimetry: Colorimetry, hdrBlobs: HDRMetadata.Blobs?,
         receiveTimeUs: UInt64, receptionMilliseconds: Double,
         hostProcessingMilliseconds: Double) {
        self.colorimetry = colorimetry
        self.hdrBlobs = hdrBlobs
        self.receiveTimeUs = receiveTimeUs
        self.receptionMilliseconds = receptionMilliseconds
        self.hostProcessingMilliseconds = hostProcessingMilliseconds
    }
}

/// VideoToolbox's output callback, on the session's asynchronous output
/// thread.
///
/// A C function pointer rather than a block: the block form of the API is
/// `@Sendable` in Swift, which a closure holding an `AVSampleBufferVideoRenderer`
/// cannot be. The refcon is the renderer, unretained, which is safe because its
/// `deinit` waits out in-flight frames and invalidates the session that holds
/// this pointer. The frame refcon is a retained ``FrameContext``; whoever wins
/// its `completed` exchange releases it and settles the in-flight count, so a
/// frame that errors on both sides of the asynchronous boundary is still
/// finished exactly once.
private func videoToolboxOutput(_ renderer: UnsafeMutableRawPointer?,
                                _ frame: UnsafeMutableRawPointer?,
                                _ status: OSStatus,
                                _ infoFlags: VTDecodeInfoFlags,
                                _ imageBuffer: CVImageBuffer?,
                                _: CMTime,
                                _: CMTime) {
    guard let renderer, let frame else { return }
    let target = Unmanaged<VideoToolboxRenderer>.fromOpaque(renderer).takeUnretainedValue()
    let context = Unmanaged<FrameContext>.fromOpaque(frame).takeUnretainedValue()
    guard !context.completed.exchange(true, ordering: .acquiringAndReleasing) else { return }

    let presented = target.present(status: status,
                                   infoFlags: infoFlags,
                                   imageBuffer: imageBuffer,
                                   context: context)
    target.finish(presented: presented)
    Unmanaged<FrameContext>.fromOpaque(frame).release()
}

/// Uptime in nanoseconds, which is what a duration between two points wants:
/// it cannot jump when the wall clock is corrected.
private func monotonicNanoseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

/// Converts a difference between two Mach/Core Video host timestamps to
/// nanoseconds. `CVTimeStamp.hostTime` and `mach_absolute_time()` share this
/// timebase; converting the small difference avoids overflowing the multiply.
private let machHostTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private func machDeltaNanoseconds(later: UInt64, earlier: UInt64) -> UInt64 {
    guard later >= earlier, machHostTimebase.denom > 0 else { return 0 }
    return (later - earlier) &* UInt64(machHostTimebase.numer)
        / UInt64(machHostTimebase.denom)
}
