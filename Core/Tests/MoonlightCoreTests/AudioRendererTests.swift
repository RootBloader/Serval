import AudioToolbox
import CoreAudioTypes
import Synchronization
import Testing
@testable import MoonlightCore

// Nothing here starts an AVAudioEngine or asks for an output device: a build
// machine has neither. What is under test is the part that has to be right
// before a speaker is involved at all, which is the decode-and-hand-over path
// the C core drives.

// MARK: - A decoder that is not a codec

private final class FakeOpusDecoder: OpusDecoding, Sendable {
    struct Log {
        var configuration: OpusStreamConfiguration?
        /// One entry per call, so a renderer that decoded twice or not at all
        /// shows up immediately.
        var packetSizes: [Int] = []
        var outputCapacities: [Int] = []
        var framesPerCall = 0
        var channelCount = 0
        var failing = false
    }

    let log = Mutex(Log())

    init(configuration: OpusStreamConfiguration) throws {
        log.withLock { log in
            log.configuration = configuration
            log.framesPerCall = configuration.samplesPerFrame
            log.channelCount = configuration.channelCount
        }
    }

    /// Writes a run of distinct values so the renderer cannot pass the test by
    /// handing on zeroes.
    func decode(_ packet: UnsafeRawBufferPointer,
                into output: UnsafeMutableBufferPointer<Float>) throws -> Int {
        let plan = log.withLock { log -> (frames: Int, channels: Int, failing: Bool, call: Int) in
            log.packetSizes.append(packet.count)
            log.outputCapacities.append(output.count)
            return (log.framesPerCall, log.channelCount, log.failing, log.packetSizes.count)
        }
        if plan.failing { throw OpusDecoderError.packetRejected(status: -1) }
        let samples = min(plan.frames * plan.channels, output.count)
        for index in 0..<samples {
            output[index] = Float(plan.call * 1000 + index)
        }
        return plan.frames
    }
}

private func stereoConfiguration(samplesPerFrame: Int = 240) -> OpusStreamConfiguration {
    OpusStreamConfiguration(sampleRate: 48_000,
                            channelCount: 2,
                            streams: 1,
                            coupledStreams: 1,
                            samplesPerFrame: samplesPerFrame,
                            mapping: [0, 1])
}

/// Catches the decoder the renderer built, so a test can inspect what the
/// renderer asked of it. A class rather than a bare `Mutex` because `Mutex` is
/// noncopyable and cannot be returned in a tuple.
private final class DecoderHolder: Sendable {
    private let slot = Mutex<FakeOpusDecoder?>(nil)

    var decoder: FakeOpusDecoder? { slot.withLock { $0 } }

    func hold(_ decoder: FakeOpusDecoder) { slot.withLock { $0 = decoder } }
}

private func rendererWithFakeDecoder() -> (AudioEngineRenderer, DecoderHolder) {
    let holder = DecoderHolder()
    let renderer = AudioEngineRenderer(makeDecoder: { configuration in
        let made = try FakeOpusDecoder(configuration: configuration)
        holder.hold(made)
        return made
    })
    return (renderer, holder)
}

private func play(_ bytes: [UInt8], on renderer: AudioEngineRenderer) {
    var packet = bytes
    packet.withUnsafeMutableBytes { renderer.play(sample: UnsafeRawBufferPointer($0)) }
}

private func drain(_ renderer: AudioEngineRenderer, upTo count: Int) -> [Float] {
    guard let ring = renderer.outputBuffer else { return [] }
    var destination = [Float](repeating: .nan, count: count)
    let read = destination.withUnsafeMutableBufferPointer { ring.read(into: $0) }
    return Array(destination.prefix(read))
}

// MARK: - Tests

@Suite struct AudioRendererTests {
    @Test func aPacketArrivingBeforeSetupIsIgnored() {
        // The core can call decodeAndPlaySample before, or instead of, a
        // successful init. Nothing is allocated yet, so this must return rather
        // than dereference.
        let renderer = AudioEngineRenderer()
        play([0xFC, 0x01, 0x02, 0x03], on: renderer)
        #expect(renderer.playedFrames == 0)
        #expect(renderer.droppedPackets == 0)
        #expect(renderer.bufferDepth == 0)
        #expect(renderer.bufferCapacity == 0)
        #expect(renderer.outputBuffer == nil)
        // And after cleanup with no setup in between.
        renderer.stop()
        renderer.cleanup()
        play([0xFC], on: renderer)
        #expect(renderer.playedFrames == 0)
    }

    /// The core reports a lost packet by calling its audio callback with a
    /// NULL buffer. Swallowing that would turn every lost packet into an
    /// unannounced discontinuity that nothing could even count.
    @Test func aLostPacketIsConcealedWithSilenceAndCounted() {
        let (renderer, holder) = rendererWithFakeDecoder()
        let configuration = stereoConfiguration()
        #expect(renderer.setup(configuration: .stereo, opus: configuration))

        renderer.concealLostPacket()
        #expect(renderer.lostPackets == 1)
        // One packet of silence went in, so the ring's depth still tracks real
        // time rather than quietly running ahead of the host.
        #expect(renderer.bufferDepth == configuration.samplesPerFrame)
        // Concealment is not a decode; the decoder was never asked.
        #expect(holder.decoder?.log.withLock { $0.packetSizes.isEmpty } == true)

        renderer.concealLostPacket()
        #expect(renderer.lostPackets == 2)
        #expect(renderer.droppedPackets == 0)
    }

    @Test func concealingBeforeSetupIsIgnored() {
        let renderer = AudioEngineRenderer()
        renderer.concealLostPacket()
        #expect(renderer.lostPackets == 0)
        #expect(renderer.bufferDepth == 0)
    }

    @Test func setupBuildsTheDecoderFromWhatTheHostNegotiated() {
        let (renderer, decoder) = rendererWithFakeDecoder()
        let configuration = stereoConfiguration()
        #expect(renderer.setup(configuration: .stereo, opus: configuration))
        #expect(decoder.decoder?.log.withLock { $0.configuration } == configuration)
    }

    @Test func onePacketIsOneDecodeAndTheSamplesGoStraightOn() {
        let (renderer, decoder) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))

        play([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77], on: renderer)

        let log = decoder.decoder!.log.withLock { $0 }
        // Exactly one decode, handed the exact bytes the core supplied.
        #expect(log.packetSizes == [7])
        // The scratch buffer is one packet of interleaved stereo.
        #expect(log.outputCapacities == [480])

        // 240 frames of stereo is 480 interleaved samples, and they reach the
        // render thread's side of the ring unchanged.
        #expect(renderer.bufferDepth == 240)
        let samples = drain(renderer, upTo: 480)
        #expect(samples.count == 480)
        #expect(samples.first == 1000)
        #expect(samples.last == Float(1000 + 479))
        #expect(renderer.playedFrames == 240)
        #expect(renderer.droppedPackets == 0)
    }

    @Test func everyPacketGetsItsOwnDecodeCall() {
        let (renderer, decoder) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))

        play([0x01], on: renderer)
        play([0x02, 0x03], on: renderer)
        play([0x04, 0x05, 0x06], on: renderer)

        #expect(decoder.decoder!.log.withLock { $0.packetSizes } == [1, 2, 3])
        #expect(renderer.bufferDepth == 720)
    }

    @Test func aPacketTheDecoderRejectsIsAGapAndNotACrash() {
        let (renderer, decoder) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))
        decoder.decoder!.log.withLock { $0.failing = true }

        play([0xAA, 0xBB], on: renderer)

        #expect(renderer.bufferDepth == 0)
        #expect(renderer.droppedPackets == 0)
        #expect(decoder.decoder!.log.withLock { $0.packetSizes } == [2])
    }

    @Test func theBufferIsSizedFromTheConfigurationAndNotFrom240() {
        // 20 ms packets rather than the usual 5 ms. A renderer that hardcoded
        // 240 would hand the decoder a buffer a quarter of the size it needs
        // and size the ring for a quarter of the audio.
        let (wide, wideDecoder) = rendererWithFakeDecoder()
        #expect(wide.setup(configuration: .stereo, opus: stereoConfiguration(samplesPerFrame: 960)))
        play([0x01], on: wide)
        #expect(wideDecoder.decoder!.log.withLock { $0.outputCapacities } == [1920])
        #expect(wide.bufferDepth == 960)
        // Eight packets of 960 frames, well clear of the 4096-frame floor.
        #expect(wide.bufferCapacity == 7680)

        let (narrow, narrowDecoder) = rendererWithFakeDecoder()
        #expect(narrow.setup(configuration: .stereo, opus: stereoConfiguration(samplesPerFrame: 120)))
        play([0x01], on: narrow)
        #expect(narrowDecoder.decoder!.log.withLock { $0.outputCapacities } == [240])
        #expect(narrow.bufferDepth == 120)
        // Eight 120-frame packets is under the floor, so the floor wins.
        #expect(narrow.bufferCapacity == 4096)
    }

    @Test func packetsAreDroppedRatherThanQueuedWhenNobodyIsDraining() {
        let (renderer, _) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))
        let capacity = renderer.bufferCapacity
        #expect(capacity == 4096)

        // Nothing is reading, which is what a stalled or unstarted engine looks
        // like from this side. The ring fills and then refuses.
        for _ in 0..<40 {
            play([0x01], on: renderer)
        }

        #expect(renderer.bufferDepth <= capacity)
        #expect(renderer.droppedPackets > 0)
        // 40 packets of 240 frames is 9600, against a 4096-frame ring: seventeen
        // fit, the rest are dropped.
        #expect(renderer.droppedPackets == 40 - capacity / 240)
        #expect(renderer.playedFrames == 0)

        // Draining makes room and the drops stop.
        let dropsSoFar = renderer.droppedPackets
        _ = drain(renderer, upTo: 4096 * 2)
        play([0x01], on: renderer)
        #expect(renderer.droppedPackets == dropsSoFar)
    }

    @Test func aDrainTheRingCannotFillIsCountedAsAnUnderrun() {
        // The render thread starving is the audio artifact's other face: the
        // ring walks empty and every pull after that comes up short. The overlay
        // reads this through the renderer, so the renderer has to expose it.
        let (renderer, _) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))
        #expect(renderer.bufferUnderruns == 0)

        // One packet in, far more than one drained out: the drain empties the
        // ring and then finds nothing.
        play([0x01], on: renderer)
        _ = drain(renderer, upTo: 480 * 4)
        #expect(renderer.bufferUnderruns == 1)

        _ = drain(renderer, upTo: 480)
        #expect(renderer.bufferUnderruns == 2)

        // A drain that the ring fully satisfies does not move it.
        play([0x02], on: renderer)
        _ = drain(renderer, upTo: 480)
        #expect(renderer.bufferUnderruns == 2)
    }

    @Test func surroundBuildsAMultichannelGraph() {
        // Surround is no longer refused: setup builds the decoder and a ring
        // sized for the negotiated channel count, six here, and the fake decoder
        // sees that channel count.
        let (renderer, decoder) = rendererWithFakeDecoder()
        let surround = OpusStreamConfiguration(sampleRate: 48_000,
                                               channelCount: 6,
                                               streams: 4,
                                               coupledStreams: 2,
                                               samplesPerFrame: 240,
                                               mapping: [0, 4, 1, 5, 2, 3])
        #expect(renderer.setup(configuration: .surround51, opus: surround))
        #expect(decoder.decoder?.log.withLock { $0.channelCount } == 6)
        #expect(renderer.outputBuffer != nil)

        // One decode of 240 frames of 6-channel audio is 1440 interleaved
        // samples, and the scratch buffer the decoder is handed is that wide.
        play([0x01], on: renderer)
        #expect(decoder.decoder!.log.withLock { $0.outputCapacities } == [1440])
        #expect(renderer.bufferDepth == 240)
    }

    @Test func sevenOneBuildsAnEightChannelGraph() {
        let (renderer, decoder) = rendererWithFakeDecoder()
        let surround = OpusStreamConfiguration(sampleRate: 48_000,
                                               channelCount: 8,
                                               streams: 5,
                                               coupledStreams: 3,
                                               samplesPerFrame: 240,
                                               mapping: [0, 6, 1, 7, 2, 3, 4, 5])
        #expect(renderer.setup(configuration: .surround71, opus: surround))
        #expect(decoder.decoder?.log.withLock { $0.channelCount } == 8)
        play([0x01], on: renderer)
        // 240 frames of eight channels is 1920 interleaved samples per decode.
        #expect(decoder.decoder!.log.withLock { $0.outputCapacities } == [1920])
        #expect(renderer.bufferDepth == 240)
    }

    @Test func aSurroundRequestNegotiatedDownToStereoBuildsAStereoGraph() {
        // The picker lets a user ask for 5.1, but a host that cannot encode
        // surround negotiates a plain stereo Opus stream, and that is what the
        // C core hands to setup: the requested AudioConfiguration says 5.1 while
        // the OpusStreamConfiguration says two channels, one stream. setup sizes
        // everything from the negotiated stream, not from the request, so the
        // graph is stereo and nothing tries to pull six channels out of a
        // two-channel decode. This is the clean fallback the surround picker
        // promises.
        let (renderer, decoder) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .surround51, opus: stereoConfiguration()))
        #expect(decoder.decoder?.log.withLock { $0.channelCount } == 2)

        play([0x01], on: renderer)
        // 240 frames of stereo is 480 interleaved samples: a stereo scratch, not
        // the 1440 a six-channel build would allocate.
        #expect(decoder.decoder!.log.withLock { $0.outputCapacities } == [480])
        #expect(renderer.bufferDepth == 240)
    }

    @Test func theDefaultFactoryRoutesAStereoNegotiationToCoreAudioEvenWhenSurroundWasRequested() {
        // The default decoder factory splits by stream shape, not by the
        // requested AudioConfiguration: a single stream of two channels is the
        // stereo Core Audio decoder even when the user asked for 5.1, so a
        // surround request the host answered with stereo stays on the untouched
        // Core Audio path rather than routing real stereo through libopus.
        let renderer = AudioEngineRenderer()
        #expect(renderer.setup(configuration: .surround51, opus: stereoConfiguration()))
        #expect(renderer.outputBuffer != nil)
    }

    @Test func aDecoderThatCannotBeBuiltFailsSetup() {
        struct NoDecoder: Error {}
        let renderer = AudioEngineRenderer(makeDecoder: { _ in throw NoDecoder() })
        #expect(!renderer.setup(configuration: .stereo, opus: stereoConfiguration()))
        #expect(renderer.outputBuffer == nil)
    }

    @Test func aNonsenseConfigurationFailsSetup() {
        let (renderer, _) = rendererWithFakeDecoder()
        let broken = OpusStreamConfiguration(sampleRate: 0,
                                             channelCount: 2,
                                             streams: 1,
                                             coupledStreams: 1,
                                             samplesPerFrame: 240,
                                             mapping: [0, 1])
        #expect(!renderer.setup(configuration: .stereo, opus: broken))
    }

    @Test func theCountersSurviveCleanupSoAHudCanStillReadThem() {
        let (renderer, _) = rendererWithFakeDecoder()
        #expect(renderer.setup(configuration: .stereo, opus: stereoConfiguration()))
        play([0x01], on: renderer)
        _ = drain(renderer, upTo: 480)
        renderer.stop()
        renderer.cleanup()
        #expect(renderer.playedFrames == 240)
        #expect(renderer.bufferCapacity == 4096)
    }
}

// MARK: - The real decoder

@Suite struct CoreAudioOpusDecoderTests {
    @Test func macOSShipsAnOpusDecoder() throws {
        // The premise of this whole file. If this ever fails on a supported
        // macOS, the pipeline needs a vendored libopus and this is where that
        // shows up first.
        var size: UInt32 = 0
        #expect(AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs,
                                           0, nil, &size) == noErr)
        var identifiers = [AudioFormatID](repeating: 0,
                                          count: Int(size) / MemoryLayout<AudioFormatID>.size)
        #expect(AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs,
                                       0, nil, &size, &identifiers) == noErr)
        #expect(identifiers.contains(kAudioFormatOpus))
    }

    @Test func rawOpusPacketsComeBackAsAudio() throws {
        // Sunshine's default: 48 kHz stereo, 240 samples a packet, one stream.
        let configuration = stereoConfiguration()
        let packets = try encodeOpusPackets(frameCount: 4800, configuration: configuration)
        #expect(packets.count >= 15)
        // A raw Opus packet starts with a TOC byte, which is what the C core
        // hands over and what this decoder has to accept without a container.
        #expect(packets.allSatisfy { !$0.isEmpty })

        let decoder = try CoreAudioOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: configuration.samplesPerFrame * 2)
        var totalFrames = 0
        var energy = 0.0

        for packet in packets {
            let frames = try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
            #expect(frames <= configuration.samplesPerFrame)
            totalFrames += frames
            for index in 0..<(frames * 2) {
                energy += Double(output[index] * output[index])
            }
        }

        // Every packet but the decoder's priming one comes back whole.
        #expect(totalFrames >= (packets.count - 1) * configuration.samplesPerFrame)
        let rms = (energy / Double(totalFrames * 2)).squareRoot()
        // The source is a half-amplitude sine, so anything near zero means the
        // decoder produced silence and the assertions above measured nothing.
        #expect(rms > 0.1)
    }

    @Test func aPacketDurationOtherThan240IsHonoured() throws {
        let configuration = stereoConfiguration(samplesPerFrame: 960)
        let packets = try encodeOpusPackets(frameCount: 9600, configuration: configuration)
        let decoder = try CoreAudioOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: configuration.samplesPerFrame * 2)
        var totalFrames = 0
        for packet in packets {
            totalFrames += try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
        }
        #expect(totalFrames >= (packets.count - 1) * configuration.samplesPerFrame)
    }

    @Test func anEmptyPacketDecodesToNothingRatherThanThrowing() throws {
        let decoder = try CoreAudioOpusDecoder(configuration: stereoConfiguration())
        var output = [Float](repeating: 0, count: 480)
        let frames = try output.withUnsafeMutableBufferPointer { destination in
            try decoder.decode(UnsafeRawBufferPointer(start: nil, count: 0), into: destination)
        }
        #expect(frames == 0)
    }

    @Test func multistreamSurroundIsRefusedAtConstruction() {
        // Core Audio has a plain Opus decoder, not a multistream one, so 5.1 has
        // to fail loudly here rather than quietly downmix.
        let surround = OpusStreamConfiguration(sampleRate: 48_000,
                                               channelCount: 6,
                                               streams: 4,
                                               coupledStreams: 2,
                                               samplesPerFrame: 240,
                                               mapping: [0, 4, 1, 5, 2, 3])
        #expect(throws: OpusDecoderError.self) {
            _ = try CoreAudioOpusDecoder(configuration: surround)
        }
    }

    @Test func aZeroLengthPacketConfigurationIsRefused() {
        #expect(throws: OpusDecoderError.self) {
            _ = try CoreAudioOpusDecoder(configuration: stereoConfiguration(samplesPerFrame: 0))
        }
    }
}

// MARK: - Making real Opus packets

/// Interleaved float PCM the encoder callback can hand out in slices. The
/// storage is owned rather than borrowed from an Array because the buffer list
/// keeps the pointer after the callback returns.
private final class PCMSource {
    let storage: UnsafeMutableBufferPointer<Float>
    let channelCount: Int
    var offset = 0

    init(frameCount: Int, channelCount: Int) {
        self.storage = UnsafeMutableBufferPointer<Float>.allocate(
            capacity: frameCount * channelCount)
        self.channelCount = channelCount
        // A 440 Hz sine at half amplitude, loud enough that silence is obvious.
        for frame in 0..<frameCount {
            let value = Float(sin(2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0)) * 0.5
            for channel in 0..<channelCount {
                storage[frame * channelCount + channel] = value
            }
        }
    }

    deinit {
        storage.deallocate()
    }

    var frameCount: Int { storage.count / channelCount }
}

private let supplyPCM: AudioConverterComplexInputDataProc = {
    _, packetCount, bufferList, packetDescriptions, userData in
    guard let userData else {
        packetCount.pointee = 0
        return noErr
    }
    let source = Unmanaged<PCMSource>.fromOpaque(userData).takeUnretainedValue()
    let remaining = source.frameCount - source.offset
    guard remaining > 0 else {
        packetCount.pointee = 0
        return noErr
    }
    let frames = min(Int(packetCount.pointee), remaining)
    packetCount.pointee = UInt32(frames)
    bufferList.pointee.mNumberBuffers = 1
    bufferList.pointee.mBuffers.mNumberChannels = UInt32(source.channelCount)
    bufferList.pointee.mBuffers.mDataByteSize =
        UInt32(frames * source.channelCount * MemoryLayout<Float>.size)
    bufferList.pointee.mBuffers.mData = UnsafeMutableRawPointer(
        source.storage.baseAddress!.advanced(by: source.offset * source.channelCount))
    source.offset += frames
    packetDescriptions?.pointee = nil
    return noErr
}

private struct OpusEncodingFailed: Error {
    var status: OSStatus
}

/// Encodes a sine into raw Opus packets with Core Audio's own encoder, which is
/// the only way to get packets shaped like a host's without a host or a
/// vendored codec. Needs no output device.
private func encodeOpusPackets(frameCount: Int,
                               configuration: OpusStreamConfiguration) throws -> [[UInt8]] {
    let channels = UInt32(configuration.channelCount)
    let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size)
    var pcm = AudioStreamBasicDescription(
        mSampleRate: Double(configuration.sampleRate),
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: channels,
        mBitsPerChannel: 32,
        mReserved: 0)
    var opus = AudioStreamBasicDescription()
    opus.mSampleRate = Double(configuration.sampleRate)
    opus.mFormatID = kAudioFormatOpus
    opus.mChannelsPerFrame = channels
    opus.mFramesPerPacket = UInt32(configuration.samplesPerFrame)

    var converter: AudioConverterRef?
    let created = AudioConverterNew(&pcm, &opus, &converter)
    guard created == noErr, let converter else { throw OpusEncodingFailed(status: created) }
    defer { AudioConverterDispose(converter) }

    let source = PCMSource(frameCount: frameCount, channelCount: configuration.channelCount)
    let packetsPerPass = 16
    var packets: [[UInt8]] = []
    var scratch = [UInt8](repeating: 0, count: 4096 * packetsPerPass)
    var descriptions = [AudioStreamPacketDescription](repeating: .init(), count: packetsPerPass)

    while true {
        var count = UInt32(packetsPerPass)
        var bufferList = AudioBufferList()
        bufferList.mNumberBuffers = 1
        var status: OSStatus = noErr
        scratch.withUnsafeMutableBytes { bytes in
            bufferList.mBuffers.mNumberChannels = channels
            bufferList.mBuffers.mDataByteSize = UInt32(bytes.count)
            bufferList.mBuffers.mData = bytes.baseAddress
            status = AudioConverterFillComplexBuffer(
                converter, supplyPCM, Unmanaged.passUnretained(source).toOpaque(),
                &count, &bufferList, &descriptions)
        }
        for index in 0..<Int(count) {
            let description = descriptions[index]
            let start = Int(description.mStartOffset)
            packets.append(Array(scratch[start..<(start + Int(description.mDataByteSize))]))
        }
        if count == 0 || status != noErr { break }
    }
    guard !packets.isEmpty else { throw OpusEncodingFailed(status: -1) }
    return packets
}

// The rebuffer state machine: after the ring drains, the render thread must
// hold silence until a cushion is rebuilt, then play, so a network stall (an
// AWDL burst on Wi-Fi is the one that prompted this) recovers on its own
// rather than crackling along the floor until the pipeline is drained by hand.
@Suite struct AudioRenderStateTests {
    typealias RenderState = AudioEngineRenderer.RenderState

    @Test func primesFromEmptyBeforePlaying() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 4000)
        // Below target: hold silence, do not read.
        #expect(state.decide(depthFrames: 0) == .hold)
        #expect(state.decide(depthFrames: 999) == .hold)
        // Reaches the cushion: resume, which is the pull that trims.
        #expect(state.decide(depthFrames: 1000) == .resume)
    }

    @Test func staysPrimedThroughShallowDips() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 4000)
        #expect(state.decide(depthFrames: 1000) == .resume)
        // Once primed, a depth below target still plays: a partial pull fills
        // the tail with silence, it does not trigger a full rebuffer.
        #expect(state.decide(depthFrames: 200) == .play)
        #expect(state.decide(depthFrames: 0) == .play)
    }

    @Test func rebuffersAfterAFullDrainAndRecovers() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 4000)
        #expect(state.decide(depthFrames: 1000) == .resume)
        // The ring emptied completely: back to rebuffering, and one step deeper
        // than the cushion that just failed.
        state.drained()
        #expect(state.targetFrames == 1480)
        #expect(state.decide(depthFrames: 1000) == .hold)   // the old cushion is no longer enough
        #expect(state.decide(depthFrames: 1480) == .resume) // the new one is
    }

    /// The cushion grows on every starvation, because a depth that starved once
    /// is a depth this link cannot hold. Pinning it at the floor instead
    /// starved 23 times in 134 seconds, which is audible.
    @Test func theCushionGrowsWithEveryStarvation() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 1600)
        #expect(state.targetFrames == 1000)
        state.drained()
        #expect(state.targetFrames == 1480)
        // And stops at the ceiling rather than eating the whole ring.
        state.drained()
        state.drained()
        #expect(state.targetFrames == 1600)
    }

    /// A link that misbehaved during one bad minute should not pay for it all
    /// session, so clean pulls give the cushion back a step at a time. It never
    /// goes below where the stream started.
    @Test func theCushionDecaysBackWhileTheLinkBehaves() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 4000)
        state.drained()
        state.drained()
        #expect(state.targetFrames == 1960)

        for _ in 0..<5579 { state.noteCleanPull() }
        #expect(state.targetFrames == 1960)  // not yet
        state.noteCleanPull()
        #expect(state.targetFrames == 1720)  // one step back, half what growth took

        for _ in 0..<(5580 * 3) { state.noteCleanPull() }
        #expect(state.targetFrames == 1000)  // back to the floor
        for _ in 0..<20000 { state.noteCleanPull() }
        #expect(state.targetFrames == 1000)  // and no further
    }

    /// `.resume` is reported exactly once per recovery, because it is what
    /// triggers the trim. Reporting it twice would discard a second cushion the
    /// stream had legitimately built.
    @Test func resumeIsReportedOncePerRecovery() {
        let state = RenderState(targetFrames: 1000, ceilingFrames: 4000)
        #expect(state.decide(depthFrames: 4000) == .resume)
        #expect(state.decide(depthFrames: 4000) == .play)
        #expect(state.decide(depthFrames: 4000) == .play)
        state.drained()
        #expect(state.decide(depthFrames: 4000) == .resume)
    }
}

/// The ratchet this exists to stop. Measured: three dropouts walked one stream
/// from 20 ms to 56 ms of standing audio latency while the two clocks stayed
/// within 11 ppm of each other over two uninterrupted minutes. Nothing was
/// drifting. The buffer was refilling past its target on every recovery and
/// never coming back down.
@Suite struct AudioRingTrimTests {
    private func filled(frames: Int, channels: Int = 2) -> AudioRingBuffer {
        let ring = AudioRingBuffer(capacity: 8192 * channels, channelCount: channels)
        let samples = [Float](repeating: 0.5, count: frames * channels)
        samples.withUnsafeBufferPointer { _ = ring.write($0) }
        return ring
    }

    @Test func trimDiscardsOnlyTheExcess() {
        let ring = filled(frames: 4000)
        #expect(ring.depthFrames == 4000)
        #expect(ring.trim(toDepthFrames: 1000) == 3000)
        #expect(ring.depthFrames == 1000)
        #expect(ring.trimmedFrameCount == 3000)
    }

    @Test func trimIsANoOpBelowTheTarget() {
        let ring = filled(frames: 500)
        #expect(ring.trim(toDepthFrames: 1000) == 0)
        #expect(ring.depthFrames == 500)
        #expect(ring.trimmedFrameCount == 0)
    }

    @Test func trimLeavesTheRingReadable() {
        let ring = filled(frames: 4000)
        ring.trim(toDepthFrames: 1000)
        var out = [Float](repeating: 0, count: 1000 * 2)
        let read = out.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        #expect(read == 1000 * 2)
        #expect(out.allSatisfy { $0 == 0.5 })
        #expect(ring.depthFrames == 0)
    }

    /// The producer keeps writing across a trim, so the space the trim freed has
    /// to be usable rather than merely accounted for.
    @Test func theProducerCanRefillTrimmedSpace() {
        let ring = filled(frames: 4000)
        ring.trim(toDepthFrames: 1000)
        let more = [Float](repeating: 0.25, count: 3000 * 2)
        #expect(more.withUnsafeBufferPointer { ring.write($0) } == true)
        #expect(ring.depthFrames == 4000)
    }
}
