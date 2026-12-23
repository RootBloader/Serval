import COpus
import Foundation
import Testing
@testable import MoonlightCore

// The surround decoder, exercised against real Opus multistream packets. There
// is no output device and no host here: the vendored libopus encoder makes the
// packets, so this is a full encode-then-decode round trip that runs on a build
// machine. What it checks is the contract the renderer depends on, that one
// packet decodes to samplesPerFrame frames across the negotiated channel count,
// not the audio quality, which only a real 5.1/7.1 stream can judge.

@Suite struct MultistreamOpusDecoderTests {
    /// The Sunshine/moonlight 5.1 layout: four Opus streams, two of them coupled,
    /// six output channels.
    private static func config51(samplesPerFrame: Int = 240) -> OpusStreamConfiguration {
        OpusStreamConfiguration(sampleRate: 48_000,
                                channelCount: 6,
                                streams: 4,
                                coupledStreams: 2,
                                samplesPerFrame: samplesPerFrame,
                                mapping: [0, 1, 2, 3, 4, 5])
    }

    /// The 7.1 layout: five streams, three coupled, eight output channels.
    private static func config71(samplesPerFrame: Int = 240) -> OpusStreamConfiguration {
        OpusStreamConfiguration(sampleRate: 48_000,
                                channelCount: 8,
                                streams: 5,
                                coupledStreams: 3,
                                samplesPerFrame: samplesPerFrame,
                                mapping: [0, 1, 2, 3, 4, 5, 6, 7])
    }

    @Test func fiveOneDecodesToTheRightFrameCount() throws {
        let configuration = Self.config51()
        let packets = try encodeMultistreamPackets(frameCount: 4800, configuration: configuration)
        #expect(packets.count >= 15)

        let decoder = try MultistreamOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: configuration.samplesPerFrame * configuration.channelCount)
        var totalFrames = 0
        var energy = 0.0
        for packet in packets {
            let frames = try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
            // Never more than one packet's worth per channel.
            #expect(frames <= configuration.samplesPerFrame)
            totalFrames += frames
            for index in 0..<(frames * configuration.channelCount) {
                energy += Double(output[index] * output[index])
            }
        }

        // Every packet decodes to a full frame; the multistream decoder has no
        // priming delay to skip the way the Core Audio one does, so the total is
        // exactly packets times samplesPerFrame.
        #expect(totalFrames == packets.count * configuration.samplesPerFrame)
        // The sine went into all six channels, so silence would mean the decode
        // produced nothing and the frame count above measured an empty buffer.
        let rms = (energy / Double(totalFrames * configuration.channelCount)).squareRoot()
        #expect(rms > 0.05)
    }

    @Test func sevenOneDecodesToTheRightFrameCount() throws {
        let configuration = Self.config71()
        let packets = try encodeMultistreamPackets(frameCount: 4800, configuration: configuration)

        let decoder = try MultistreamOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: configuration.samplesPerFrame * configuration.channelCount)
        var totalFrames = 0
        for packet in packets {
            totalFrames += try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
        }
        #expect(totalFrames == packets.count * configuration.samplesPerFrame)
    }

    @Test func aPacketDurationOtherThan240IsHonoured() throws {
        // 20 ms packets. The decode has to size itself from samplesPerFrame, not
        // assume 240, or it would clip each packet to a quarter of its length.
        let configuration = Self.config51(samplesPerFrame: 960)
        let packets = try encodeMultistreamPackets(frameCount: 9600, configuration: configuration)
        let decoder = try MultistreamOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: configuration.samplesPerFrame * configuration.channelCount)
        for packet in packets {
            let frames = try packet.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
            #expect(frames == configuration.samplesPerFrame)
        }
    }

    @Test func anEmptyPacketDecodesToNothingRatherThanThrowing() throws {
        let decoder = try MultistreamOpusDecoder(configuration: Self.config51())
        var output = [Float](repeating: 0, count: 240 * 6)
        let frames = try output.withUnsafeMutableBufferPointer { destination in
            try decoder.decode(UnsafeRawBufferPointer(start: nil, count: 0), into: destination)
        }
        #expect(frames == 0)
    }

    @Test func anOutputBufferTooSmallForThePacketIsRejectedNotOverrun() throws {
        // The renderer's scratch is always at least samplesPerFrame * channels,
        // so this never happens in practice. It matters because the contract is
        // that the decoder must never write past the buffer: libopus refuses a
        // buffer that could not hold the packet rather than writing a partial
        // frame, and that refusal reaches the caller as a rejected packet, one
        // gap, not a memory stomp.
        let configuration = Self.config51()
        let packets = try encodeMultistreamPackets(frameCount: 480, configuration: configuration)
        let decoder = try MultistreamOpusDecoder(configuration: configuration)
        var output = [Float](repeating: 0, count: 120 * configuration.channelCount)
        #expect(throws: OpusDecoderError.self) {
            _ = try packets[0].withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
        }
    }

    @Test func aGarbagePacketIsRejectedRatherThanCrashing() throws {
        // A packet libopus cannot parse is one gap, thrown as packetRejected, not
        // a dead decoder. The renderer's play path catches this and moves on.
        let decoder = try MultistreamOpusDecoder(configuration: Self.config51())
        var output = [Float](repeating: 0, count: 240 * 6)
        let garbage: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        #expect(throws: OpusDecoderError.self) {
            _ = try garbage.withUnsafeBytes { bytes in
                try output.withUnsafeMutableBufferPointer { destination in
                    try decoder.decode(bytes, into: destination)
                }
            }
        }
    }

    @Test func anInconsistentLayoutIsRefusedAtConstruction() {
        // Mapping shorter than the channel count would make libopus read past the
        // array. It has to fail loudly at construction, not corrupt memory later.
        let broken = OpusStreamConfiguration(sampleRate: 48_000,
                                             channelCount: 6,
                                             streams: 4,
                                             coupledStreams: 2,
                                             samplesPerFrame: 240,
                                             mapping: [0, 1, 2])
        #expect(throws: OpusDecoderError.self) {
            _ = try MultistreamOpusDecoder(configuration: broken)
        }
    }

    @Test func aZeroLengthPacketConfigurationIsRefused() {
        #expect(throws: OpusDecoderError.self) {
            _ = try MultistreamOpusDecoder(configuration: Self.config51(samplesPerFrame: 0))
        }
    }
}

// MARK: - Making real Opus multistream packets

private struct MultistreamEncodingFailed: Error {
    var status: Int32
}

/// Encodes a sine into raw Opus multistream packets with the vendored libopus
/// encoder. Same shape the C core hands the decoder: one packet per frame, TOC
/// byte and all. Needs no output device and no host.
private func encodeMultistreamPackets(frameCount: Int,
                                      configuration: OpusStreamConfiguration) throws -> [[UInt8]] {
    var error: Int32 = 0
    let encoder: OpaquePointer? = configuration.mapping.withUnsafeBufferPointer { mapping in
        opus_multistream_encoder_create(
            Int32(configuration.sampleRate),
            Int32(configuration.channelCount),
            Int32(configuration.streams),
            Int32(configuration.coupledStreams),
            mapping.baseAddress!,
            OPUS_APPLICATION_AUDIO,
            &error)
    }
    guard error == OPUS_OK, let encoder else { throw MultistreamEncodingFailed(status: error) }
    defer { opus_multistream_encoder_destroy(encoder) }

    let channels = configuration.channelCount
    let samplesPerFrame = configuration.samplesPerFrame

    // A 440 Hz sine at half amplitude in every channel, loud enough that a
    // silent decode is obvious.
    var pcm = [Float](repeating: 0, count: frameCount * channels)
    for frame in 0..<frameCount {
        let value = Float(sin(2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0)) * 0.5
        for channel in 0..<channels {
            pcm[frame * channels + channel] = value
        }
    }

    var packets: [[UInt8]] = []
    var scratch = [UInt8](repeating: 0, count: 4096)
    let wholeFrames = frameCount / samplesPerFrame
    for index in 0..<wholeFrames {
        let start = index * samplesPerFrame * channels
        let written = pcm.withUnsafeBufferPointer { source -> Int32 in
            scratch.withUnsafeMutableBufferPointer { destination in
                opus_multistream_encode_float(
                    encoder,
                    source.baseAddress!.advanced(by: start),
                    Int32(samplesPerFrame),
                    destination.baseAddress!,
                    Int32(destination.count))
            }
        }
        guard written > 0 else { throw MultistreamEncodingFailed(status: written) }
        packets.append(Array(scratch[0..<Int(written)]))
    }
    guard !packets.isEmpty else { throw MultistreamEncodingFailed(status: -1) }
    return packets
}
