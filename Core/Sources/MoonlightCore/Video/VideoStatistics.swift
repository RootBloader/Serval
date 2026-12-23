import Foundation
import Synchronization

/// What the video pipeline knows about itself, for a stats overlay to read.
public struct VideoStatistics: Sendable, Hashable {
    /// Frames the C core handed over, decodable or not.
    public var framesSubmitted: Int
    /// Frames that came back out of VideoToolbox as a picture and reached the
    /// display layer.
    public var framesDecoded: Int
    /// Frames that produced no picture or were discarded from the bounded
    /// presentation queue. A decode failure asks the host for a new IDR; a
    /// post-decode pacing drop does not break the decoder's reference chain.
    public var framesDropped: Int
    /// Frames dropped in the current window alone. ``framesDropped`` runs for
    /// the session, which makes a bad minute indistinguishable from a bad
    /// stream; this is the "shedding frames right now" number, and every
    /// backed-up episode ends with it above zero.
    public var framesDroppedInWindow: Int
    /// The deepest the asynchronous decode pipeline got during the window.
    /// The instantaneous depth is read once per sample, and a spike to the
    /// ceiling between two samples is invisible there, the same blindness
    /// ``worstClientMilliseconds`` exists to fix. Depth climbing toward the
    /// ceiling is the backlog the player feels as lag.
    public var worstInFlightFrames: Int
    /// How long the last frame's `VTDecompressionSessionDecodeFrame` call
    /// took to return. With `CAPABILITY_DIRECT_SUBMIT` that call is
    /// asynchronous, so this times the handoff to VideoToolbox, not the
    /// decode itself; the decode runs concurrently and its cost surfaces in
    /// ``lastFrameAge`` instead. A rising value here means the submit path
    /// is slow, not the decoder.
    public var lastDecodeDuration: Duration

    /// How long the host spent capturing and encoding, averaged over the
    /// window. The number that says whether a slow stream is the PC's problem
    /// or this Mac's. A hardware encoder sits at 3 to 8 ms.
    public var hostProcessingMilliseconds: Double

    /// The worst single frame the host produced in the window. The average
    /// above smooths an encoder hitch away; this is where it shows.
    public var worstHostMilliseconds: Double

    /// How long frames spent reaching this Mac, averaged over the window.
    public var receptionMilliseconds: Double

    /// Time from a frame arriving at this renderer to it being handed to the
    /// display layer, averaged across every presented frame in the window.
    public var clientMilliseconds: Double

    /// The worst client-side frame age in the window, not the last one. A
    /// stall that starts and ends between two samples is invisible to a mean.
    public var worstClientMilliseconds: Double

    /// Time from a frame arriving at this renderer to it being handed to the
    /// display layer: bitstream conversion, decode, and enqueue.
    ///
    /// Deliberately narrow. It does **not** include the time the frame spent
    /// reaching us, nor anything the display layer does after the handoff.
    /// Comparing it against ``lastDecodeDuration`` says how much of this
    /// client's own cost sits outside the decoder; it is not end-to-end
    /// latency, and a stream can feel bad while this reads 2 ms.
    ///
    /// Measuring the real end-to-end figure needs the core's own clock:
    /// `LiGetMicroseconds()` minus the decode unit's `receiveTimeUs`. Those two
    /// share an epoch that `DispatchTime` does not, which is the trap in doing
    /// it the obvious way.
    public var lastFrameAge: Duration

    /// Advanced Profiling measurements taken from `CVDisplayLink`'s
    /// `CVTimeStamp` values and the paced frame that consumes each tick. These
    /// stay zero when profiling or V-Sync is off.
    public var cvDisplayLinkCallbacks: Int
    public var cvDisplayPeriodMilliseconds: Double
    public var cvCallbackLeadMilliseconds: Double
    public var cvPacedFrames: Int
    public var cvPacerWaitMilliseconds: Double
    public var cvWorstPacerWaitMilliseconds: Double
    public var cvPresentationLateMilliseconds: Double
    public var cvLateFrames: Int

    public init(framesSubmitted: Int = 0,
                framesDecoded: Int = 0,
                framesDropped: Int = 0,
                framesDroppedInWindow: Int = 0,
                worstInFlightFrames: Int = 0,
                lastDecodeDuration: Duration = .zero,
                lastFrameAge: Duration = .zero,
                hostProcessingMilliseconds: Double = 0,
                worstHostMilliseconds: Double = 0,
                receptionMilliseconds: Double = 0,
                clientMilliseconds: Double = 0,
                worstClientMilliseconds: Double = 0,
                cvDisplayLinkCallbacks: Int = 0,
                cvDisplayPeriodMilliseconds: Double = 0,
                cvCallbackLeadMilliseconds: Double = 0,
                cvPacedFrames: Int = 0,
                cvPacerWaitMilliseconds: Double = 0,
                cvWorstPacerWaitMilliseconds: Double = 0,
                cvPresentationLateMilliseconds: Double = 0,
                cvLateFrames: Int = 0) {
        self.framesSubmitted = framesSubmitted
        self.framesDecoded = framesDecoded
        self.framesDropped = framesDropped
        self.framesDroppedInWindow = framesDroppedInWindow
        self.worstInFlightFrames = worstInFlightFrames
        self.lastDecodeDuration = lastDecodeDuration
        self.lastFrameAge = lastFrameAge
        self.hostProcessingMilliseconds = hostProcessingMilliseconds
        self.worstHostMilliseconds = worstHostMilliseconds
        self.receptionMilliseconds = receptionMilliseconds
        self.clientMilliseconds = clientMilliseconds
        self.worstClientMilliseconds = worstClientMilliseconds
        self.cvDisplayLinkCallbacks = cvDisplayLinkCallbacks
        self.cvDisplayPeriodMilliseconds = cvDisplayPeriodMilliseconds
        self.cvCallbackLeadMilliseconds = cvCallbackLeadMilliseconds
        self.cvPacedFrames = cvPacedFrames
        self.cvPacerWaitMilliseconds = cvPacerWaitMilliseconds
        self.cvWorstPacerWaitMilliseconds = cvWorstPacerWaitMilliseconds
        self.cvPresentationLateMilliseconds = cvPresentationLateMilliseconds
        self.cvLateFrames = cvLateFrames
    }
}

/// The values worth reading faster than the measurement window turns over.
///
/// ``VideoStatistics`` describes a window, and reading it mid-window shows
/// partial means; resetting the window faster to fix that would wreck the 1 Hz
/// numbers the session recorder keeps. This is the third option: the current
/// pipeline depth, the last frame's age, the cumulative frame counts, and the
/// open window's maxima and drop count, read from the same atomics without
/// touching the window, so an overlay can refresh at 4 to 8 Hz while the
/// recorder's second-long windows stay intact. A short rolling fps is the
/// count deltas between two of the caller's own reads, over the caller's own
/// interval.
public struct VideoInstant: Sendable, Hashable {
    /// Frames inside the asynchronous decode pipeline right now.
    public var inFlightFrames: Int
    /// Age of the newest frame to reach the display layer, core receive to
    /// enqueue. The same measurement as ``VideoStatistics/lastFrameAge``.
    public var lastFrameAge: Duration
    /// Cumulative frames the C core handed over, for rolling-rate deltas.
    public var framesSubmitted: Int
    /// Cumulative frames that reached the display, for rolling-rate deltas.
    public var framesDecoded: Int
    /// The deepest the pipeline has been since the open window began. Read,
    /// not reset: the value is the window so far, so a spike shows on the
    /// next fast read instead of waiting for the 1 Hz sample to close the
    /// window. The maxima are the spike indicators, which is exactly why
    /// they belong on the fast path.
    public var worstInFlightFrames: Int
    /// The worst client-side frame age since the open window began, same
    /// window-so-far reading as ``worstInFlightFrames``.
    public var worstClientMilliseconds: Double
    /// Frames dropped since the open window began.
    public var framesDroppedInWindow: Int

    public init(inFlightFrames: Int = 0,
                lastFrameAge: Duration = .zero,
                framesSubmitted: Int = 0,
                framesDecoded: Int = 0,
                worstInFlightFrames: Int = 0,
                worstClientMilliseconds: Double = 0,
                framesDroppedInWindow: Int = 0) {
        self.inFlightFrames = inFlightFrames
        self.lastFrameAge = lastFrameAge
        self.framesSubmitted = framesSubmitted
        self.framesDecoded = framesDecoded
        self.worstInFlightFrames = worstInFlightFrames
        self.worstClientMilliseconds = worstClientMilliseconds
        self.framesDroppedInWindow = framesDroppedInWindow
    }
}

/// The counters behind ``VideoStatistics``.
///
/// Writes come from the C core's decoder thread, VideoToolbox's output callback,
/// and the presentation queue. None may wait for the HUD, so every field is an
/// independent atomic. Relaxed ordering is enough because no code branches on
/// a multi-field snapshot. A reader may see values from either side of one
/// frame, which is the right trade for a display that refreshes at human speed.
final class VideoCounters: Sendable {
    private let submitted = Atomic<Int>(0)
    private let decoded = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let lastDecodeNanoseconds = Atomic<UInt64>(0)
    private let lastFrameAgeNanoseconds = Atomic<UInt64>(0)
    // Sums and a maximum rather than the last value, because the last of sixty
    // frames says nothing about the other fifty-nine.
    private let clientMicrosecondsTotal = Atomic<UInt64>(0)
    private let clientMicrosecondsWorst = Atomic<UInt64>(0)
    private let hostMicrosecondsTotal = Atomic<UInt64>(0)
    private let hostMicrosecondsWorst = Atomic<UInt64>(0)
    private let receptionMicrosecondsTotal = Atomic<UInt64>(0)
    private let timedFrames = Atomic<UInt64>(0)
    /// The deepest the pipeline got this window. Written from the submit
    /// thread, where the depth grows; the callback only shrinks it.
    private let inFlightWorst = Atomic<Int>(0)
    /// Where `dropped` stood when the window opened. The windowed drop count
    /// is the difference, which costs the writer nothing: `countDropped` keeps
    /// its one add, and only `beginWindow` moves this mark.
    private let droppedAtWindowStart = Atomic<Int>(0)
    // Advanced Profiling only. The display-link callback contributes one
    // timestamp sample and the presentation queue contributes one paced-frame
    // sample. Atomics keep both paths free of logging and locks.
    private let cvCallbackCount = Atomic<UInt64>(0)
    private let cvPeriodCount = Atomic<UInt64>(0)
    private let cvPeriodNanosecondsTotal = Atomic<UInt64>(0)
    private let cvLeadNanosecondsTotal = Atomic<UInt64>(0)
    private let cvPacedFrameCount = Atomic<UInt64>(0)
    private let cvWaitNanosecondsTotal = Atomic<UInt64>(0)
    private let cvWaitNanosecondsWorst = Atomic<UInt64>(0)
    private let cvLateNanosecondsTotal = Atomic<UInt64>(0)
    private let cvLateFrameCount = Atomic<UInt64>(0)

    func countSubmitted() {
        submitted.wrappingAdd(1, ordering: .relaxed)
    }

    func countDecoded() {
        decoded.wrappingAdd(1, ordering: .relaxed)
    }

    func countDropped() {
        dropped.wrappingAdd(1, ordering: .relaxed)
    }

    func countDropped(_ count: Int) {
        guard count > 0 else { return }
        dropped.wrappingAdd(count, ordering: .relaxed)
    }

    func recordDecode(nanoseconds: UInt64) {
        lastDecodeNanoseconds.store(nanoseconds, ordering: .relaxed)
    }

    /// The pipeline depth after a frame went in. One compare-exchange on the
    /// submit path; the maximum only rises when frames go in, so the shrink
    /// side never needs to write it.
    func recordInFlight(_ depth: Int) {
        raise(inFlightWorst, to: depth)
    }

    /// One frame's timings, accumulated for the window.
    func record(clientMicroseconds: UInt64,
                receptionMilliseconds: Double,
                hostMilliseconds: Double) {
        let hostMicroseconds = UInt64(max(0, hostMilliseconds * 1000))
        lastFrameAgeNanoseconds.store(clientMicroseconds &* 1000, ordering: .relaxed)
        clientMicrosecondsTotal.wrappingAdd(clientMicroseconds, ordering: .relaxed)
        hostMicrosecondsTotal.wrappingAdd(hostMicroseconds, ordering: .relaxed)
        receptionMicrosecondsTotal.wrappingAdd(UInt64(max(0, receptionMilliseconds * 1000)), ordering: .relaxed)
        timedFrames.wrappingAdd(1, ordering: .relaxed)

        raise(clientMicrosecondsWorst, to: clientMicroseconds)
        raise(hostMicrosecondsWorst, to: hostMicroseconds)
    }

    func recordCVCallback(periodNanoseconds: UInt64?, leadNanoseconds: UInt64) {
        cvCallbackCount.wrappingAdd(1, ordering: .relaxed)
        cvLeadNanosecondsTotal.wrappingAdd(leadNanoseconds, ordering: .relaxed)
        if let periodNanoseconds {
            cvPeriodCount.wrappingAdd(1, ordering: .relaxed)
            cvPeriodNanosecondsTotal.wrappingAdd(periodNanoseconds, ordering: .relaxed)
        }
    }

    func recordCVPresentation(waitNanoseconds: UInt64, lateNanoseconds: UInt64) {
        cvPacedFrameCount.wrappingAdd(1, ordering: .relaxed)
        cvWaitNanosecondsTotal.wrappingAdd(waitNanoseconds, ordering: .relaxed)
        raise(cvWaitNanosecondsWorst, to: waitNanoseconds)
        if lateNanoseconds > 0 {
            cvLateFrameCount.wrappingAdd(1, ordering: .relaxed)
            cvLateNanosecondsTotal.wrappingAdd(lateNanoseconds, ordering: .relaxed)
        }
    }

    /// Lifts a windowed maximum to `candidate` when it is the new worst.
    /// Lock-free: losing the exchange means another writer got a bigger or
    /// equal value in, so the loop re-reads and stops as soon as the held
    /// maximum is not beaten. Two concrete overloads rather than one generic,
    /// because `compareExchange` lives on the standard library's per-storage
    /// extensions and does not resolve behind `AtomicRepresentable` alone.
    private func raise(_ maximum: borrowing Atomic<UInt64>, to candidate: UInt64) {
        var worst = maximum.load(ordering: .relaxed)
        while candidate > worst {
            let (exchanged, current) = maximum.compareExchange(
                expected: worst, desired: candidate, ordering: .relaxed)
            if exchanged { break }
            worst = current
        }
    }

    private func raise(_ maximum: borrowing Atomic<Int>, to candidate: Int) {
        var worst = maximum.load(ordering: .relaxed)
        while candidate > worst {
            let (exchanged, current) = maximum.compareExchange(
                expected: worst, desired: candidate, ordering: .relaxed)
            if exchanged { break }
            worst = current
        }
    }

    /// Starts a new measurement window. Called once per statistics sample by
    /// the 1 Hz sampler, and by nobody else: a faster reader that reset the
    /// window would shred the second-long means and maxima the recorder
    /// depends on. Faster readers get ``instant(inFlightFrames:)``.
    func beginWindow() {
        clientMicrosecondsTotal.store(0, ordering: .relaxed)
        clientMicrosecondsWorst.store(0, ordering: .relaxed)
        hostMicrosecondsTotal.store(0, ordering: .relaxed)
        hostMicrosecondsWorst.store(0, ordering: .relaxed)
        receptionMicrosecondsTotal.store(0, ordering: .relaxed)
        timedFrames.store(0, ordering: .relaxed)
        inFlightWorst.store(0, ordering: .relaxed)
        droppedAtWindowStart.store(dropped.load(ordering: .relaxed), ordering: .relaxed)
        cvCallbackCount.store(0, ordering: .relaxed)
        cvPeriodCount.store(0, ordering: .relaxed)
        cvPeriodNanosecondsTotal.store(0, ordering: .relaxed)
        cvLeadNanosecondsTotal.store(0, ordering: .relaxed)
        cvPacedFrameCount.store(0, ordering: .relaxed)
        cvWaitNanosecondsTotal.store(0, ordering: .relaxed)
        cvWaitNanosecondsWorst.store(0, ordering: .relaxed)
        cvLateNanosecondsTotal.store(0, ordering: .relaxed)
        cvLateFrameCount.store(0, ordering: .relaxed)
    }

    func snapshot() -> VideoStatistics {
        // One read of the cumulative count serves both the total and the
        // windowed delta, so the two can never disagree within a snapshot.
        let droppedNow = dropped.load(ordering: .relaxed)
        let cvCallbacks = cvCallbackCount.load(ordering: .relaxed)
        let cvPeriods = cvPeriodCount.load(ordering: .relaxed)
        let cvFrames = cvPacedFrameCount.load(ordering: .relaxed)
        return VideoStatistics(
            framesSubmitted: submitted.load(ordering: .relaxed),
            framesDecoded: decoded.load(ordering: .relaxed),
            framesDropped: droppedNow,
            framesDroppedInWindow: droppedNow - droppedAtWindowStart.load(ordering: .relaxed),
            worstInFlightFrames: inFlightWorst.load(ordering: .relaxed),
            lastDecodeDuration: .nanoseconds(lastDecodeNanoseconds.load(ordering: .relaxed)),
            lastFrameAge: .nanoseconds(lastFrameAgeNanoseconds.load(ordering: .relaxed)),
            hostProcessingMilliseconds: mean(microseconds: hostMicrosecondsTotal.load(ordering: .relaxed)),
            worstHostMilliseconds: Double(hostMicrosecondsWorst.load(ordering: .relaxed)) / 1000,
            receptionMilliseconds: mean(microseconds: receptionMicrosecondsTotal.load(ordering: .relaxed)),
            clientMilliseconds: mean(microseconds: clientMicrosecondsTotal.load(ordering: .relaxed)),
            worstClientMilliseconds: Double(clientMicrosecondsWorst.load(ordering: .relaxed)) / 1000,
            cvDisplayLinkCallbacks: Int(cvCallbacks),
            cvDisplayPeriodMilliseconds: mean(
                nanoseconds: cvPeriodNanosecondsTotal.load(ordering: .relaxed), count: cvPeriods),
            cvCallbackLeadMilliseconds: mean(
                nanoseconds: cvLeadNanosecondsTotal.load(ordering: .relaxed), count: cvCallbacks),
            cvPacedFrames: Int(cvFrames),
            cvPacerWaitMilliseconds: mean(
                nanoseconds: cvWaitNanosecondsTotal.load(ordering: .relaxed), count: cvFrames),
            cvWorstPacerWaitMilliseconds:
                Double(cvWaitNanosecondsWorst.load(ordering: .relaxed)) / 1_000_000,
            cvPresentationLateMilliseconds: mean(
                nanoseconds: cvLateNanosecondsTotal.load(ordering: .relaxed), count: cvFrames),
            cvLateFrames: Int(cvLateFrameCount.load(ordering: .relaxed)))
    }

    /// The fast read: relaxed loads only, and no window state written, so it
    /// can run at any rate alongside the 1 Hz window without perturbing it.
    /// The windowed maxima and the drop delta read as the window so far,
    /// which is what makes them spike indicators worth polling at 8 Hz.
    /// The caller supplies the pipeline depth, which lives with the renderer.
    func instant(inFlightFrames: Int) -> VideoInstant {
        VideoInstant(
            inFlightFrames: inFlightFrames,
            lastFrameAge: .nanoseconds(lastFrameAgeNanoseconds.load(ordering: .relaxed)),
            framesSubmitted: submitted.load(ordering: .relaxed),
            framesDecoded: decoded.load(ordering: .relaxed),
            worstInFlightFrames: inFlightWorst.load(ordering: .relaxed),
            worstClientMilliseconds: Double(clientMicrosecondsWorst.load(ordering: .relaxed)) / 1000,
            framesDroppedInWindow: dropped.load(ordering: .relaxed)
                - droppedAtWindowStart.load(ordering: .relaxed))
    }

    private func mean(microseconds total: UInt64) -> Double {
        let frames = timedFrames.load(ordering: .relaxed)
        guard frames > 0 else { return 0 }
        return Double(total) / Double(frames) / 1000
    }

    private func mean(nanoseconds total: UInt64, count: UInt64) -> Double {
        guard count > 0 else { return 0 }
        return Double(total) / Double(count) / 1_000_000
    }
}
