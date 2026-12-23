import COpus

/// Opus decoding through libopus's multistream decoder, for the surround layouts
/// Core Audio cannot handle.
///
/// A 5.1 or 7.1 stream from the host is not one Opus stream of six or eight
/// channels. It is several Opus streams, some of them stereo-coupled, plus a
/// mapping table that says which decoded channel goes to which speaker. Only
/// `opus_multistream_decode` knows how to take them apart, which is why the
/// stereo path can stay on ``CoreAudioOpusDecoder`` and this exists beside it.
///
/// ### Threading
///
/// Same contract as ``CoreAudioOpusDecoder``: built on the connection's setup
/// path, then called only from the C core's audio thread, one packet at a time.
/// `OpusMSDecoder` is not thread-safe, and nothing here makes it concurrent. The
/// decoder is configured with the `VAR_ARRAYS` build of libopus, so its internal
/// scratch is a C99 variable-length array on the calling thread's stack rather
/// than a shared pseudo-stack, which is what keeps a lock off the play path.
public final class MultistreamOpusDecoder: OpusDecoding, @unchecked Sendable {
    // @unchecked because OpusMSDecoder is an opaque C pointer with no Sendable
    // conformance. Built on the setup path and then used from one thread only,
    // the core's audio thread, one packet at a time. See the threading note.

    private let decoder: OpaquePointer
    private let channelCount: Int
    private let maximumFrames: Int

    public init(configuration: OpusStreamConfiguration) throws {
        guard configuration.sampleRate > 0, configuration.samplesPerFrame > 0 else {
            throw OpusDecoderError.unsupportedConfiguration(
                "The stream reports \(configuration.sampleRate) Hz and \(configuration.samplesPerFrame) samples per packet.")
        }
        guard configuration.channelCount > 0,
              configuration.channelCount <= 8 else {
            throw OpusDecoderError.unsupportedConfiguration(
                "libopus multistream handles 1 to 8 channels; this one has \(configuration.channelCount).")
        }
        // opus_multistream_decoder_create wants channels = streams + coupled and
        // a mapping of exactly channelCount bytes. A short mapping would read
        // past the array it hands to libopus, so it is a refusal, not a guess.
        guard configuration.streams >= 1,
              configuration.coupledStreams >= 0,
              configuration.streams + configuration.coupledStreams <= 255,
              configuration.mapping.count >= configuration.channelCount else {
            throw OpusDecoderError.unsupportedConfiguration("""
                Inconsistent multistream layout: \(configuration.channelCount) channels, \
                \(configuration.streams) streams, \(configuration.coupledStreams) coupled, \
                \(configuration.mapping.count) mapping entries.
                """)
        }

        var error: Int32 = 0
        let decoder: OpaquePointer? = configuration.mapping.withUnsafeBufferPointer { mapping in
            opus_multistream_decoder_create(
                Int32(configuration.sampleRate),
                Int32(configuration.channelCount),
                Int32(configuration.streams),
                Int32(configuration.coupledStreams),
                // Non-nil: the guard above requires at least channelCount >= 1
                // mapping entries, so the buffer is never empty.
                mapping.baseAddress!,
                &error)
        }
        guard error == OPUS_OK, let decoder else {
            throw OpusDecoderError.converterUnavailable(status: error)
        }

        self.decoder = decoder
        self.channelCount = configuration.channelCount
        self.maximumFrames = configuration.samplesPerFrame
    }

    deinit {
        opus_multistream_decoder_destroy(decoder)
    }

    /// Decodes one packet into interleaved float. Runs on the core's audio
    /// thread: no locks, no allocation, everything on the stack or built in
    /// `init`.
    public func decode(_ packet: UnsafeRawBufferPointer,
                       into output: UnsafeMutableBufferPointer<Float>) throws -> Int {
        guard let packetBase = packet.baseAddress, !packet.isEmpty,
              let outputBase = output.baseAddress else { return 0 }

        // frame_size is a per-channel capacity, not a request: libopus decodes
        // whatever the packet actually holds and refuses if that would overrun
        // the buffer, so it must be the real room in `output`.
        let frameCapacity = min(maximumFrames, output.count / channelCount)
        guard frameCapacity > 0 else { return 0 }

        let decoded = opus_multistream_decode_float(
            decoder,
            packetBase.assumingMemoryBound(to: UInt8.self),
            Int32(packet.count),
            outputBase,
            Int32(frameCapacity),
            0)

        // A negative return is an error code; one bad packet is a gap, not a
        // dead stream, so the caller catches this and moves on.
        guard decoded >= 0 else {
            throw OpusDecoderError.packetRejected(status: decoded)
        }
        return Int(decoded)
    }
}
