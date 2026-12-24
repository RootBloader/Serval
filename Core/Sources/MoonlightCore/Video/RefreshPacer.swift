/// Picks when each decoded frame goes to the layer, so that two don't land in
/// one refresh of the display and none in the next.
///
/// macOS draws a refresh from the last contents it was given, and stops taking
/// new ones about 0.5 ms before it starts. Two frames handed over between the
/// same two cutoffs cost the first of them, and a refresh with none repeats
/// the picture before it. Frames that arrive near a cutoff fall on either side
/// of it, so a stream at exactly the display's rate can still lose frames.
///
/// A frame goes out at once when its refresh has none yet and the cutoff isn't
/// close. Otherwise it's held until the next refresh opens. A stream with fewer
/// frames than the display has refreshes loses nothing at a cutoff, so only a
/// second frame in one refresh is held. A stream with more frames than that
/// hands over its newest one at the same moment of every refresh.
///
/// All times are nanoseconds on the `mach_absolute_time` clock.
struct RefreshPacer {
    /// A refresh the display link reported, and the time between two of them.
    struct Refresh: Equatable {
        let time: Int64
        let period: Int64

        /// When the refresh being filled at `now` started taking frames.
        func opening(at now: Int64) -> Int64 {
            let first = time + RefreshPacer.opensAfterRefresh
            var count = (now - first) / period
            if (now - first) % period < 0 { count -= 1 }
            return first + count * period
        }

        /// The last moment to hand a frame over for the refresh that opened at
        /// `opening`.
        func closing(after opening: Int64) -> Int64 {
            opening + period - RefreshPacer.opensAfterRefresh - RefreshPacer.closesBeforeRefresh
        }
    }

    enum Decision: Equatable {
        /// Hand over the newest frame now.
        case show
        /// Hand over the newest frame at this time.
        case hold(until: Int64)
        /// An earlier frame is already held. The newest one takes its place.
        case keepHolding
    }

    /// WindowServer started drawing 0.52 to 0.56 ms after the reported refresh
    /// in every trace at 240 Hz, on macOS 27.
    static let opensAfterRefresh: Int64 = 600_000
    /// Leaves a frame about 0.9 ms before drawing starts. With under 0.5 ms,
    /// most missed the refresh.
    static let closesBeforeRefresh: Int64 = 350_000
    /// When frames outnumber refreshes, the newest is taken this long before
    /// the refresh. The hold's own wakeup costs up to 0.2 ms of it.
    static let newestFrameLead: Int64 = 600_000

    /// Holding one frame makes the next arrive while its refresh is taken, so
    /// holding carries on by itself. It ends once every frame for this long
    /// arrived early enough to go straight out. Its last refresh then gets two
    /// frames, so ending it too readily loses as many as the cutoff does.
    static let earlyTimeBeforeRelease: Int64 = 83_000_000

    static func framesBeforeRelease(period: Int64) -> Int {
        max(5, Int(earlyTimeBeforeRelease / period))
    }

    /// How far ahead of the closing counts as early. At 60 Hz only five frames
    /// decide it, so they need more room.
    static func releaseMargin(period: Int64) -> Int64 {
        max(300_000, period / 8)
    }

    private(set) var heldUntil: Int64?
    /// The opening of the last refresh that was given a frame.
    private(set) var filledOpening: Int64?
    private var earlyFrames = 0
    private var lastArrival: Int64?
    private var averageInterval: Int64 = 0
    private var behind: Int64 = 0
    private var outpacesDisplay = false

    mutating func frameArrived(at now: Int64, refresh: Refresh) -> Decision {
        trackRate(now, period: refresh.period)
        let opening = refresh.opening(at: now)
        let closing = refresh.closing(after: opening)

        if outpacesDisplay {
            guard heldUntil == nil else { return .keepHolding }
            let newest = opening + refresh.period - Self.opensAfterRefresh - Self.newestFrameLead
            return hold(until: now < newest ? newest : newest + refresh.period)
        }

        // A frame shown after the closing fills the refresh after this one.
        let filled = filledOpening.flatMap {
            (-refresh.period / 2..<refresh.period * 3 / 2).contains($0 - opening) ? $0 : nil
        }
        guard heldUntil != nil || filled != nil else {
            earlyFrames = 0
            if now <= closing {
                filledOpening = opening
                return .show
            }
            let hasRefreshesToSpare = averageInterval > refresh.period * 5 / 4
            guard hasRefreshesToSpare else { return hold(until: opening + refresh.period) }
            filledOpening = opening + refresh.period
            return .show
        }

        let isEarly = now <= closing - Self.releaseMargin(period: refresh.period)
        earlyFrames = isEarly ? earlyFrames + 1 : 0
        guard heldUntil == nil else { return .keepHolding }
        if earlyFrames >= Self.framesBeforeRelease(period: refresh.period) {
            earlyFrames = 0
            filledOpening = opening
            return .show
        }
        return hold(until: (filled ?? opening) + refresh.period)
    }

    /// The held frame is being handed over.
    mutating func holdEnded(at now: Int64, refresh: Refresh) {
        heldUntil = nil
        // Each reported refresh moves the openings by a few microseconds, which
        // can put this one just ahead of a wakeup meant for it.
        filledOpening = refresh.opening(at: outpacesDisplay ? now : now + refresh.period / 4)
    }

    private mutating func hold(until time: Int64) -> Decision {
        heldUntil = time
        return .hold(until: time)
    }

    /// Notices a stream faster than the display, such as 120 fps on 60 Hz.
    private mutating func trackRate(_ now: Int64, period: Int64) {
        defer { lastArrival = now }
        guard let lastArrival else {
            averageInterval = period
            return
        }
        let interval = max(now - lastArrival, 0)
        // Frames that catch up after a stall come faster than the stream runs.
        if behind > 0, interval < period {
            behind -= period - interval
            return
        }
        behind = interval > 4 * period ? interval - averageInterval : 0
        // Limited so a pause can't hide the stream's rate for long.
        averageInterval += (min(interval, 16 * period) - averageInterval) / 64
        outpacesDisplay = averageInterval < period * (outpacesDisplay ? 99 : 97) / 100
    }
}
