import Foundation
import Testing
@testable import MoonlightCore

/// Which source owes the host each sample of game motion, judged on when the
/// movement happened rather than when the main thread got to it.
///
/// Every test here runs the same small model of the two paths. A device
/// reports on a fixed grid. GameController's copy of a report reaches its
/// handler at the report's own time, AppKit's copy is processed `lateness`
/// later, & the host is sent a GameController delta only while
/// GameController is the published source. Each report moves one count, so
/// the counts the host received are the distance, & comparing them against
/// the number of reports says whether any were sent twice or dropped.
@Suite struct GameControllerSilenceTests {
    /// One device, as both paths see it.
    private struct Device {
        /// Seconds between reports: 0.000125 for 8 kHz, 0.008 for 125 Hz.
        var interval: TimeInterval
        /// The hand moves from here to `stop`.
        var start: TimeInterval
        var stop: TimeInterval
        /// When GameController delivers this device's reports. Outside it the
        /// source lists the mouse & delivers nothing.
        var gameControllerFrom: TimeInterval = -.infinity
        var gameControllerUntil: TimeInterval = .infinity

        var reports: [TimeInterval] {
            let count = Int(((stop - start) / interval).rounded(.down))
            return (0...count).map { start + Double($0) * interval }
        }

        func gameControllerDelivers(_ report: TimeInterval) -> Bool {
            report >= gameControllerFrom && report <= gameControllerUntil
        }
    }

    private struct Outcome {
        /// Counts the host received from each source.
        var fromGameController = 0.0
        var fromAppKit = 0.0
        /// When each handover was decided, on the main thread's clock.
        var fellBackAt: [TimeInterval] = []
        var revivedAt: [TimeInterval] = []
        var flips: [GameControllerSilence.Flip] = []
        var verdicts: [GameControllerSilence.Verdict] = []

        var received: Double { fromGameController + fromAppKit }
    }

    /// Runs `device` through `silence` with the main thread `lateness`
    /// behind, & returns what the host was sent.
    private func run(_ device: Device,
                     lateness: TimeInterval,
                     silence: inout GameControllerSilence,
                     earlier: GCMouseActivity = GCMouseActivity(),
                     judgesSilence: Bool = true) -> Outcome {
        var outcome = Outcome()
        var gameControllerSends = !silence.isSilent
        var activity = earlier
        let reports = device.reports
        var delivered = 0
        for report in reports {
            let processedAt = report + lateness
            // Everything GameController delivered by the time the main thread
            // reaches this sample. Its queue doesn't wait for the main thread.
            while delivered < reports.count, reports[delivered] <= processedAt {
                let arrival = reports[delivered]
                delivered += 1
                guard device.gameControllerDelivers(arrival) else { continue }
                if arrival - activity.lastDeltaAt > GCMouseActivity.pause {
                    activity.runStartedAt = arrival
                }
                activity.lastDeltaAt = arrival
                activity.deltas += 1
                if gameControllerSends { outcome.fromGameController += 1 }
            }
            let verdict = silence.appKitSample(deltaX: 1,
                                               deltaY: 0,
                                               eventTime: report,
                                               now: processedAt,
                                               activity: activity,
                                               judgesSilence: judgesSilence)
            outcome.verdicts.append(verdict)
            switch verdict {
            case .covered:
                break
            case .send, .carry:
                outcome.fromAppKit += 1
            case .fellBack(let flip):
                outcome.fromAppKit += flip.carriedX
                outcome.fellBackAt.append(processedAt)
                outcome.flips.append(flip)
                gameControllerSends = false
                silence.gameControllerStopped(lastDeltaAt: activity.lastDeltaAt)
            case .revived(let flip):
                outcome.fromAppKit += 1
                outcome.revivedAt.append(processedAt)
                outcome.flips.append(flip)
                gameControllerSends = true
            }
        }
        // GameController's deliveries don't stop when AppKit's samples do.
        while delivered < reports.count {
            if device.gameControllerDelivers(reports[delivered]), gameControllerSends {
                outcome.fromGameController += 1
            }
            delivered += 1
        }
        return outcome
    }

    /// A source that has already gone silent, the way a dead GameController
    /// leaves it: a trackpad moved for 300 ms & nothing was delivered.
    private func silenced(at start: TimeInterval) -> GameControllerSilence {
        var silence = GameControllerSilence()
        let outcome = run(Device(interval: 0.008, start: start, stop: start + 0.3,
                                 gameControllerUntil: -.infinity),
                          lateness: 0.001,
                          silence: &silence)
        #expect(outcome.fellBackAt.count == 1)
        #expect(silence.isSilent)
        return silence
    }

    // MARK: - A late main thread is not a silent source

    /// An 8 kHz mouse moves for a second & stops, with the main thread
    /// 150 ms behind. GameController's count stops rising at the stop while
    /// 1,200 AppKit samples from before it are still draining. Counted
    /// against the time they're processed, the eighth of those after 100 ms
    /// would read as silence.
    @Test(arguments: [0.0, 0.004, 0.1, 0.15, 0.4])
    func aStoppedHandBehindALateMainThreadDoesNotFallBack(lateness: TimeInterval) {
        var silence = GameControllerSilence()
        let device = Device(interval: 0.000_125, start: 10, stop: 11)
        let outcome = run(device, lateness: lateness, silence: &silence)

        #expect(outcome.fellBackAt.isEmpty)
        #expect(!silence.isSilent)
        #expect(outcome.verdicts.allSatisfy { $0 == .covered })
        // GameController sent every report once & AppKit sent none again.
        #expect(outcome.fromGameController == Double(device.reports.count))
        #expect(outcome.fromAppKit == 0)
    }

    /// The same with the 125 Hz trackpad, whose backlog is 19 samples deep at
    /// 150 ms: more than the eight a fallback needs, across more than its
    /// 100 ms.
    @Test func aStoppedTrackpadBehindALateMainThreadDoesNotFallBack() {
        var silence = GameControllerSilence()
        let device = Device(interval: 0.008, start: 10, stop: 11)
        let outcome = run(device, lateness: 0.15, silence: &silence)

        #expect(outcome.fellBackAt.isEmpty)
        #expect(outcome.received == Double(device.reports.count))
    }

    /// Movement that pauses & resumes while the main thread is behind: each
    /// pause leaves a backlog older than GameController's last delta.
    @Test func pausesInsideALateBacklogAreNotSilenceEither() {
        var silence = GameControllerSilence()
        var total = 0
        var received = 0.0
        var activity = GCMouseActivity()
        for burst in 0..<5 {
            let start = 10 + Double(burst) * 0.4
            let device = Device(interval: 0.001, start: start, stop: start + 0.2)
            let outcome = run(device, lateness: 0.12, silence: &silence, earlier: activity)
            activity = GCMouseActivity(deltas: activity.deltas + device.reports.count,
                                       lastDeltaAt: start + 0.2,
                                       runStartedAt: start)
            total += device.reports.count
            received += outcome.received
            #expect(outcome.fellBackAt.isEmpty)
        }
        #expect(received == Double(total))
    }

    // MARK: - A dead source still falls back, in bounded time

    /// GameController lists the mouse & delivers nothing. The fallback
    /// comes at the first sample 100 ms of movement after the first one,
    /// whatever the device's rate, & the main thread's lateness is added
    /// once rather than multiplied.
    @Test(arguments: [(0.000_125, 0.0), (0.001, 0.002), (0.008, 0.002), (0.001, 0.15)])
    func aDeadGameControllerFallsBackOnceTheSpanHasPassed(
        interval: TimeInterval, lateness: TimeInterval
    ) throws {
        var silence = GameControllerSilence()
        let device = Device(interval: interval, start: 10, stop: 10.5,
                            gameControllerUntil: -.infinity)
        let outcome = run(device,
                          lateness: lateness,
                          silence: &silence,
                          earlier: GCMouseActivity(deltas: 40, lastDeltaAt: 5, runStartedAt: 4))

        let fellBackAt = try #require(outcome.fellBackAt.first)
        #expect(outcome.fellBackAt.count == 1)
        #expect(silence.isSilent)
        // No sooner than the span, no later than one report & the lateness
        // past it.
        #expect(fellBackAt >= 10 + GameControllerSilence.span + lateness - 1e-9)
        #expect(fellBackAt <= 10 + GameControllerSilence.span + interval + lateness + 1e-9)
    }

    /// While GameController is the source AppKit merges queued motion, so the
    /// samples of a silent run can be one per display refresh. Eight of them
    /// at 60 Hz take 117 ms, which is the count binding instead of the span.
    @Test func aDeadGameControllerFallsBackOnMergedSixtyHertzSamples() throws {
        var silence = GameControllerSilence()
        let device = Device(interval: 1.0 / 60, start: 10, stop: 10.5,
                            gameControllerUntil: -.infinity)
        let outcome = run(device, lateness: 0.002, silence: &silence)

        let fellBackAt = try #require(outcome.fellBackAt.first)
        #expect(abs(fellBackAt - (10 + 7.0 / 60 + 0.002)) < 1e-9)
    }

    /// A main thread stalling for 200 ms at a time delivers one merged sample
    /// per stall. Those are still one run.
    @Test func aDeadGameControllerFallsBackUnderLongStalls() {
        var silence = GameControllerSilence()
        let device = Device(interval: 0.2, start: 10, stop: 13,
                            gameControllerUntil: -.infinity)
        let outcome = run(device, lateness: 0.2, silence: &silence)

        #expect(outcome.fellBackAt.count == 1)
        #expect(outcome.received == Double(device.reports.count))
    }

    @Test func aRunNeedsEnoughSamplesAndNoDeliveryAndNoLongPause() {
        let dead = GCMouseActivity(deltas: 40, lastDeltaAt: 0.5, runStartedAt: 0.4)
        func sample(_ silence: inout GameControllerSilence,
                    at time: TimeInterval,
                    activity: GCMouseActivity) -> Bool {
            if case .fellBack = silence.appKitSample(
                deltaX: 1, deltaY: 0, eventTime: time, now: time,
                activity: activity, judgesSilence: true) { return true }
            return false
        }

        // Seven samples over 120 ms: long enough, but too few. The eighth
        // makes it silence.
        var silence = GameControllerSilence()
        var verdicts = (0..<7).map { sample(&silence, at: 1 + Double($0) * 0.02, activity: dead) }
        #expect(verdicts == Array(repeating: false, count: 7))
        #expect(sample(&silence, at: 1.14, activity: dead))

        // A delta delivered after the run began starts it over.
        silence = GameControllerSilence()
        verdicts = (0..<12).map { step in
            let time = 2 + Double(step) * 0.02
            let activity = step < 6
                ? dead : GCMouseActivity(deltas: 41, lastDeltaAt: 2.11, runStartedAt: 2.11)
            return sample(&silence, at: time, activity: activity)
        }
        #expect(verdicts == Array(repeating: false, count: 12))

        // So does a pause longer than `longestPause`: two short bursts a
        // second apart are not one run.
        silence = GameControllerSilence()
        verdicts = (0..<5).map { sample(&silence, at: 3 + Double($0) * 0.03, activity: dead) }
        verdicts += (0..<5).map { sample(&silence, at: 4.5 + Double($0) * 0.03, activity: dead) }
        #expect(verdicts == Array(repeating: false, count: 10))

        // A sample that didn't move is evidence of nothing.
        silence = GameControllerSilence()
        for step in 0..<20 {
            #expect(silence.appKitSample(
                deltaX: 0, deltaY: 0, eventTime: 5 + Double(step) * 0.02,
                now: 5 + Double(step) * 0.02,
                activity: dead, judgesSilence: true) == .covered)
        }
    }

    /// GameController delivers to the front app, so silence behind another
    /// one is expected & isn't judged.
    @Test func silenceIsNotJudgedWhileServalIsBehindAnotherApp() {
        var silence = GameControllerSilence()
        let device = Device(interval: 0.001, start: 10, stop: 11,
                            gameControllerUntil: -.infinity)
        let outcome = run(device, lateness: 0.002, silence: &silence, judgesSilence: false)

        #expect(outcome.fellBackAt.isEmpty)
        #expect(outcome.received == 0)
    }

    // MARK: - Distance across a handover

    /// GameController dies in the middle of a movement. It sent everything up
    /// to its last delta, the run that proved it silent comes back as one
    /// delta, & AppKit sends every sample after. Each report reaches the
    /// host once.
    @Test(arguments: [(0.001, 0.0), (0.001, 0.03), (0.000_125, 0.15), (0.008, 0.03)])
    func distanceIsConservedIntoTheFallback(
        interval: TimeInterval, lateness: TimeInterval
    ) throws {
        var silence = GameControllerSilence()
        let device = Device(interval: interval, start: 9.5, stop: 10.5,
                            gameControllerUntil: 10)
        let outcome = run(device, lateness: lateness, silence: &silence)

        #expect(outcome.fellBackAt.count == 1)
        let reports = device.reports
        let beforeTheDeath = reports.filter { $0 <= 10 }.count
        #expect(outcome.fromGameController == Double(beforeTheDeath))
        #expect(outcome.fromAppKit == Double(reports.count - beforeTheDeath))
        #expect(outcome.received == Double(reports.count))

        // The run is everything since GameController's last delta, & it's
        // what the fallback carries.
        let flip = try #require(outcome.flips.first)
        #expect(flip.gameControllerDeltas == 0)
        #expect(flip.gameControllerDeltasInAll == beforeTheDeath)
        #expect(flip.carriedX == Double(flip.appKitSamples))
        #expect(flip.span >= GameControllerSilence.span)
        #expect(abs(flip.mainLateness - lateness) < 1e-9)
    }

    /// The backlog still queued when the fallback is decided includes samples
    /// from before GameController's last delta. GameController sent those, so
    /// they aren't sent again.
    @Test func backlogGameControllerAlreadySentIsNotSentAgainAfterTheFallback() {
        var silence = GameControllerSilence()
        let outcome = run(Device(interval: 0.001, start: 10, stop: 10.4,
                                 gameControllerUntil: 10.2),
                          lateness: 0.03,
                          silence: &silence)
        #expect(outcome.fellBackAt.count == 1)

        // Stragglers stamped inside the stretch GameController delivered
        // arrive after AppKit took over. macOS holds some events about 100 ms.
        let covered = GCMouseActivity(deltas: 201, lastDeltaAt: 10.2, runStartedAt: 10)
        for time in [10.05, 10.15, 10.2] {
            let verdict = silence.appKitSample(deltaX: 3, deltaY: 0, eventTime: time,
                                               now: 10.5, activity: covered,
                                               judgesSilence: true)
            #expect(verdict == .covered)
            #expect(silence.hasCovered(time))
        }
        // One from after it is AppKit's.
        #expect(silence.appKitSample(deltaX: 3, deltaY: 0, eventTime: 10.45,
                                     now: 10.5, activity: covered,
                                     judgesSilence: true) == .send)
        #expect(!silence.hasCovered(10.45))
    }

    /// GameController comes back in the middle of a movement. AppKit keeps
    /// every sample that happened up to the moment it took over, because
    /// GameController's copies of those were dropped, & nothing after.
    @Test(arguments: [(0.001, 0.0), (0.001, 0.03), (0.000_125, 0.15), (0.008, 0.03), (0.008, 0.15)])
    func distanceIsConservedOnTheWayBack(
        interval: TimeInterval, lateness: TimeInterval
    ) {
        var silence = silenced(at: 10)
        let device = Device(interval: interval, start: 19.5, stop: 20.5,
                            gameControllerFrom: 20)
        let outcome = run(device, lateness: lateness, silence: &silence)

        #expect(outcome.revivedAt.count == 1)
        #expect(outcome.fellBackAt.isEmpty)
        #expect(!silence.isSilent)
        #expect(outcome.fromGameController > 0)
        #expect(outcome.fromAppKit > 0)
        #expect(outcome.received == Double(device.reports.count))
    }

    /// Both directions in one movement, with the main thread behind.
    @Test func distanceIsConservedThroughAFallbackAndARevival() {
        var silence = GameControllerSilence()
        // Alive, dead for 600 ms, alive again.
        var received = 0.0
        var total = 0
        var activity = GCMouseActivity()
        let stretches: [(TimeInterval, TimeInterval, Bool)] = [
            (10, 10.3, true), (10.301, 10.9, false), (10.901, 11.5, true)
        ]
        for (start, stop, alive) in stretches {
            let device = Device(interval: 0.001, start: start, stop: stop,
                                gameControllerUntil: alive ? .infinity : -.infinity)
            let outcome = run(device, lateness: 0.02, silence: &silence, earlier: activity)
            let delivered = alive ? device.reports.count : 0
            activity = GCMouseActivity(
                deltas: activity.deltas + delivered,
                lastDeltaAt: alive ? device.reports.last! : activity.lastDeltaAt,
                runStartedAt: alive ? start : activity.runStartedAt)
            received += outcome.received
            total += device.reports.count
        }
        #expect(!silence.isSilent)
        #expect(received == Double(total))
    }

    // MARK: - The way back is timed

    /// Fifty deltas are 6 ms of an 8 kHz mouse & 400 ms of a 125 Hz
    /// trackpad. Timed, both come back 50 ms after they start delivering,
    /// give or take one of their own reports.
    @Test func aTrackpadRevivesAsFastAsAnEightKilohertzMouse() throws {
        var revivals: [TimeInterval] = []
        for interval in [0.000_125, 0.001, 0.008] {
            var silence = silenced(at: 10)
            let device = Device(interval: interval, start: 20, stop: 21)
            let outcome = run(device, lateness: 0.001, silence: &silence)
            let revivedAt = try #require(outcome.revivedAt.first)
            let took = revivedAt - 20
            #expect(took >= GameControllerSilence.revivalSpan)
            #expect(took <= GameControllerSilence.revivalSpan + interval + 0.001 + 1e-9)
            revivals.append(took)
        }
        let spread = try #require(revivals.max()) - #require(revivals.min())
        #expect(spread <= 0.008 + 1e-9)
    }

    /// One or two deltas are a bump of a mouse nobody is using, not a source
    /// that is delivering.
    @Test func aStrayDeltaDoesNotBringGameControllerBack() {
        var silence = silenced(at: 10)
        let stray = GCMouseActivity(deltas: 2, lastDeltaAt: 20.06, runStartedAt: 20)
        for step in 0..<50 {
            let time = 20.06 + Double(step) * 0.001
            #expect(silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: time,
                                         now: time, activity: stray,
                                         judgesSilence: true) == .send)
        }
        #expect(silence.isSilent)
    }

    /// A second mouse delivered for 80 ms & stopped. The movement AppKit is
    /// reporting half a second later isn't GameController's, so AppKit keeps
    /// it.
    @Test func aBurstThatEndedIsNotDeliveringThisMovement() {
        var silence = silenced(at: 10)
        let ended = GCMouseActivity(deltas: 80, lastDeltaAt: 20.08, runStartedAt: 20)
        for step in 0..<50 {
            let time = 20.6 + Double(step) * 0.008
            #expect(silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: time,
                                         now: time, activity: ended,
                                         judgesSilence: true) == .send)
        }
        #expect(silence.isSilent)
    }

    // MARK: - Samples that have to arrive unmerged

    /// A merged event's unaccelerated movement is its last report's alone, so
    /// a run that will be summed asks for every event from its second sample,
    /// & a takeover asks until what AppKit still owes has drained.
    @Test func aSuspectedSilenceAndATakeoverAskForEveryEvent() {
        var silence = GameControllerSilence()
        let dead = GCMouseActivity(deltas: 40, lastDeltaAt: 0.5, runStartedAt: 0.4)
        #expect(!silence.needsEveryEvent)
        _ = silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: 1, now: 1,
                                 activity: dead, judgesSilence: true)
        #expect(!silence.needsEveryEvent)
        _ = silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: 1.01, now: 1.01,
                                 activity: dead, judgesSilence: true)
        #expect(silence.needsEveryEvent)

        // A delivery ends the suspicion.
        let alive = GCMouseActivity(deltas: 41, lastDeltaAt: 1.02, runStartedAt: 1.02)
        _ = silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: 1.02, now: 1.02,
                                 activity: alive, judgesSilence: true)
        #expect(!silence.needsEveryEvent)

        silence.gameControllerTookOver(at: 2)
        #expect(silence.needsEveryEvent)
        #expect(silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: 1.99, now: 2.05,
                                     activity: alive, judgesSilence: true) == .carry)
        #expect(silence.needsEveryEvent)
        #expect(silence.appKitSample(deltaX: 1, deltaY: 0, eventTime: 2.01, now: 2.05,
                                     activity: GCMouseActivity(deltas: 42, lastDeltaAt: 2.01,
                                                               runStartedAt: 2.01),
                                     judgesSilence: true) == .covered)
        #expect(!silence.needsEveryEvent)
    }
}
