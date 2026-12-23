import Foundation

/// How long input events waited between macOS stamping them and Serval handing
/// them to the protocol core.
///
/// ### Why a fixed reservoir rather than a list
///
/// This is fed from inside AppKit's event dispatch, on the main thread, once
/// per mouse move. At the 4,934 events per second a high-rate mouse produces,
/// a growing array would allocate on the hottest path in the app to compute a
/// number nobody reads more than once a second. So it keeps a fixed buffer,
/// overwrites the oldest sample once full, and sorts a copy only when somebody
/// asks. Recording a sample is two stores and an add.
///
/// ### What the number means
///
/// `NSEvent.timestamp` is seconds since boot on the same clock as
/// `ProcessInfo.systemUptime`, which is what makes the subtraction meaningful.
/// It is stamped when the window server received the event, so the age covers
/// the hop into this process and everything Serval does before the send, and
/// not the keyboard's own scan rate, the network, or the host.
public struct InputAgeStatistics: Sendable, Equatable {
    /// 512 samples covers half a second of a 1,000 Hz mouse and costs 4 KB.
    /// The overlay samples once a second, so a busy window keeps the most
    /// recent half-second rather than an average of everything since launch,
    /// which is the more useful half anyway.
    public static let capacity = 512

    /// Above this an age is not a measurement, it is a bad timestamp.
    ///
    /// A real event is never a second old: the user would have given up. A
    /// synthesised `NSEvent` carries `timestamp: 0`, which reads as the age of
    /// the machine, and letting those through put eighty-million-millisecond
    /// spikes in the log from the test process and would have taken the median
    /// with them.
    public static let implausibleMilliseconds = 1_000.0

    private var samples = [Double](repeating: 0, count: capacity)
    private var count = 0
    private var next = 0
    /// Every sample since the window opened, not just the ones still held.
    public private(set) var eventCount = 0
    public private(set) var worstMilliseconds = 0.0
    /// The waiting share of the single worst event this window: the split the
    /// spike log prints, kept here too so the per-session diagnostics can
    /// record it without anyone having to catch the log line. A worst event
    /// whose waiting share is most of its age stalled in delivery, before
    /// this app saw it; one whose waiting share is small stalled in here.
    public private(set) var worstWaitingMilliseconds = 0.0
    /// The largest gap between two consecutively delivered events this
    /// window. The tiebreaker between "macOS paused delivery" (gap matches
    /// the worst age: nothing arrived while the event sat) and "delivery
    /// ticked along but one event carried an ancient timestamp" (gap stays
    /// at the normal few milliseconds), which need different fixes.
    public private(set) var maxDeliveryGapMilliseconds = 0.0
    private var lastDeliveredAt = 0.0
    /// The motion magnitude (|dx| + |dy|) of the single worst-age event this
    /// window. An ancient-stamped event carrying a large delta is bunched
    /// motion, a real lurch on its way to the host; one carrying a tiny
    /// delta is a stale stamp on an ordinary event, and the felt lag has to
    /// be looked for somewhere else.
    public private(set) var worstDeltaMagnitude = 0.0
    /// Total motion magnitude recorded this window, the denominator that
    /// says how much of a second's movement sat inside its late events.
    public private(set) var deltaTotal = 0.0

    public init() {}

    /// The share of the total spent before the event reached this app, which is
    /// the half Serval cannot do anything about.
    public private(set) var waitingMilliseconds = 0.0
    private var waitingTotal = 0.0

    /// Records one event's age in milliseconds. Anything negative or not finite
    /// is dropped: a clock that went backwards is not a measurement.
    ///
    /// `waitingMilliseconds` is the part of it spent between the window server
    /// stamping the event and this app being handed it. `deliveredAt` is the
    /// handler's own uptime stamp for this event, used only to measure the
    /// gap to the previous delivery; zero skips the gap.
    public mutating func record(milliseconds: Double, waitingMilliseconds waiting: Double = 0,
                                deliveredAt: Double = 0, deltaMagnitude: Double = 0) {
        guard milliseconds.isFinite, milliseconds >= 0,
              milliseconds < Self.implausibleMilliseconds else { return }
        if deltaMagnitude.isFinite, deltaMagnitude > 0 {
            deltaTotal += deltaMagnitude
        }
        if deliveredAt > 0 {
            if lastDeliveredAt > 0 {
                let gap = (deliveredAt - lastDeliveredAt) * 1000
                if gap > maxDeliveryGapMilliseconds, gap < Self.implausibleMilliseconds {
                    maxDeliveryGapMilliseconds = gap
                }
            }
            lastDeliveredAt = deliveredAt
        }
        if waiting.isFinite, waiting >= 0 {
            waitingTotal += waiting
            waitingMilliseconds = waitingTotal / Double(eventCount + 1)
        }
        samples[next] = milliseconds
        next = (next + 1) % Self.capacity
        if count < Self.capacity { count += 1 }
        eventCount += 1
        if milliseconds > worstMilliseconds {
            worstMilliseconds = milliseconds
            worstWaitingMilliseconds = (waiting.isFinite && waiting >= 0) ? waiting : 0
            worstDeltaMagnitude = (deltaMagnitude.isFinite && deltaMagnitude >= 0) ? deltaMagnitude : 0
        }
    }

    /// Forgets everything, which the once-a-second sampler does so each sample
    /// describes its own second rather than the whole session.
    public mutating func reset() {
        count = 0
        next = 0
        eventCount = 0
        worstMilliseconds = 0
        worstWaitingMilliseconds = 0
        waitingMilliseconds = 0
        waitingTotal = 0
        maxDeliveryGapMilliseconds = 0
        worstDeltaMagnitude = 0
        deltaTotal = 0
        // lastDeliveredAt survives the reset on purpose: the first event of a
        // new window still has a real gap to the last event of the old one.
    }

    public var isEmpty: Bool { count == 0 }

    public var medianMilliseconds: Double { percentile(0.5) }

    public var percentile95Milliseconds: Double { percentile(0.95) }

    /// Linear interpolation between ranks, the same shape
    /// `StreamSessionRecorder` uses, so a number here and a number there mean
    /// the same thing.
    public func percentile(_ fraction: Double) -> Double {
        guard count > 0 else { return 0 }
        let sorted = samples.prefix(count).sorted()
        let rank = fraction * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down))
        let high = Int(rank.rounded(.up))
        if low == high { return sorted[low] }
        return sorted[low] + (sorted[high] - sorted[low]) * (rank - Double(low))
    }
}
