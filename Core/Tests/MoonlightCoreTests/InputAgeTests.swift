import AppKit
import Foundation
import Testing
@testable import MoonlightCore

@Suite @MainActor struct InputAgeTests {
    @Test func theMouseMetricContainsMotionAndNotHeldKeysOrClicks() {
        #expect(StreamInputController.motionAgeEventTypes.contains(.mouseMoved))
        #expect(StreamInputController.motionAgeEventTypes.contains(.leftMouseDragged))
        #expect(!StreamInputController.motionAgeEventTypes.contains(.keyDown))
        #expect(!StreamInputController.motionAgeEventTypes.contains(.leftMouseDown))
        #expect(!StreamInputController.motionAgeEventTypes.contains(.scrollWheel))
    }

    @Test func anEmptyWindowReportsNothingRatherThanZero() {
        let stats = InputAgeStatistics()
        #expect(stats.isEmpty)
        #expect(stats.eventCount == 0)
        // Zero is what the caller must not mistake for a measurement, which is
        // why callers ask `eventCount` before showing the number.
        #expect(stats.medianMilliseconds == 0)
    }

    @Test func theMedianAndTailComeOutOfTheSamples() {
        var stats = InputAgeStatistics()
        for value in [1.0, 2.0, 3.0, 4.0, 100.0] {
            stats.record(milliseconds: value)
        }
        #expect(stats.medianMilliseconds == 3)
        #expect(stats.worstMilliseconds == 100)
        #expect(stats.eventCount == 5)
        #expect(stats.percentile95Milliseconds > 4)
    }

    @Test func aFullWindowKeepsTheMostRecentSamples() {
        var stats = InputAgeStatistics()
        // Fill it with something slow, then overwrite the lot with something
        // fast. The reading should describe now, not the session.
        for _ in 0..<InputAgeStatistics.capacity { stats.record(milliseconds: 50) }
        #expect(stats.medianMilliseconds == 50)
        for _ in 0..<InputAgeStatistics.capacity { stats.record(milliseconds: 1) }
        #expect(stats.medianMilliseconds == 1)
        // The count is every sample taken, not the buffer's size.
        #expect(stats.eventCount == InputAgeStatistics.capacity * 2)
        // The worst is the worst it ever was, so a single stall is not lost.
        #expect(stats.worstMilliseconds == 50)
    }

    @Test func aClockThatWentBackwardsIsNotAMeasurement() {
        var stats = InputAgeStatistics()
        stats.record(milliseconds: -1)
        stats.record(milliseconds: .nan)
        stats.record(milliseconds: .infinity)
        #expect(stats.isEmpty)
        #expect(stats.eventCount == 0)
    }

    @Test func anImpossibleAgeIsABadTimestampAndNotAMeasurement() {
        // A synthesised `NSEvent` carries `timestamp: 0`, which subtracts to the
        // age of the machine. Letting those in put eighty-million-millisecond
        // spikes in the log from the test process.
        var stats = InputAgeStatistics()
        stats.record(milliseconds: 81_714_069)
        #expect(stats.isEmpty)
        stats.record(milliseconds: 999)
        #expect(stats.eventCount == 1)
    }

    @Test func resetClearsEverythingIncludingTheWorst() {
        var stats = InputAgeStatistics()
        stats.record(milliseconds: 9)
        stats.reset()
        #expect(stats.isEmpty)
        #expect(stats.eventCount == 0)
        #expect(stats.worstMilliseconds == 0)
    }
}
