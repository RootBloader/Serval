import Testing
@testable import MoonlightCore

@Suite struct DecodeBacklogTests {
    private static let at240: UInt64 = 4_166_667

    /// Feeds `arrivals` to a decoder that finishes one frame every
    /// `decodeTime`. Returns the arrivals that were refused.
    private func refusals(_ arrivals: [UInt64], decodeTime: UInt64) -> [UInt64] {
        var backlog = DecodeBacklog()
        var finishTimes: [UInt64] = []
        var refused: [UInt64] = []
        for now in arrivals {
            finishTimes.removeAll { $0 <= now }
            if backlog.refusesFrame(depth: finishTimes.count, at: now) {
                refused.append(now)
            } else {
                finishTimes.append(max(finishTimes.last ?? 0, now) + decodeTime)
            }
        }
        return refused
    }

    /// A steady 240 fps stream in which the frames due during each pause all
    /// arrive when it ends, 0.5 ms apart.
    private func stream(frames: Int, pauseEvery: Int, pausedFrames: Int) -> [UInt64] {
        var last: UInt64 = 0
        return (0..<frames).map { frame in
            let due = UInt64(frame) * Self.at240
            let position = frame % pauseEvery
            let heldBack = position < pausedFrames ? UInt64(pausedFrames - position) * Self.at240 : 0
            last = max(due + heldBack, last + 500_000)
            return last
        }
    }

    /// The slower decode times need longer than 50 ms to clear the burst.
    @Test(arguments: [3, 4, 6, 8], [2_700_000, 3_500_000, 3_800_000] as [UInt64])
    func burstsAfterAPauseAreDecoded(pausedFrames: Int, decodeTime: UInt64) {
        let arrivals = stream(frames: 2_400, pauseEvery: 240, pausedFrames: pausedFrames)
        #expect(refusals(arrivals, decodeTime: decodeTime).isEmpty)
    }

    @Test func aDecoderThatFallsBehindIsRefused() {
        let arrivals = (0..<480).map { UInt64($0) * Self.at240 }
        #expect(!refusals(arrivals, decodeTime: 6_000_000).isEmpty)
    }

    @Test func aStalledDecoderIsRefusedWithin50Milliseconds() throws {
        let arrivals = (0..<60).map { UInt64($0) * Self.at240 }
        let first = try #require(refusals(arrivals, decodeTime: 10_000_000_000).first)
        #expect(first <= UInt64(DecodeBacklog.deepest) * Self.at240)
    }

    /// Asks about one frame after another, given the queue depth and the time
    /// in milliseconds.
    private func decisions(_ frames: [(depth: Int, at: UInt64)]) -> [Bool] {
        var backlog = DecodeBacklog()
        return frames.map { backlog.refusesFrame(depth: $0.depth, at: $0.at * 1_000_000) }
    }

    @Test func aQueueThatDoesNotShrinkIsRefusedAfter50Milliseconds() {
        #expect(decisions([(3, 10), (4, 59), (4, 60)]) == [false, false, true])
    }

    @Test func aShrinkingQueueGetsMoreTime() {
        #expect(decisions([(3, 0), (6, 20), (5, 50), (4, 90), (4, 100), (4, 150)])
                == [false, false, false, false, false, true])
    }

    @Test func clearingTheQueueRestartsTheTime() {
        #expect(decisions([(3, 0), (2, 40), (3, 60), (3, 100)]) == [false, false, false, false])
    }

    /// Refusing the new picture as well would ask for another one.
    @Test func thePictureAfterARefusalIsDecoded() {
        #expect(decisions([(3, 0), (3, 50), (3, 60)]) == [false, true, false])
    }

    @Test func theDeepestQueueIsRefusedAtOnce() {
        #expect(decisions([(DecodeBacklog.deepest, 0)]) == [true])
    }
}
