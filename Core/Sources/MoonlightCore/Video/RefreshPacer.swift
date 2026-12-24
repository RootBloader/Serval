/// Books each decoded frame for one refresh of the display, so that two don't
/// land in one refresh and none in the next.
///
/// Every paced sample carries a display time, and macOS shows it on the first
/// refresh at or after that time. A refresh's slot runs from the refresh the
/// display link reported to the next one. A frame that arrives in a slot is
/// booked for it, and the presenter stamps the sample with the middle of the
/// slot after it, so the frame reaches the display two refreshes after its own
/// slot opened. Two frames booked for one refresh cost the first of them, and
/// a refresh with none repeats the picture before it.
///
/// A frame goes out at once when its slot has none yet. A second frame in one
/// slot is held until the next refresh, and so is one that arrives in the last
/// `handoverLead` of a slot. A stream with fewer frames than the display has
/// refreshes always has a free slot ahead, so there the late frame goes out at
/// once, booked for the next slot. A stream with more frames than that hands
/// over its newest one at the same moment of every refresh.
///
/// Samples marked display-immediately replace the picture when they're handed
/// over, and macOS picks the frame for each refresh 0.46 to 1.16 ms after the
/// refresh before it (0.5 to 2.0 ms on a 60 Hz built-in panel). One frame per
/// refresh handed over as it picked lost up to 38 frames a second at 240 Hz &
/// 58 of 60 at 60 Hz. Stamped, the same moments lost 0.1 to 0.9 & 0.4.
///
/// All times are nanoseconds on the `mach_absolute_time` clock.
struct RefreshPacer {
    /// A refresh the display link reported, and the time between two of them.
    struct Refresh: Equatable {
        let time: Int64
        let period: Int64

        /// When the slot `now` is in opened: the last refresh at or before
        /// `now`, counted from the reported one in either direction.
        func opening(at now: Int64) -> Int64 {
            var count = (now - time) / period
            if (now - time) % period < 0 { count -= 1 }
            return time + count * period
        }

        /// The last moment a frame can arrive and be booked for the slot that
        /// opened at `opening`.
        func closing(after opening: Int64) -> Int64 {
            opening + period - RefreshPacer.handoverLead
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

    /// A slot stops taking frames this long before the next refresh. macOS
    /// picks the frame for a refresh from 0.46 ms after the refresh before it,
    /// & handing a sample over takes up to 0.25 ms, so the last frame a slot
    /// takes reaches the layer 0.36 ms before its pick.
    static let handoverLead: Int64 = 150_000
    /// When frames outnumber refreshes, the newest is taken this long before
    /// the next refresh & booked for the slot that's ending. The hold's own
    /// wakeup costs up to 0.2 ms of it, which leaves 0.25 ms before the slot
    /// stops taking frames.
    static let newestFrameLead: Int64 = 600_000

    /// Holding one frame makes the next arrive while its slot is taken, so
    /// holding carries on by itself. It ends once every frame for this long
    /// arrived early enough to go straight out. The frame that ends it is
    /// booked for the slot the last held frame got, which costs that held
    /// frame, so ending it too readily loses one each time arrivals move back
    /// across the end of a slot.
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
    /// The opening of the slot the last frame handed over was booked for. The
    /// presenter works out the sample's display time from it.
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
            let newest = opening + refresh.period - Self.newestFrameLead
            return hold(until: now < newest ? newest : newest + refresh.period)
        }

        // A frame that arrived after the closing was booked for the slot after
        // this one, so that booking counts as well as one for this slot.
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
