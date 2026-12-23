import COpus
import Foundation
import Testing
@testable import MoonlightCore

// The microphone encoder, exercised against real audio with no capture device.
// A generated sine goes in, real Opus packets come out, and the in-tree mono
// decoder turns them back into audio. What this checks is that the encoder
// produces something a decoder recognises and that the settings actually
// reached libopus, not the audio quality.
//
// The bitrate suite is load-bearing beyond what it looks like. libopus is
// configured through opus_encoder_ctl, a C variadic function Swift cannot call,
// so every setting goes through a wrapper in Sources/COpus/shim.c. A wrapper
// that compiled, linked, and quietly did nothing would look exactly like a
// working one from Swift. Comparing packet sizes across a bitrate change is the
// cheapest thing that can tell the difference.

@Suite struct OpusEncoderTests {
    private static let microphone = OpusEncoderConfiguration.microphone

    /// One frame of a 440 Hz sine at half amplitude, continuing from `phase`.
    ///
    /// Half amplitude rather than full so the soft clipper in the Xbox 360
    /// effect has headroom to be measured against, and a real tone rather than
    /// noise so an encoder cannot pass by emitting whatever it likes.
    private static func sine(frames: Int,
                             phase: inout Double,
                             sampleRate: Double = 48_000,
                             hertz: Double = 440) -> [Float] {
        let step = 2 * Double.pi * hertz / sampleRate
        var samples = [Float](repeating: 0, count: frames)
        for index in 0..<frames {
            samples[index] = Float(sin(phase) * 0.5)
            phase += step
        }
        return samples
    }

    private static func encodeSine(_ encoder: any OpusEncoding,
                                   frameCount: Int,
                                   phase: inout Double) throws -> [[UInt8]] {
        var packets: [[UInt8]] = []
        var scratch = [UInt8](repeating: 0,
                              count: OpusEncoderConfiguration.maximumPacketBytes)
        for _ in 0..<frameCount {
            let pcm = sine(frames: microphone.samplesPerFrame, phase: &phase)
            let written = try pcm.withUnsafeBufferPointer { input in
                try scratch.withUnsafeMutableBytes { output in
                    try encoder.encode(input, into: output)
                }
            }
            if written > 0 { packets.append(Array(scratch[0..<written])) }
        }
        return packets
    }

    @Test func encodesAToneIntoOpusPackets() throws {
        let encoder = try LibOpusEncoder(configuration: Self.microphone)
        var phase = 0.0
        let packets = try Self.encodeSine(encoder, frameCount: 25, phase: &phase)

        // 25 frames of a continuous tone is not a case where DTX should swallow
        // anything, so every frame should have produced a packet.
        #expect(packets.count == 25)
        #expect(packets.allSatisfy { !$0.isEmpty })
    }

    @Test func packetsDecodeBackIntoAudio() throws {
        let encoder = try LibOpusEncoder(configuration: Self.microphone)
        var phase = 0.0
        let packets = try Self.encodeSine(encoder, frameCount: 10, phase: &phase)
        try #require(!packets.isEmpty)

        // The mono path through the decoder the renderer already uses. This is
        // also the check that a 1-channel stream is decodable at all, which the
        // microphone depends on.
        let decoder = try CoreAudioOpusDecoder(
            configuration: OpusStreamConfiguration(sampleRate: 48_000,
                                                   channelCount: 1,
                                                   streams: 1,
                                                   coupledStreams: 0,
                                                   samplesPerFrame: microphoneFrames,
                                                   mapping: [0]))

        var decoded: [Float] = []
        var output = [Float](repeating: 0, count: microphoneFrames)
        for packet in packets {
            let frames = try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { into in
                    try decoder.decode(bytes, into: into)
                }
            }
            decoded.append(contentsOf: output[0..<frames])
        }

        // An encoder that emitted well-formed silence would pass a "did it
        // decode" check. Energy is what says the tone survived the round trip.
        try #require(!decoded.isEmpty)
        let rms = (decoded.reduce(0) { $0 + Double($1 * $1) } / Double(decoded.count)).squareRoot()
        #expect(rms > 0.1, "decoded audio was silent or near-silent (rms \(rms))")
    }

    private var microphoneFrames: Int { Self.microphone.samplesPerFrame }

    @Test func aLowerBitrateProducesSmallerPackets() throws {
        let encoder = try LibOpusEncoder(configuration: Self.microphone)
        var phase = 0.0

        // Discard the first few frames at each rate: libopus takes a moment to
        // settle after a rate change, and the point here is the steady state.
        _ = try Self.encodeSine(encoder, frameCount: 5, phase: &phase)
        let atDefault = try Self.encodeSine(encoder, frameCount: 20, phase: &phase)

        encoder.setBitrate(8_000)
        _ = try Self.encodeSine(encoder, frameCount: 5, phase: &phase)
        let atEight = try Self.encodeSine(encoder, frameCount: 20, phase: &phase)

        try #require(!atDefault.isEmpty)
        try #require(!atEight.isEmpty)
        let averageDefault = Double(atDefault.reduce(0) { $0 + $1.count }) / Double(atDefault.count)
        let averageEight = Double(atEight.reduce(0) { $0 + $1.count }) / Double(atEight.count)

        // 24 kbps over 20 ms is 60 bytes a packet, 8 kbps is 20. The assertion
        // is deliberately loose about the exact sizes and strict about the
        // direction, because the direction is what proves the ctl wrapper is
        // not a no-op.
        #expect(averageEight < averageDefault,
                "8 kbps averaged \(averageEight) bytes, 24 kbps averaged \(averageDefault)")
        #expect(averageDefault > 30, "24 kbps packets were suspiciously small (\(averageDefault) bytes)")
    }

    @Test func refusesAFrameSizeOpusCannotEncode() {
        // 700 samples is not 2.5, 5, 10, 20, 40 or 60 ms at 48 kHz.
        var configuration = OpusEncoderConfiguration.microphone
        configuration.samplesPerFrame = 700
        #expect(throws: OpusEncoderError.self) {
            _ = try LibOpusEncoder(configuration: configuration)
        }
    }

    @Test func refusesAChannelCountOpusCannotEncode() {
        var configuration = OpusEncoderConfiguration.microphone
        configuration.channelCount = 6
        #expect(throws: OpusEncoderError.self) {
            _ = try LibOpusEncoder(configuration: configuration)
        }
    }

    @Test func refusesToReadPastAShortInputBuffer() throws {
        let encoder = try LibOpusEncoder(configuration: Self.microphone)
        let short = [Float](repeating: 0, count: Self.microphone.samplesPerFrame - 1)
        var packet = [UInt8](repeating: 0, count: OpusEncoderConfiguration.maximumPacketBytes)
        #expect(throws: OpusEncoderError.self) {
            _ = try short.withUnsafeBufferPointer { input in
                try packet.withUnsafeMutableBytes { output in
                    try encoder.encode(input, into: output)
                }
            }
        }
    }
}
