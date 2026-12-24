import Testing
@testable import MoonlightCore

@Suite struct RefreshPacerTests {
    private static let at240: Int64 = 4_166_667
    private static let at120: Int64 = 8_333_333
    private static let at90: Int64 = 11_111_111
    private static let at60: Int64 = 16_666_667

    /// Repeatable jitter, spread evenly over ±`reach`.
    private struct Jitter {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next(_ reach: Int64) -> Int64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int64(state % UInt64(2 * reach + 1)) - reach
        }
    }

    private struct Handover: Equatable {
        let time: Int64
        let frame: Int
        /// The opening of the refresh the pacer booked it for.
        let booked: Int64
    }

    /// Does what the presenter does with each decision. Its timer runs up to
    /// 0.12 ms late, so a frame can arrive after a hold was due and before it
    /// ends.
    private func pace(_ arrivals: [Int64], period: Int64) -> [Handover] {
        let refresh = RefreshPacer.Refresh(time: 0, period: period)
        var pacer = RefreshPacer()
        var lateness = Jitter()
        var wakeup: Int64 = 0
        var handovers: [Handover] = []
        for (frame, now) in arrivals.enumerated() {
            if let until = pacer.heldUntil {
                if wakeup < until { wakeup = until + 70_000 + lateness.next(50_000) }
                if wakeup <= now {
                    pacer.holdEnded(at: wakeup, refresh: refresh)
                    handovers.append(Handover(time: wakeup, frame: frame - 1, booked: pacer.filledOpening ?? 0))
                }
            }
            if pacer.frameArrived(at: now, refresh: refresh) == .show {
                handovers.append(Handover(time: now, frame: frame, booked: pacer.filledOpening ?? 0))
            }
        }
        return handovers
    }

    /// Every frame handed over the moment it arrives, booked for the refresh
    /// it arrived in.
    private func unpaced(_ arrivals: [Int64], period: Int64) -> [Handover] {
        let refresh = RefreshPacer.Refresh(time: 0, period: period)
        return arrivals.enumerated().map {
            Handover(time: $0.element, frame: $0.offset, booked: refresh.opening(at: $0.element))
        }
    }

    /// What the display makes of the bookings. Each sample is stamped for the
    /// refresh it was booked for, so a refresh shows the last frame booked for
    /// it: one with no booking repeats the picture before it, & every other
    /// frame booked for one refresh is lost.
    private func display(_ handovers: [Handover], period: Int64) -> (repeated: Int, lost: Int, refreshes: Int) {
        let booked = handovers.map { $0.booked / period }
        let filled = Set(booked).count
        let refreshes = Int(booked[booked.count - 1] - booked[0]) + 1
        return (refreshes - filled, booked.count - filled, refreshes)
    }

    /// Mean time from a frame's arrival to its handover.
    private func meanWait(_ handovers: [Handover], _ arrivals: [Int64]) -> Double {
        let total = handovers.reduce(0) { $0 + $1.time - arrivals[$1.frame] }
        return Double(total) / Double(handovers.count)
    }

    private func stream(every interval: Int64, offset: Int64, jitter reach: Int64,
                        frames: Int = 4000) -> [Int64] {
        var jitter = Jitter()
        return (0..<frames).map { interval * (Int64($0) + 10) + offset + jitter.next(reach) }
    }

    /// Steps of 0.1 ms, because the offsets that lose frames can span under a
    /// millisecond of a 16.7 ms refresh.
    @Test(arguments: [(at60, 600_000), (at60, 1_500_000), (at120, 600_000), (at240, 600_000)] as [(Int64, Int64)])
    func fewRefreshesRepeatOrLoseAFrameWhereverTheStreamLands(period: Int64, jitter: Int64) {
        var worstUnpaced = 0.0
        var worst = (share: 0.0, offset: Int64(0))
        for offset in stride(from: 0, to: period, by: 100_000) {
            let arrivals = stream(every: period, offset: offset, jitter: jitter, frames: 1000)
            let atOnce = display(unpaced(arrivals, period: period), period: period)
            worstUnpaced = max(worstUnpaced, Double(atOnce.repeated) / Double(atOnce.refreshes))
            let handovers = pace(arrivals, period: period)
            // Each is handed over before the refresh it's booked for stops
            // taking frames.
            #expect(handovers.allSatisfy { $0.time <= $0.booked + period - RefreshPacer.handoverLead })
            let paced = display(handovers, period: period)
            let share = Double(paced.repeated + paced.lost) / Double(paced.refreshes)
            if share > worst.share { worst = (share, offset) }
        }
        #expect(worst.share < 0.01, "at \(worst.offset) ns")
        // The model has to reproduce the loss for the check above to mean anything.
        #expect(worstUnpaced > 0.15)
    }

    /// A frame goes out when it arrives, up to 0.15 ms before the next
    /// refresh, booked for the refresh it arrived in.
    @Test func aFrameGoesOutAtAnyMomentOfItsRefresh() {
        for offset in stride(from: Int64(0), through: Self.at240 - RefreshPacer.handoverLead, by: 50_000) {
            let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
            var pacer = RefreshPacer()
            #expect(pacer.frameArrived(at: 10 * Self.at240 + offset, refresh: refresh) == .show, "at \(offset) ns")
            #expect(pacer.filledOpening == 10 * Self.at240)
        }
    }

    @Test func framesInTheMiddleOfARefreshAreNeverHeld() {
        let arrivals = stream(every: Self.at240, offset: 2_000_000, jitter: 600_000)
        let handovers = pace(arrivals, period: Self.at240)
        #expect(handovers.map(\.time) == arrivals)
        let shown = display(handovers, period: Self.at240)
        #expect(shown.repeated == 0)
        #expect(shown.lost == 0)
    }

    @Test func aFrameTooCloseToTheNextRefreshWaitsForIt() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let closing = refresh.closing(after: 0)
        #expect(closing == Self.at240 - RefreshPacer.handoverLead)
        var early = RefreshPacer()
        #expect(early.frameArrived(at: closing, refresh: refresh) == .show)
        #expect(early.filledOpening == 0)
        var late = RefreshPacer()
        #expect(late.frameArrived(at: closing + 1, refresh: refresh) == .hold(until: Self.at240))
        late.holdEnded(at: Self.at240, refresh: refresh)
        #expect(late.filledOpening == Self.at240)
    }

    @Test func aSecondFrameInOneRefreshWaitsAndTheNewestTakesItsPlace() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let next = Self.at240
        var pacer = RefreshPacer()
        #expect(pacer.frameArrived(at: 500_000, refresh: refresh) == .show)
        #expect(pacer.frameArrived(at: 1_000_000, refresh: refresh) == .hold(until: next))
        #expect(pacer.frameArrived(at: 3_500_000, refresh: refresh) == .keepHolding)
        pacer.holdEnded(at: next, refresh: refresh)
        #expect(pacer.filledOpening == next)
        // The held frame used up the refresh that just opened.
        #expect(pacer.frameArrived(at: next + 2_000_000, refresh: refresh) == .hold(until: next + Self.at240))
    }

    @Test func holdingEndsOnceFramesArriveEarlyAgain() {
        var arrivals = stream(every: Self.at240, offset: 2_000_000, jitter: 100_000, frames: 200)
        arrivals[50] = Self.at240 * 61 - 100_000
        let handovers = pace(arrivals, period: Self.at240)
        let held = handovers.filter { $0.time != arrivals[$0.frame] }
        #expect(!held.isEmpty)
        #expect(held.allSatisfy { (50...(50 + RefreshPacer.framesBeforeRelease(period: Self.at240))).contains($0.frame) })
        #expect(handovers.last?.frame == 199)
        #expect(handovers.last?.time == arrivals[199])
        // The late frame left one refresh without a frame, & ending the hold
        // gave one refresh two.
        let shown = display(handovers, period: Self.at240)
        #expect(handovers.count == arrivals.count)
        #expect(shown.repeated == 1)
        #expect(shown.lost == 1)
    }

    @Test func aStreamFasterThanTheDisplayShowsItsNewestFrame() {
        let arrivals = stream(every: Self.at240, offset: 1_000_000, jitter: 300_000)
        let handovers = pace(arrivals, period: Self.at60).filter { $0.frame > 400 }
        for (handover, next) in zip(handovers, handovers.dropFirst()) {
            // The timer's own lateness is all that varies.
            #expect(abs(next.time - handover.time - Self.at60) <= 100_000)
            #expect(next.booked - handover.booked == Self.at60)
        }
        for handover in handovers {
            #expect(handover.time - arrivals[handover.frame] < Self.at240 + 600_000)
            // Handed over in the refresh it's booked for, before that stops
            // taking frames.
            #expect((0...Self.at60 - RefreshPacer.handoverLead).contains(handover.time - handover.booked))
        }
    }

    /// Once the first few frames have shown the rate, nothing is held, & each
    /// frame is booked for a refresh no other has.
    @Test(arguments: [(at60, at240), (at60, at120), (at90, at120), (5_555_556, at240)] as [(Int64, Int64)])
    func aStreamWithRefreshesToSpareNeverWaitsOrSharesARefresh(interval: Int64, period: Int64) {
        for step in 0..<16 {
            let arrivals = stream(every: interval, offset: period * Int64(step) / 16, jitter: 600_000)
            let handovers = pace(arrivals, period: period).filter { $0.frame > 100 }
            #expect(handovers.map(\.time) == Array(arrivals.dropFirst(101)), "step \(step)")
            #expect(display(handovers, period: period).lost == 0, "step \(step)")
        }
    }

    /// Too late for one refresh, it's for the next, which then takes no other.
    @Test func aFrameShownAfterTheClosingFillsTheNextRefresh() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        var pacer = RefreshPacer()
        for frame in 0..<100 { _ = pacer.frameArrived(at: Self.at60 * Int64(frame) + 2_000_000, refresh: refresh) }
        let opening = 400 * Self.at240
        let late = refresh.closing(after: opening) + 50_000
        #expect(pacer.frameArrived(at: late, refresh: refresh) == .show)
        #expect(pacer.filledOpening == opening + Self.at240)
        let afterNext = opening + 2 * Self.at240
        #expect(pacer.frameArrived(at: late + 50_000, refresh: refresh) == .hold(until: afterNext))
        #expect(pacer.frameArrived(at: opening + Self.at240 + 1, refresh: refresh) == .keepHolding)
    }

    /// A hold's timer that runs three quarters of a refresh late books the
    /// refresh after the one it waited for. That refresh has its frame, so the
    /// next one waits, however long after the handover it arrives.
    @Test func aRefreshBookedByALateHoldTakesNoOtherFrame() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at120)
        var pacer = RefreshPacer()
        for frame in 0..<200 {
            #expect(pacer.frameArrived(at: Self.at90 * Int64(frame) + 1_000_000, refresh: refresh) == .show)
        }
        let last = Self.at90 * 199 + 1_000_000
        let waitedFor = refresh.opening(at: last) + Self.at120
        #expect(pacer.frameArrived(at: last + 1_000_000, refresh: refresh) == .hold(until: waitedFor))
        pacer.holdEnded(at: waitedFor + Self.at120 * 4 / 5, refresh: refresh)
        #expect(pacer.filledOpening == waitedFor + Self.at120)
        #expect(pacer.frameArrived(at: waitedFor + 2 * Self.at120 - 300_000, refresh: refresh)
                == .hold(until: waitedFor + 2 * Self.at120))
    }

    @Test(arguments: [at60, at120, at240])
    func oneLateFrameNeverDelaysTheStreamForLong(period: Int64) {
        var arrivals = stream(every: period, offset: 1_000_000, jitter: 300_000, frames: 600)
        // Late enough to land in the next frame's refresh.
        arrivals[300] = arrivals[301] - 500_000
        let held = pace(arrivals, period: period).filter { $0.time != arrivals[$0.frame] }
        #expect(!held.isEmpty)
        #expect(Int64(held.count) * period <= 110_000_000)
    }

    /// Just under the refresh period, frames arrive too often for a hold ever
    /// to end, so the pacer has to treat them as outrunning the display.
    @Test(arguments: [0.92, 0.946, 0.96])
    func aSlightlyFasterStreamGainsNoStandingDelay(ratio: Double) {
        for period in [Self.at60, Self.at120, Self.at240] {
            let interval = Int64(Double(period) * ratio)
            let arrivals = stream(every: interval, offset: 1_000_000, jitter: 300_000)
            let handovers = pace(arrivals, period: period).filter { $0.frame > 500 }
            // Taking the newest frame at one moment per refresh waits half an
            // interval on average.
            #expect(meanWait(handovers, arrivals) < Double(interval) * 0.6, "period \(period)")
        }
    }

    @Test(arguments: [(at60, 15), (at60, 30), (at240, 60)])
    func aStallAndItsBurstDontLookLikeAFasterStream(period: Int64, late: Int) {
        var arrivals = stream(every: period, offset: 900_000, jitter: 300_000, frames: 500)
        let end = 200 + late
        for frame in 200..<end { arrivals[frame] = arrivals[end] - Int64(end - frame) * 1_000_000 }
        let settled = end + RefreshPacer.framesBeforeRelease(period: period) + 2
        let after = pace(arrivals, period: period).filter { $0.frame > settled }
        #expect(after.map(\.time) == Array(arrivals.dropFirst(settled + 1)))
    }

    @Test func refreshesBeforeTheReportedOneCountToo() {
        let first = 100 * Self.at240
        let refresh = RefreshPacer.Refresh(time: first, period: Self.at240)
        #expect(refresh.opening(at: first) == first)
        #expect(refresh.opening(at: first - 1) == first - Self.at240)
        #expect(refresh.opening(at: first - Self.at240) == first - Self.at240)
        #expect(refresh.opening(at: first + 3 * Self.at240 + 1) == first + 3 * Self.at240)
    }

    /// The link reports each refresh a few microseconds off the last one.
    @Test func aHoldFillsTheRefreshItWaitedFor() {
        let before = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let after = RefreshPacer.Refresh(time: 20_000, period: Self.at240)
        var pacer = RefreshPacer()
        let opening = Self.at240
        #expect(pacer.frameArrived(at: Self.at240 - 1, refresh: before) == .hold(until: opening))
        pacer.holdEnded(at: opening, refresh: after)
        #expect(pacer.filledOpening == opening + 20_000)
        #expect(pacer.frameArrived(at: opening + 500_000, refresh: after)
                == .hold(until: opening + Self.at240 + 20_000))
    }
}
