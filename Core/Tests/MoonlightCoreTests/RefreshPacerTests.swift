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
                    handovers.append(Handover(time: wakeup, frame: frame - 1))
                }
            }
            if pacer.frameArrived(at: now, refresh: refresh) == .show {
                handovers.append(Handover(time: now, frame: frame))
            }
        }
        return handovers
    }

    /// The share of refreshes that repeat a picture, when drawing starts
    /// 0.53 ms after each refresh and takes what it was given 0.5 ms earlier.
    private func repeatedShare(_ handovers: [Handover], period: Int64) -> Double {
        var next = 0
        var repeats = 0
        let first = handovers[0].time / period + 2
        let last = handovers[handovers.count - 1].time / period
        for refresh in first..<last {
            let cutoff = refresh * period + 30_000
            var isNew = false
            while next < handovers.count, handovers[next].time <= cutoff {
                isNew = handovers[next].time > cutoff - period
                next += 1
            }
            if !isNew { repeats += 1 }
        }
        return Double(repeats) / Double(last - first)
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
    func fewRefreshesRepeatWhereverTheStreamLands(period: Int64, jitter: Int64) {
        var worstAtOnce = 0.0
        var worst = (share: 0.0, offset: Int64(0))
        for offset in stride(from: 0, to: period, by: 100_000) {
            let arrivals = stream(every: period, offset: offset, jitter: jitter, frames: 1000)
            let atOnce = arrivals.enumerated().map { Handover(time: $0.element, frame: $0.offset) }
            worstAtOnce = max(worstAtOnce, repeatedShare(atOnce, period: period))
            let share = repeatedShare(pace(arrivals, period: period), period: period)
            if share > worst.share { worst = (share, offset) }
        }
        #expect(worst.share < 0.03, "at \(worst.offset) ns")
        // The model has to reproduce the loss for the check above to mean anything.
        #expect(worstAtOnce > 0.15)
    }

    @Test func framesWellBeforeTheCutoffAreNeverHeld() {
        let arrivals = stream(every: Self.at240, offset: 2_000_000, jitter: 600_000)
        #expect(pace(arrivals, period: Self.at240).map(\.time) == arrivals)
    }

    @Test func aFrameTooCloseToTheCutoffWaitsForTheNextRefresh() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let closing = refresh.closing(after: RefreshPacer.opensAfterRefresh)
        #expect(closing == Self.at240 - RefreshPacer.closesBeforeRefresh)
        var early = RefreshPacer()
        #expect(early.frameArrived(at: closing, refresh: refresh) == .show)
        var late = RefreshPacer()
        #expect(late.frameArrived(at: closing + 1, refresh: refresh)
                == .hold(until: Self.at240 + RefreshPacer.opensAfterRefresh))
    }

    @Test func aSecondFrameInOneRefreshWaitsAndTheNewestTakesItsPlace() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let next = Self.at240 + RefreshPacer.opensAfterRefresh
        var pacer = RefreshPacer()
        #expect(pacer.frameArrived(at: 1_000_000, refresh: refresh) == .show)
        #expect(pacer.frameArrived(at: 2_000_000, refresh: refresh) == .hold(until: next))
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
        #expect(handovers.last == Handover(time: arrivals[199], frame: 199))
        // Ending the hold gives one refresh two frames.
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        let openings = Set(handovers.map { refresh.opening(at: $0.time) })
        #expect(openings.count == arrivals.count - 1)
    }

    @Test func aStreamFasterThanTheDisplayShowsItsNewestFrame() {
        let arrivals = stream(every: Self.at240, offset: 1_000_000, jitter: 300_000)
        let handovers = pace(arrivals, period: Self.at60).filter { $0.frame > 400 }
        for (handover, next) in zip(handovers, handovers.dropFirst()) {
            // The timer's own lateness is all that varies.
            #expect(abs(next.time - handover.time - Self.at60) <= 100_000)
        }
        for handover in handovers {
            #expect(handover.time - arrivals[handover.frame] < Self.at240 + 600_000)
        }
    }

    /// Once the first few frames have shown the rate, nothing is held.
    @Test(arguments: [(at60, at240), (at60, at120), (at90, at120)])
    func aStreamWithRefreshesToSpareNeverWaits(interval: Int64, period: Int64) {
        for step in 0..<8 {
            let arrivals = stream(every: interval, offset: period * Int64(step) / 8, jitter: 600_000)
            let handovers = pace(arrivals, period: period).filter { $0.frame > 100 }
            #expect(handovers.map(\.time) == Array(arrivals.dropFirst(101)))
        }
    }

    /// Too late for one refresh, it's for the next, which then takes no other.
    @Test func aFrameShownAfterTheClosingFillsTheNextRefresh() {
        let refresh = RefreshPacer.Refresh(time: 0, period: Self.at240)
        var pacer = RefreshPacer()
        for frame in 0..<100 { _ = pacer.frameArrived(at: Self.at60 * Int64(frame) + 1_000_000, refresh: refresh) }
        let opening = 400 * Self.at240 + RefreshPacer.opensAfterRefresh
        let late = refresh.closing(after: opening) + 100_000
        #expect(pacer.frameArrived(at: late, refresh: refresh) == .show)
        #expect(pacer.filledOpening == opening + Self.at240)
        let afterNext = opening + 2 * Self.at240
        #expect(pacer.frameArrived(at: late + 200_000, refresh: refresh) == .hold(until: afterNext))
        #expect(pacer.frameArrived(at: opening + Self.at240 + 1, refresh: refresh) == .keepHolding)
    }

    @Test(arguments: [at60, at120, at240])
    func oneLateFrameNeverDelaysTheStreamForLong(period: Int64) {
        var arrivals = stream(every: period, offset: 2_000_000, jitter: 300_000, frames: 600)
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
        var arrivals = stream(every: period, offset: 1_500_000, jitter: 300_000, frames: 500)
        let end = 200 + late
        for frame in 200..<end { arrivals[frame] = arrivals[end] - Int64(end - frame) * 1_000_000 }
        let settled = end + RefreshPacer.framesBeforeRelease(period: period) + 2
        let after = pace(arrivals, period: period).filter { $0.frame > settled }
        #expect(after.map(\.time) == Array(arrivals.dropFirst(settled + 1)))
    }

    @Test func refreshesBeforeTheReportedOneCountToo() {
        let refresh = RefreshPacer.Refresh(time: 100 * Self.at240, period: Self.at240)
        let first = 100 * Self.at240 + RefreshPacer.opensAfterRefresh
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
        let opening = Self.at240 + RefreshPacer.opensAfterRefresh
        #expect(pacer.frameArrived(at: Self.at240 - 1, refresh: before) == .hold(until: opening))
        pacer.holdEnded(at: opening, refresh: after)
        #expect(pacer.filledOpening == opening + 20_000)
        #expect(pacer.frameArrived(at: opening + 500_000, refresh: after)
                == .hold(until: opening + Self.at240 + 20_000))
    }
}
