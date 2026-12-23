import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

// The outgoing microphone pipeline with no microphone. Samples are written
// straight into the capture ring, which is what the input callback does, and
// the encode thread drains them the same way it would in a stream.
//
// What this covers is the orchestration: whole frames in, one packet out, the
// effect toggle reaching the encoder, and a stop that actually stops. The
// codec and the effect have their own suites; here they are stand-ins.

/// Records what it was asked to encode and returns a fixed-size packet.
private final class FakeEncoder: OpusEncoding, @unchecked Sendable {
    struct Log {
        var frameSizes: [Int] = []
        var bitrates: [Int] = []
        /// First sample of each frame, so a test can tell processed audio from
        /// untouched audio without reimplementing the effect.
        var firstSamples: [Float] = []
    }

    let log = Mutex(Log())
    /// When true, every encode throws, standing in for a bad frame.
    let failing: Bool

    init(failing: Bool) { self.failing = failing }
    init(configuration: OpusEncoderConfiguration) throws { self.failing = false }

    func encode(_ frames: UnsafeBufferPointer<Float>,
                into packet: UnsafeMutableRawBufferPointer) throws -> Int {
        log.withLock {
            $0.frameSizes.append(frames.count)
            $0.firstSamples.append(frames.first ?? 0)
        }
        if failing { throw OpusEncoderError.frameRejected(status: -1) }
        // A recognisable payload so the sink can assert it got what was made.
        let bytes = 40
        for index in 0..<bytes { packet[index] = UInt8(index % 256) }
        return bytes
    }

    func setBitrate(_ bitsPerSecond: Int) {
        log.withLock { $0.bitrates.append(bitsPerSecond) }
    }
}

/// Holds the encode thread inside `encode` until the test lets it go.
private final class HeldEncoder: OpusEncoding, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)

    init() {}
    init(configuration: OpusEncoderConfiguration) throws {}

    func encode(_ frames: UnsafeBufferPointer<Float>,
                into packet: UnsafeMutableRawBufferPointer) throws -> Int {
        entered.signal()
        release.wait()
        returned.signal()
        packet[0] = 1
        return 1
    }

    func setBitrate(_ bitsPerSecond: Int) {}

    func waitUntilEntered() -> Bool { entered.wait(timeout: .now() + 3) == .success }
    func waitUntilReturned() -> Bool { returned.wait(timeout: .now() + 3) == .success }
}

private final class RecordingSink: MicrophonePacketSink, @unchecked Sendable {
    let packets = Mutex([[UInt8]]())
    func sendMicrophonePacket(_ packet: UnsafeRawBufferPointer) {
        packets.withLock { $0.append(Array(packet)) }
    }
}

@Suite struct MicrophoneStreamTests {
    private static let configuration = OpusEncoderConfiguration.microphone

    /// Writes `frames` frames of a constant value into the capture ring and
    /// wakes the encode thread, which is what the input callback does.
    private static func feed(_ stream: MicrophoneStream, frames: Int, value: Float = 0.25) {
        let samples = [Float](repeating: value, count: frames * configuration.channelCount)
        _ = samples.withUnsafeBufferPointer { stream.capture.samples.write($0) }
        stream.capture.available.signal()
    }

    /// Waits for a condition rather than sleeping a fixed time, so a slow
    /// machine does not turn into a flaky failure.
    private static func eventually(_ timeout: Duration = .seconds(3),
                                   _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private static func makeStream(failing: Bool = false)
        -> (MicrophoneStream, FakeEncoder, RecordingSink) {
        let encoder = FakeEncoder(failing: failing)
        let sink = RecordingSink()
        let stream = MicrophoneStream(configuration: configuration) { _ in encoder }
        return (stream, encoder, sink)
    }

    @Test func oneWholeFrameBecomesOnePacket() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        Self.feed(stream, frames: Self.configuration.samplesPerFrame)

        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 1 })
        // The encoder must be handed exactly one frame's worth, never a partial
        // one: libopus rejects a short frame rather than padding it.
        let sizes = encoder.log.withLock { $0.frameSizes }
        #expect(sizes == [Self.configuration.samplesPerFrame * Self.configuration.channelCount])
        #expect(sink.packets.withLock { $0.first?.count } == 40)
    }

    @Test func aPartialFrameWaitsForTheRest() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        // Half a frame is not enough to encode, and encoding it early would
        // send a packet whose second half is whatever was in the buffer.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame / 2)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(sink.packets.withLock { $0.isEmpty })

        // The other half completes it.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame / 2)
        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 1 })
        _ = encoder
    }

    @Test func severalFramesArriveAsSeveralPackets() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        // One write holding four frames, which is what a device with a 4096
        // frame buffer gives. The loop must drain all of them, not just the
        // first.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame * 4)

        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 4 })
        #expect(stream.sentPacketCount == 4)
        _ = encoder
    }

    @Test func aRejectedFrameIsCountedAndDoesNotStopTheStream() async {
        let (stream, encoder, sink) = Self.makeStream(failing: true)
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        Self.feed(stream, frames: Self.configuration.samplesPerFrame * 2)

        // Nothing reaches the sink, but the loop keeps running and counts them.
        #expect(await Self.eventually { stream.droppedFrameCount == 2 })
        #expect(sink.packets.withLock { $0.isEmpty })
        #expect(stream.isRunning)
    }

    @Test func theEffectToggleReachesTheEncoderBitrate() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 1 })
        // Nothing set a bitrate yet: the effect starts off and the encoder was
        // built with the right rate already.
        #expect(encoder.log.withLock { $0.bitrates }.isEmpty)

        stream.setEffectEnabled(true)
        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(await Self.eventually {
            encoder.log.withLock { $0.bitrates } == [XboxThreeSixtyVoice.bitrate]
        })

        stream.setEffectEnabled(false)
        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(await Self.eventually {
            encoder.log.withLock { $0.bitrates }
                == [XboxThreeSixtyVoice.bitrate, Self.configuration.bitrate]
        })
    }

    @Test func theBitrateIsWrittenOncePerChangeNotPerFrame() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        stream.setEffectEnabled(true)
        Self.feed(stream, frames: Self.configuration.samplesPerFrame * 5)

        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 5 })
        // Five frames, one rate change. Writing it per frame would be a wasted
        // ctl call fifty times a second.
        #expect(encoder.log.withLock { $0.bitrates.count } == 1)
    }

    @Test func theEffectChangesTheSamplesTheEncoderSees() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)
        defer { stream.stop() }

        // A constant 0.25 with the effect off arrives unchanged. With it on,
        // the high pass alone guarantees a constant cannot survive: DC is the
        // one thing a 300 Hz high pass removes completely.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame, value: 0.25)
        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 1 })
        #expect(encoder.log.withLock { $0.firstSamples.first } == 0.25)

        stream.setEffectEnabled(true)
        Self.feed(stream, frames: Self.configuration.samplesPerFrame, value: 0.25)
        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 2 })
        let processed = encoder.log.withLock { $0.firstSamples.last } ?? 0
        #expect(processed != 0.25, "the effect was toggled on but the samples were untouched")
    }

    @Test func stopEndsTheEncodeThread() async {
        let (stream, encoder, sink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: sink)

        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 1 })

        stream.stop()
        #expect(!stream.isRunning)

        // Anything arriving after stop is ignored rather than encoded. This is
        // the case the armed flag exists for, one layer up.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame * 3)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(sink.packets.withLock { $0.count } == 1)
        _ = encoder
    }

    /// The capture ring has one reader. A stop() followed at once by a start()
    /// can leave the old encode thread alive when `running` goes true again, and
    /// two threads draining one ring tear frames. The second start here lands
    /// while the first thread is alive, which is the same situation.
    @Test func aSupersededEncodeThreadNeverTouchesTheRing() async {
        let (stream, first, sink) = Self.makeStream()
        stream.startEncoding(encoder: first, sink: sink)
        let second = FakeEncoder(failing: false)
        stream.startEncoding(encoder: second, sink: sink)
        defer { stream.stop() }

        Self.feed(stream, frames: Self.configuration.samplesPerFrame * 4)

        #expect(await Self.eventually { sink.packets.withLock { $0.count } == 4 })
        #expect(first.log.withLock { $0.frameSizes.isEmpty })
        #expect(second.log.withLock { $0.frameSizes.count } == 4)
    }

    /// A frame still being encoded when the microphone stops belongs to the
    /// stream that has ended. It mustn't reach the next stream's sink.
    @Test func aPacketFinishedAfterARestartIsNotSent() async {
        let encoder = HeldEncoder()
        let (stream, second, oldSink) = Self.makeStream()
        stream.startEncoding(encoder: encoder, sink: oldSink)
        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(encoder.waitUntilEntered())

        stream.stop()
        let newSink = RecordingSink()
        stream.startEncoding(encoder: second, sink: newSink)
        defer { stream.stop() }
        encoder.release.signal()
        #expect(encoder.waitUntilReturned())

        // The new thread's own packet marks the point where a late one from the
        // old thread would have arrived.
        Self.feed(stream, frames: Self.configuration.samplesPerFrame)
        #expect(await Self.eventually { newSink.packets.withLock { !$0.isEmpty } })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(newSink.packets.withLock { $0.map(\.count) } == [40])
        #expect(oldSink.packets.withLock { $0.isEmpty })
    }

    /// Stops while frames are still being encoded, which is when the encode
    /// thread and `stop()` could touch the sink at once. Only Thread Sanitizer
    /// (`Scripts/test-tsan.sh`) can fail this one.
    @Test func stoppingWhileFramesAreBeingSentIsNotARace() async {
        let (stream, encoder, sink) = Self.makeStream()
        for _ in 0..<50 {
            let before = sink.packets.withLock { $0.count }
            stream.startEncoding(encoder: encoder, sink: sink)
            Self.feed(stream, frames: Self.configuration.samplesPerFrame * 8)
            #expect(await Self.eventually { sink.packets.withLock { $0.count } > before })
            stream.stop()
        }
    }

    @Test func stopIsSafeToCallTwiceAndBeforeStarting() {
        let (stream, _, _) = Self.makeStream()
        stream.stop()
        stream.stop()
        #expect(!stream.isRunning)
    }

    // There is deliberately no test here that calls `start(preferredUID:sink:)`.
    //
    // It opens a real input device, and a test bundle carries neither the
    // microphone entitlement nor the usage string, so the call lands in TCC and
    // waits for a prompt nobody is going to answer. When
    // this was written as a test it passed and took 544 seconds. That is also
    // why AudioRendererTests never starts an engine: the same rule, arrived at
    // from the output side. The soft-failure contract that `start` returns
    // false rather than throwing is checked in the app, where the entitlement
    // exists and a person can answer the prompt.
}
