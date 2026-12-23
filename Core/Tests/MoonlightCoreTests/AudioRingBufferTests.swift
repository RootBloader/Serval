import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

// The ring is the one piece of this pipeline where a mistake is silent: a
// wrap-around off by one sounds like a click, and an unbounded queue sounds
// fine right up until the audio is a second behind the picture. These tests
// pin the boundaries.

/// Lets the consumer tell a spinning producer thread to give up, so a failed
/// run cannot leave it burning a core for the rest of the test process.
private final class StressVerdict: Sendable {
    let cancelled = Atomic<Bool>(false)
}

@Suite struct AudioRingBufferTests {
    /// Writes `values` and returns whether the ring took them.
    @discardableResult
    private func write(_ values: [Float], to ring: AudioRingBuffer) -> Bool {
        values.withUnsafeBufferPointer { ring.write($0) }
    }

    /// Reads at most `count` samples out.
    private func read(_ count: Int, from ring: AudioRingBuffer) -> [Float] {
        var destination = [Float](repeating: .nan, count: count)
        let read = destination.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        return Array(destination.prefix(read))
    }

    @Test func samplesComeBackOutInTheOrderTheyWentIn() {
        let ring = AudioRingBuffer(capacity: 16, channelCount: 2)
        #expect(ring.depthFrames == 0)
        #expect(write([1, 2, 3, 4, 5, 6], to: ring))
        // Six interleaved samples is three stereo frames.
        #expect(ring.depthFrames == 3)
        #expect(read(6, from: ring) == [1, 2, 3, 4, 5, 6])
        #expect(ring.depthFrames == 0)
        #expect(ring.playedFrameCount == 3)
        #expect(ring.droppedPackets == 0)
    }

    @Test func aReadTakesOnlyWhatIsThere() {
        let ring = AudioRingBuffer(capacity: 16, channelCount: 2)
        write([1, 2], to: ring)
        // Asking for eight when two are buffered is the underrun case the render
        // block fills with silence.
        #expect(read(8, from: ring) == [1, 2])
        #expect(read(8, from: ring).isEmpty)
        #expect(ring.playedFrameCount == 1)
    }

    @Test func aWriteThatCrossesTheEndOfStorageStaysInOrder() {
        // Eight slots, four stereo frames. Six in and six out leaves the indices
        // two short of the end, so the next write of six has to split.
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        #expect(ring.capacity == 8)
        write([1, 2, 3, 4, 5, 6], to: ring)
        #expect(read(6, from: ring) == [1, 2, 3, 4, 5, 6])

        #expect(write([7, 8, 9, 10, 11, 12], to: ring))
        #expect(ring.depthFrames == 3)
        // Four of these live at the end of storage and two wrapped to the front.
        #expect(read(6, from: ring) == [7, 8, 9, 10, 11, 12])

        // And again, so the split lands at a different offset.
        #expect(write([13, 14, 15, 16], to: ring))
        #expect(read(4, from: ring) == [13, 14, 15, 16])
        #expect(ring.droppedPackets == 0)
        #expect(ring.playedFrameCount == 8)
    }

    @Test func aReadThatCrossesTheEndOfStorageStaysInOrder() {
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        write([1, 2, 3, 4, 5, 6], to: ring)
        #expect(read(4, from: ring) == [1, 2, 3, 4])
        // Two samples left at offset four, plus four more that wrap.
        #expect(write([7, 8, 9, 10], to: ring))
        #expect(read(6, from: ring) == [5, 6, 7, 8, 9, 10])
    }

    @Test func aFullBufferDropsThePacketInsteadOfGrowing() {
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        #expect(write([1, 2, 3, 4, 5, 6, 7, 8], to: ring))
        #expect(ring.depthFrames == 4)
        #expect(ring.depthFrames == ring.capacityFrames)

        // No room, so the packet goes on the floor. The ring does not block and
        // does not reallocate.
        #expect(!write([9, 10], to: ring))
        #expect(ring.droppedPackets == 1)
        #expect(ring.capacity == 8)
        #expect(ring.depthFrames == 4)

        #expect(!write([9, 10, 11, 12], to: ring))
        #expect(ring.droppedPackets == 2)

        // What was already in it is untouched by the drops.
        #expect(read(8, from: ring) == [1, 2, 3, 4, 5, 6, 7, 8])
        // And once there is room again, writes resume.
        #expect(write([9, 10], to: ring))
        #expect(ring.droppedPackets == 2)
        #expect(read(2, from: ring) == [9, 10])
    }

    @Test func aPacketLargerThanTheRingIsDroppedRatherThanTruncated() {
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        // A partial write would tear a frame across the interleave and put every
        // later frame on the wrong speaker.
        #expect(!write([1, 2, 3, 4, 5, 6, 7, 8, 9, 10], to: ring))
        #expect(ring.droppedPackets == 1)
        #expect(ring.depthFrames == 0)
    }

    @Test func capacityIsRoundedDownToWholeFrames() {
        // Nine slots cannot hold four and a half stereo frames.
        let ring = AudioRingBuffer(capacity: 9, channelCount: 2)
        #expect(ring.capacity == 8)
        #expect(ring.capacityFrames == 4)
    }

    @Test func aPullTheRingCannotFillCountsAnUnderrun() {
        let ring = AudioRingBuffer(capacity: 16, channelCount: 2)
        #expect(ring.underrunCount == 0)

        // Two frames in, four asked for: the ring hands back what it has and
        // records that the consumer outran the producer.
        write([1, 2, 3, 4], to: ring)
        #expect(read(8, from: ring) == [1, 2, 3, 4])
        #expect(ring.underrunCount == 1)

        // A pull of an empty ring is the fullest underrun there is.
        #expect(read(8, from: ring).isEmpty)
        #expect(ring.underrunCount == 2)

        // A pull the ring can satisfy exactly is not an underrun, and neither is
        // asking for less than is buffered.
        write([5, 6, 7, 8], to: ring)
        #expect(read(2, from: ring) == [5, 6])
        #expect(read(2, from: ring) == [7, 8])
        #expect(ring.underrunCount == 2)
    }

    /// The single-producer, single-consumer claim, run for real: two threads on
    /// a ring small enough that nearly every write wraps and both sides keep
    /// meeting at the full and empty edges. Every frame carries its own index in
    /// both channels, so a torn frame, a reordered frame, a lost frame and a
    /// repeated one all read as a mismatch.
    @Test func twoThreadsNeverTearReorderOrLoseFrames() {
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        let totalFrames = 100_000
        let verdict = StressVerdict()

        Thread.detachNewThread {
            var next = 0
            var packet = [Float]()
            while next < totalFrames {
                // One to three frames per write, so writes straddle the end of
                // storage at every offset.
                let frames = min(1 + next % 3, totalFrames - next)
                packet.removeAll(keepingCapacity: true)
                for frame in 0..<frames {
                    packet.append(Float(next + frame))
                    packet.append(Float(next + frame))
                }
                while !packet.withUnsafeBufferPointer({ ring.write($0) }) {
                    if verdict.cancelled.load(ordering: .relaxed) { return }
                    sched_yield()
                }
                next += frames
            }
        }
        defer { verdict.cancelled.store(true, ordering: .relaxed) }

        var expected = 0
        var damaged = false
        var buffer = [Float](repeating: .nan, count: 6)
        // A lost frame at the very end, or a ring that jams, leaves the consumer
        // waiting on nothing. The limit restarts with every frame that arrives,
        // so a busy machine makes this test slow without failing it.
        let longestStall = Duration.seconds(30)
        var deadline = ContinuousClock.now + longestStall
        while expected < totalFrames, !damaged, ContinuousClock.now < deadline {
            let count = buffer.withUnsafeMutableBufferPointer { ring.read(into: $0) }
            if count == 0 {
                sched_yield()
                continue
            }
            deadline = ContinuousClock.now + longestStall
            if count % 2 != 0 { damaged = true; break }
            var index = 0
            while index < count {
                if buffer[index] != Float(expected) || buffer[index + 1] != Float(expected) {
                    damaged = true
                    break
                }
                expected += 1
                index += 2
            }
        }

        #expect(!damaged, "a frame arrived torn or out of order near frame \(expected)")
        #expect(expected == totalFrames)
    }

    @Test func emptyWritesAndReadsDoNothing() {
        let ring = AudioRingBuffer(capacity: 8, channelCount: 2)
        #expect(write([], to: ring))
        #expect(ring.depthFrames == 0)
        #expect(ring.droppedPackets == 0)
        #expect(read(0, from: ring).isEmpty)
    }
}
