import AVFAudio
import AudioToolbox
import Testing
@testable import MoonlightCore

// The capture path's arithmetic and its tap, with no engine and no input device.
//
// Nothing here opens an AVAudioEngine or touches the input HAL. AVAudioFormat,
// AVAudioPCMBuffer and AVAudioConverter are memory rather than hardware, so a
// real converter can be run at 192 kHz on a machine whose only microphone is
// mono at 48. The note at the end of MicrophoneStreamTests says what happens to
// a test that does touch the HAL: it passed, and it took 544 seconds.
//
// What that leaves for hardware: whether AVAudioEngine hands the tap the format
// it advertised, and whether a device that changes rate mid-stream posts the
// notification the rebuild hangs off. Those need a device that can do it.

@Suite struct MicrophoneCaptureTests {
    /// Every rate Audio MIDI Setup offers on ordinary hardware, plus the low
    /// ones a headset or a telephony device can land on.
    private static let rates: [Double] = [8_000, 16_000, 22_050, 32_000, 44_100,
                                          48_000, 88_200, 96_000, 176_400, 192_000]
    private static let encoderRate = Double(OpusEncoderConfiguration.microphone.sampleRate)

    private static func plan(_ rate: Double, channels: Int = 1) -> MicrophoneCapturePlan {
        MicrophoneCapturePlan(inputRate: rate, inputChannels: channels, outputRate: encoderRate)
    }

    // MARK: - The arithmetic

    @Test func oneTapCarriesTheSameAmountOfTimeAtEveryRate() {
        // A fixed frame count is a different amount of latency at every rate:
        // 960 frames is 5 ms at 192 kHz and 120 ms at 8 kHz. The target is one
        // Opus packet per callback, 20 ms, so delivery is paced by construction
        // rather than arriving in bursts the host has to smooth out. The clamps
        // widen the band at the extremes, which is what the bounds below allow
        // for.
        for rate in Self.rates {
            let plan = Self.plan(rate)
            let seconds = Double(plan.tapFrames) / rate
            #expect(seconds > 0.004 && seconds < 0.07,
                    "\(Int(rate)) Hz asks for \(plan.tapFrames) frames, \(seconds) s per callback")
        }
    }

    @Test func theCommonRateAsksForExactlyWhatItAlwaysDid() {
        // 48 kHz is what nearly every device runs at, and it asks for exactly
        // one Opus packet, so one callback produces one packet and delivery is
        // paced without anything downstream smoothing it.
        #expect(Self.plan(48_000).tapFrames == 960)
        #expect(!Self.plan(48_000).needsRateConversion)
    }

    @Test func anyOtherRateIsResampled() {
        for rate in Self.rates where rate != Self.encoderRate {
            #expect(Self.plan(rate).needsRateConversion, "\(Int(rate)) Hz was left unconverted")
        }
    }

    @Test func theConvertedScratchHoldsAWholeChunk() {
        for rate in Self.rates {
            let plan = Self.plan(rate)
            let proportional = Int((Double(plan.tapFrames) * Self.encoderRate / rate).rounded(.up))
            #expect(plan.convertedFrames >= proportional,
                    "\(Int(rate)) Hz converts \(plan.tapFrames) frames to \(proportional), room for \(plan.convertedFrames)")
        }
    }

    @Test func oneConvertedChunkAlwaysFitsTheRing() {
        // The tap writes a whole chunk in one call, and a write the ring cannot
        // take is dropped whole rather than partially. If a chunk could exceed
        // the ring, a device at that rate would deliver nothing at all.
        let configuration = OpusEncoderConfiguration.microphone
        let ring = AudioRingBuffer(capacity: configuration.sampleRate / 2 * configuration.channelCount,
                                   channelCount: configuration.channelCount)
        for rate in Self.rates {
            #expect(Self.plan(rate).convertedFrames <= ring.capacityFrames,
                    "\(Int(rate)) Hz needs \(Self.plan(rate).convertedFrames) of \(ring.capacityFrames) ring frames")
        }
    }

    @Test func aDeviceThatReportsNoRateDoesNotDivideByZero() {
        // Caught by the format guard before a plan is ever built, but a plan
        // that divided by zero would turn that mistake into a crash.
        let plan = Self.plan(0)
        #expect(plan.tapFrames > 0)
        #expect(plan.convertedFrames > 0)
        #expect(!plan.needsRateConversion)
    }

    @Test func absurdRatesStayWithinTheClamps() {
        // 384 kHz interfaces exist. A 1 Hz device does not, but the clamp is
        // what keeps either end from asking for a buffer nobody can use.
        // 384 kHz x 20 ms is 7680 frames, which is under the ceiling, so this
        // end is no longer clamped: the packet-sized tap is small enough that
        // even an absurd rate asks for a reasonable buffer. The floor still
        // binds, because 1 Hz x 20 ms rounds to nothing.
        #expect(Self.plan(384_000).tapFrames <= MicrophoneCapturePlan.maximumTapFrames)
        #expect(Self.plan(384_000).tapFrames > 0)
        #expect(Self.plan(1).tapFrames == MicrophoneCapturePlan.minimumTapFrames)
    }

    @Test func twoChannelsAreAveragedAndMoreTakeChannelOne() {
        #expect(MicrophoneCapturePlan.downmixChannels(of: 1) == 1)
        #expect(MicrophoneCapturePlan.downmixChannels(of: 2) == 2)
        // An interface with eight inputs has a microphone on one of them.
        // Averaging all eight would divide it by eight.
        #expect(MicrophoneCapturePlan.downmixChannels(of: 8) == 1)
        #expect(MicrophoneCapturePlan.downmixChannels(of: 16) == 1)
        #expect(MicrophoneCapturePlan.downmixChannels(of: 0) == 1)
        #expect(Self.plan(48_000, channels: 2).downmixScale == 0.5)
        #expect(Self.plan(48_000, channels: 8).downmixScale == 1)
    }

    // MARK: - The downmix

    /// A buffer with any channel count. `AVAudioFormat(commonFormat:...)`
    /// returns nil above two channels, which is exactly the aggregate and
    /// multi-channel interface case worth testing, so those are built from a
    /// stream description and a discrete layout the way the engine builds them.
    private static func buffer(channels: UInt32,
                               frames: AVAudioFrameCount,
                               rate: Double = 48_000,
                               interleaved: Bool) -> AVAudioPCMBuffer? {
        let bytes = UInt32(MemoryLayout<Float>.size) * (interleaved ? channels : 1)
        var description = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: bytes,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytes,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0)
        guard let layout = AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels),
              let format = AVAudioFormat(streamDescription: &description, channelLayout: layout),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        else { return nil }
        buffer.frameLength = frames
        // Channel c holds the constant c + 1, so a wrong channel and a wrong
        // scale are both visible in the answer.
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData![channel][frame * buffer.stride] = Float(channel + 1)
            }
        }
        return buffer
    }

    private static func downmixFirstSample(channels: UInt32, interleaved: Bool) throws -> Float {
        let source = try #require(Self.buffer(channels: channels, frames: 16, interleaved: interleaved))
        let folded = MicrophoneCapturePlan.downmixChannels(of: Int(channels))
        var destination = [Float](repeating: .nan, count: 16)
        destination.withUnsafeMutableBufferPointer { output in
            MicrophoneTap.downmix(source.floatChannelData!,
                                  channels: folded,
                                  stride: source.stride,
                                  from: 0,
                                  frames: 16,
                                  scale: 1 / Float(folded),
                                  into: output.baseAddress!)
        }
        // Every frame is the same constant, so the first sample is the whole
        // answer, but a stride bug would show up further in.
        #expect(destination.allSatisfy { $0 == destination[0] })
        return destination[0]
    }

    @Test(arguments: [false, true]) func monoIsCopiedThrough(interleaved: Bool) throws {
        #expect(try Self.downmixFirstSample(channels: 1, interleaved: interleaved) == 1)
    }

    @Test(arguments: [false, true]) func stereoIsAveraged(interleaved: Bool) throws {
        // Channels hold 1 and 2, so the mean is 1.5. Taking the left channel
        // alone would read 1.
        #expect(try Self.downmixFirstSample(channels: 2, interleaved: interleaved) == 1.5)
    }

    @Test(arguments: [false, true]) func eightChannelsTakeTheFirst(interleaved: Bool) throws {
        // Channels hold 1 through 8. The mean would be 4.5.
        #expect(try Self.downmixFirstSample(channels: 8, interleaved: interleaved) == 1)
    }

    @Test(arguments: [false, true]) func sixteenChannelsTakeTheFirst(interleaved: Bool) throws {
        #expect(try Self.downmixFirstSample(channels: 16, interleaved: interleaved) == 1)
    }

    @Test func theDownmixReadsFromTheRightOffset() throws {
        // The chunking loop calls this with an offset into a buffer bigger than
        // the scratch. An offset applied before the stride instead of after it
        // would read the wrong channel's samples and still look plausible.
        let source = try #require(Self.buffer(channels: 2, frames: 8, interleaved: true))
        // Overwrite so each frame differs: left is the frame number, right is
        // the frame number plus 10.
        for frame in 0..<8 {
            source.floatChannelData![0][frame * source.stride] = Float(frame)
            source.floatChannelData![1][frame * source.stride] = Float(frame + 10)
        }
        var destination = [Float](repeating: .nan, count: 4)
        destination.withUnsafeMutableBufferPointer { output in
            MicrophoneTap.downmix(source.floatChannelData!,
                                  channels: 2,
                                  stride: source.stride,
                                  from: 4,
                                  frames: 4,
                                  scale: 0.5,
                                  into: output.baseAddress!)
        }
        // Frames 4 through 7: (4 + 14)/2, (5 + 15)/2, ...
        #expect(destination == [9, 10, 11, 12])
    }

    // MARK: - The tap

    private static func makeTap(rate: Double, channels: Int = 1)
        -> (MicrophoneTap, AudioRingBuffer, DispatchSemaphore, MicrophoneCapturePlan)? {
        let configuration = OpusEncoderConfiguration.microphone
        let ring = AudioRingBuffer(capacity: configuration.sampleRate / 2 * configuration.channelCount,
                                   channelCount: configuration.channelCount)
        let wake = DispatchSemaphore(value: 0)
        let plan = Self.plan(rate, channels: channels)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Self.encoderRate,
                                         channels: 1,
                                         interleaved: false),
              let tap = MicrophoneTap(plan: plan, target: target, ring: ring, wake: wake)
        else { return nil }
        return (tap, ring, wake, plan)
    }

    @Test func aTapAtTheEncodersRateReachesTheRingUnchanged() throws {
        let (tap, ring, wake, plan) = try #require(Self.makeTap(rate: 48_000))
        let source = try #require(Self.buffer(channels: 1,
                                              frames: AVAudioFrameCount(plan.tapFrames),
                                              interleaved: false))
        tap.receive(source)

        #expect(ring.depthFrames == plan.tapFrames)
        // One wake per callback, not one per frame: the consumer drains
        // everything it finds, so more would be wasted syscalls.
        #expect(wake.wait(timeout: .now()) == .success)
        #expect(wake.wait(timeout: .now()) == .timedOut)

        var read = [Float](repeating: 0, count: plan.tapFrames)
        let count = read.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        #expect(count == plan.tapFrames)
        #expect(read.allSatisfy { $0 == 1 })
    }

    @Test func aBufferLargerThanTheScratchIsChunkedRatherThanTruncated() throws {
        // installTap treats its buffer size as a request. An engine that hands
        // over three and a half times what was asked for must not lose the
        // remainder, and the scratch is a fixed allocation, so the only answer
        // is to go round again.
        let (tap, ring, _, plan) = try #require(Self.makeTap(rate: 48_000))
        let frames = plan.tapFrames * 3 + plan.tapFrames / 2
        let source = try #require(Self.buffer(channels: 1,
                                              frames: AVAudioFrameCount(frames),
                                              interleaved: false))
        tap.receive(source)
        #expect(ring.depthFrames == frames)
    }

    @Test func anEmptyBufferIsIgnored() throws {
        let (tap, ring, wake, _) = try #require(Self.makeTap(rate: 48_000))
        let source = try #require(Self.buffer(channels: 1, frames: 64, interleaved: false))
        source.frameLength = 0
        tap.receive(source)
        #expect(ring.depthFrames == 0)
        #expect(wake.wait(timeout: .now()) == .timedOut)
    }

    @Test func everyRateResamplesIntoTheRing() throws {
        // The point is not the sample values, which a resampler is entitled to
        // change, but that a chunk at each rate arrives as roughly its own
        // duration of 48 kHz audio.
        for rate in Self.rates {
            let (tap, ring, _, plan) = try #require(Self.makeTap(rate: rate))
            let source = try #require(Self.buffer(channels: 1,
                                                  frames: AVAudioFrameCount(plan.tapFrames),
                                                  rate: rate,
                                                  interleaved: false))
            tap.receive(source)
            let expected = Double(plan.tapFrames) * Self.encoderRate / rate
            // A resampler holds back its filter delay on the first pass, so the
            // first chunk is allowed to be short. What it may not be is empty.
            #expect(ring.depthFrames > 0, "\(Int(rate)) Hz produced nothing")
            #expect(Double(ring.depthFrames) <= expected + 16,
                    "\(Int(rate)) Hz produced \(ring.depthFrames) frames for an expected \(expected)")
        }
    }

    @Test func theConvertedScratchIsNeverFilledToItsLimit() throws {
        // This is the test the slack number came from, and it is worth keeping
        // because the failure it catches is silent. AVAudioConverter does not
        // emit frames * ratio per pass, it emits in bursts: at 88.2 kHz, fed
        // 7526-frame chunks whose proportional answer is 4096, it asked to
        // write 5963 frames in one pass. With a buffer sized to the
        // proportional count plus 1024 it filled the buffer exactly, kept the
        // rest, and the backlog inside it became latency that never came back.
        // Nothing threw and no counter moved.
        for rate in Self.rates where rate != Self.encoderRate {
            let plan = Self.plan(rate)
            guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: rate, channels: 1, interleaved: false),
                  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: Self.encoderRate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: input, to: target),
                  let chunk = AVAudioPCMBuffer(pcmFormat: input,
                                               frameCapacity: AVAudioFrameCount(plan.tapFrames)),
                  let converted = AVAudioPCMBuffer(pcmFormat: target,
                                                   frameCapacity: AVAudioFrameCount(plan.convertedFrames))
            else {
                Issue.record("no converter for \(Int(rate)) Hz")
                continue
            }
            chunk.frameLength = chunk.frameCapacity

            var produced = 0
            let passes = 200
            for _ in 0..<passes {
                converted.frameLength = converted.frameCapacity
                var supplied = false
                let status = converter.convert(to: converted, error: nil) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return chunk
                }
                #expect(status != .error, "\(Int(rate)) Hz failed to convert")
                #expect(converted.frameLength < converted.frameCapacity,
                        "\(Int(rate)) Hz filled all \(converted.frameCapacity) frames, so it wanted more")
                produced += Int(converted.frameLength)
            }

            // And nothing backed up: what came out over 200 chunks is what the
            // ratio says, minus the resampler's own priming.
            let proportional = Double(plan.tapFrames * passes) * Self.encoderRate / rate
            #expect(Double(produced) > proportional - 512,
                    "\(Int(rate)) Hz produced \(produced) frames for an expected \(Int(proportional))")
        }
    }

    @Test func aRingThatIsFullDropsTheChunkRatherThanTearing() throws {
        // A tap that outruns the encode thread must lose whole chunks, not the
        // tail of one: a partial write puts every later frame out of phase.
        let (tap, ring, _, plan) = try #require(Self.makeTap(rate: 48_000))
        let source = try #require(Self.buffer(channels: 1,
                                              frames: AVAudioFrameCount(plan.tapFrames),
                                              interleaved: false))
        var written = 0
        for _ in 0..<80 {
            tap.receive(source)
            written += plan.tapFrames
        }
        #expect(ring.depthFrames <= ring.capacityFrames)
        #expect(ring.depthFrames % plan.tapFrames == 0)
        #expect(ring.droppedPackets > 0, "\(written) frames fitted a \(ring.capacityFrames) frame ring")
    }

    // MARK: - What a failure says

    @Test func everyCaptureFailureSaysWhichGateRefused() {
        let unavailable = MicrophoneCaptureError.deviceUnavailable(name: "Scarlett 2i2", status: -10851)
        #expect(unavailable.reason.contains("Scarlett 2i2"))
        #expect(unavailable.reason.contains("-10851"))

        let noFormat = MicrophoneCaptureError.noInputFormat(name: "Scarlett 2i2")
        #expect(noFormat.reason.contains("unplugged"))

        let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
                                 channels: 2, interleaved: false)!
        let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                               channels: 1, interleaved: false)!
        let noConverter = MicrophoneCaptureError.noConverter(from: from, to: to)
        #expect(noConverter.reason.contains("44100 Hz 2 ch"))
        #expect(noConverter.reason.contains("48000 Hz 1 ch"))

        // The engine failing is the entitlement or the permission far more
        // often than anything else, and the line says so because that is the
        // one a person can act on.
        let engine = MicrophoneCaptureError.engineWouldNotStart(
            underlying: NSError(domain: "com.apple.coreaudio.avfaudio", code: -10875))
        #expect(engine.reason.contains("permission"))

        // Anything that is not a capture error still reads as something.
        #expect(!MicrophoneCaptureError.reason(for: OpusEncoderError.frameRejected(status: -1)).isEmpty)
    }
}
