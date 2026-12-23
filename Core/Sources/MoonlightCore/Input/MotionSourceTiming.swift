import Foundation
import os
import Synchronization

/// One motion source's own account of how fast it ran, taken inside the handler
/// that carries deltas to the protocol core.
///
/// ### Why ``InputAgeStatistics`` cannot cover this
///
/// That type subtracts `NSEvent.timestamp` from the delivery stamp, so it only
/// works for the AppKit path. `GCMouseInput` supplies no timestamp at all, and
/// on any Mac with a GameController mouse attached the GameController path is
/// the one carrying motion: ``PointerMotionRouter/submit(deltaX:deltaY:from:)``
/// returns `.ignored` for every submission from the other source. So the path
/// that had a number was the path being thrown away, and the path doing the
/// work had none.
///
/// ### What the two numbers separate
///
/// `gap` is the interval back to the previous delta, which is the report rate
/// the device is actually delivering at: 1 ms from a 1,000 Hz mouse, 8 ms from
/// a 125 Hz trackpad. A 1,000 Hz mouse whose worst gap sits at 16.7 ms is not
/// being delivered at its rate, it is arriving in display-refresh bursts, and
/// no amount of work inside Serval explains that.
///
/// `work` is entry to send-returned. It is the only part Serval owns. A wide
/// `work` next to a tight `gap` is this app holding the delta; a tight `work`
/// next to a wide `gap` means the delta arrived late and Serval passed it on
/// immediately.
///
/// ### Cost
///
/// Every field is an atomic because this feeds a handler that runs a thousand
/// times a second on GameController's queue, where taking a lock would put the
/// mouse behind whatever else wanted it. While ``isRecording`` is false,
/// ``begin()`` is one relaxed load returning zero and ``finish(_:)`` is one
/// compare against zero, which is what keeps this off the latency path when
/// Advanced Profiling is off.
public final class MotionSourceTiming: Sendable {
    /// Wider than this and the hand came off the mouse. Letting an idle pause
    /// into the mean would report it as latency, and letting it into the worst
    /// would hide the burst pattern the worst exists to expose. The existing
    /// `gapW` uses ``InputAgeStatistics/implausibleMilliseconds``, one second,
    /// which is why that field reads 283 ms on a session where the delivery
    /// interval never exceeded 17 ms.
    static let idleGapNanoseconds: UInt64 = 100_000_000

    private let recording = Atomic<Bool>(false)
    private let deltas = Atomic<Int>(0)
    private let gaps = Atomic<Int>(0)
    private let gapTotal = Atomic<UInt64>(0)
    private let gapWorst = Atomic<UInt64>(0)
    private let workTotal = Atomic<UInt64>(0)
    private let workWorst = Atomic<UInt64>(0)
    private let previous = Atomic<UInt64>(0)

    /// Points of interest rather than a private category, so an Instruments
    /// trace shows one interval per delta on the same timeline as the video
    /// path's `enqueue`. That is the trace that answers "did the delta arrive
    /// late or did Serval sit on it" without any of the numbers below.
    private let signposter = OSSignposter(
        logger: Logger(subsystem: "com.rootbloader.serval",
                       category: OSLog.Category.pointsOfInterest.rawValue))
    private let signpostName: StaticString

    public init(signpostName: StaticString = "motion") {
        self.signpostName = signpostName
    }

    public var isRecording: Bool {
        get { recording.load(ordering: .relaxed) }
        set {
            // Cleared on the way in so the first delta of a new window does not
            // report the gap back to whenever recording last stopped. That gap
            // is a preferences toggle, not a mouse measurement.
            if newValue { previous.store(0, ordering: .relaxed) }
            recording.store(newValue, ordering: .relaxed)
        }
    }

    /// Stamps the start of one delta, or returns zero while recording is off.
    /// The zero is what ``finish(_:)`` tests, so the off path never reads the
    /// clock twice or touches a counter.
    public func begin() -> UInt64 {
        guard recording.load(ordering: .relaxed) else { return 0 }
        return DispatchTime.now().uptimeNanoseconds
    }

    /// Closes the delta ``begin()`` opened.
    public func finish(_ started: UInt64) {
        guard started != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let last = previous.exchange(started, ordering: .relaxed)
        if last != 0, started > last {
            let gap = started - last
            if gap < Self.idleGapNanoseconds {
                gapTotal.wrappingAdd(gap, ordering: .relaxed)
                gaps.wrappingAdd(1, ordering: .relaxed)
                Self.raise(gapWorst, to: gap)
            }
        }
        if now > started {
            let work = now - started
            workTotal.wrappingAdd(work, ordering: .relaxed)
            Self.raise(workWorst, to: work)
        }
        deltas.wrappingAdd(1, ordering: .relaxed)
        signposter.emitEvent(signpostName)
    }

    /// The window since the last call, and a fresh one. Drained by the
    /// once-a-second sampler and nobody else, the same rule
    /// ``DeltaSignAccumulator/take()`` follows.
    public func take() -> MotionSourceTimingSample {
        let count = deltas.exchange(0, ordering: .relaxed)
        let gapCount = gaps.exchange(0, ordering: .relaxed)
        let gapSum = gapTotal.exchange(0, ordering: .relaxed)
        let gapMax = gapWorst.exchange(0, ordering: .relaxed)
        let workSum = workTotal.exchange(0, ordering: .relaxed)
        let workMax = workWorst.exchange(0, ordering: .relaxed)
        var sample = MotionSourceTimingSample()
        sample.count = count
        sample.meanGapMilliseconds = gapCount > 0
            ? Double(gapSum) / Double(gapCount) / 1_000_000 : 0
        sample.worstGapMilliseconds = Double(gapMax) / 1_000_000
        sample.meanWorkMilliseconds = count > 0
            ? Double(workSum) / Double(count) / 1_000_000 : 0
        sample.worstWorkMilliseconds = Double(workMax) / 1_000_000
        return sample
    }

    /// Raises a maximum without a lock. The loop retries only when another
    /// thread raised the same slot in between, which on a serial handler queue
    /// does not happen; it is here because the type is `Sendable` and nothing
    /// stops two sources sharing one instance.
    private static func raise(_ slot: borrowing Atomic<UInt64>, to value: UInt64) {
        var current = slot.load(ordering: .relaxed)
        while value > current {
            let (exchanged, original) = slot.compareExchange(
                expected: current, desired: value, ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }
}

/// One window of ``MotionSourceTiming``.
public struct MotionSourceTimingSample: Sendable, Equatable {
    /// Deltas the handler carried this window. Zero means this source was not
    /// the one delivering, not that the mouse was still.
    public var count = 0
    /// Mean interval between consecutive deltas, milliseconds.
    public var meanGapMilliseconds = 0.0
    /// The widest interval this window, excluding pauses over
    /// ``MotionSourceTiming/idleGapNanoseconds``.
    public var worstGapMilliseconds = 0.0
    /// Mean time from handler entry to the send returning, milliseconds.
    public var meanWorkMilliseconds = 0.0
    /// The worst single pass through the handler this window.
    public var worstWorkMilliseconds = 0.0

    public init() {}
}

/// Both motion paths' windows, taken together so a reader can see which one was
/// carrying deltas and which one was being ignored.
public struct MotionSourceTimingSamples: Sendable, Equatable {
    public var appKit = MotionSourceTimingSample()
    public var gameController = MotionSourceTimingSample()

    public init(appKit: MotionSourceTimingSample = MotionSourceTimingSample(),
                gameController: MotionSourceTimingSample = MotionSourceTimingSample()) {
        self.appKit = appKit
        self.gameController = gameController
    }
}
