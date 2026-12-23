import COpus
import Synchronization

/// Opus encoding through libopus, for the microphone travelling client to host.
///
/// Core Audio can encode Opus too, through the mirror of the `AudioConverter`
/// trick ``CoreAudioOpusDecoder`` uses. libopus is used instead for one reason:
/// the converter exposes no way to set a bitrate, ask for inband forward error
/// correction, or tell the codec it is carrying speech rather than music. All
/// three matter for a voice stream crossing a network, and the encoder is
/// already compiled into the binary for the surround decoder's sake, so it
/// costs nothing to call.
///
/// ### Threading
///
/// Built on the capture setup path, then called from one thread only: the
/// encode thread that drains the microphone ring. `OpusEncoder` is not
/// thread-safe and nothing here makes it concurrent. Like the decoders, this
/// relies on the `VAR_ARRAYS` build of libopus, so the codec's scratch is a
/// stack array on the calling thread rather than a shared pseudo-stack.
///
/// ``setBitrate(_:)`` is the one exception and is safe from any thread: it
/// takes a mutex the encode thread also takes, but only for the length of a
/// single `opus_encoder_ctl` call, and the effect toggle behind it fires on a
/// menu click rather than per frame.
public final class LibOpusEncoder: OpusEncoding, @unchecked Sendable {
    // @unchecked because OpusEncoder is an opaque C pointer with no Sendable
    // conformance. See the threading note: one thread encodes, and the only
    // cross-thread entry point takes the mutex below.

    private let encoder: OpaquePointer
    private let channelCount: Int
    private let samplesPerFrame: Int
    /// Held only across `opus_encoder_ctl` and `opus_encode_float`. It exists
    /// so a bitrate change from the main thread cannot land in the middle of an
    /// encode, not to make the encoder generally concurrent.
    private let gate = Mutex(())

    public init(configuration: OpusEncoderConfiguration) throws {
        guard configuration.sampleRate > 0, configuration.samplesPerFrame > 0 else {
            throw OpusEncoderError.unsupportedConfiguration(
                "The stream reports \(configuration.sampleRate) Hz and \(configuration.samplesPerFrame) samples per frame.")
        }
        // libopus encodes 1 or 2 channels; anything wider is the multistream
        // encoder's job and the microphone is neither.
        guard configuration.channelCount == 1 || configuration.channelCount == 2 else {
            throw OpusEncoderError.unsupportedConfiguration(
                "libopus encodes mono or stereo; this one has \(configuration.channelCount) channels.")
        }
        // Opus frames are 2.5, 5, 10, 20, 40 or 60 ms. A frame count that is not
        // one of those is rejected by opus_encode_float at run time with a bare
        // error code, so it is caught here where the message can say why.
        let permitted = [2.5, 5, 10, 20, 40, 60].map {
            Int(($0 * Double(configuration.sampleRate) / 1000).rounded())
        }
        guard permitted.contains(configuration.samplesPerFrame) else {
            throw OpusEncoderError.unsupportedConfiguration("""
                \(configuration.samplesPerFrame) samples is not an Opus frame at \
                \(configuration.sampleRate) Hz; valid counts are \(permitted.map(String.init).joined(separator: ", ")).
                """)
        }

        var error: Int32 = 0
        // OPUS_APPLICATION_VOIP rather than AUDIO: it biases the codec toward
        // intelligible speech at low rates, which is the whole job here.
        let encoder = opus_encoder_create(Int32(configuration.sampleRate),
                                          Int32(configuration.channelCount),
                                          OPUS_APPLICATION_VOIP,
                                          &error)
        guard error == OPUS_OK, let encoder else {
            throw OpusEncoderError.encoderUnavailable(status: error)
        }

        // Configuration failures are not fatal. Every one of these has a usable
        // libopus default, so an encoder that ignored a request still encodes;
        // refusing to start the microphone over a rejected hint would be worse
        // than sending slightly different audio.
        _ = copus_encoder_set_bitrate(encoder, Int32(configuration.bitrate))
        _ = copus_encoder_set_signal(encoder, OPUS_SIGNAL_VOICE)
        // 10 costs microseconds per 20 ms frame on Apple silicon and is not
        // near the capture callback, so there is no reason to spend less.
        _ = copus_encoder_set_complexity(encoder, 10)
        if configuration.inbandFEC {
            _ = copus_encoder_set_inband_fec(encoder, 1)
            _ = copus_encoder_set_packet_loss_perc(
                encoder, Int32(configuration.expectedPacketLossPercent))
        }

        self.encoder = encoder
        self.channelCount = configuration.channelCount
        self.samplesPerFrame = configuration.samplesPerFrame
    }

    deinit {
        opus_encoder_destroy(encoder)
    }

    /// Encodes one frame. Runs on the encode thread: no allocation, and the
    /// only lock is the one a bitrate change contends for.
    public func encode(_ frames: UnsafeBufferPointer<Float>,
                       into packet: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let input = frames.baseAddress,
              let output = packet.baseAddress else { return 0 }
        // A short buffer would make libopus read past the caller's memory, so
        // it is a refusal rather than a truncated encode.
        guard frames.count >= samplesPerFrame * channelCount else {
            throw OpusEncoderError.unsupportedConfiguration("""
                Encode wants \(samplesPerFrame * channelCount) samples, got \(frames.count).
                """)
        }

        let written = gate.withLock { _ in
            opus_encode_float(encoder,
                              input,
                              Int32(samplesPerFrame),
                              output.assumingMemoryBound(to: UInt8.self),
                              Int32(packet.count))
        }

        // 1 byte is Opus's "this frame is silence, send nothing" DTX packet.
        // Treated as nothing to send rather than as a packet, so the wire stays
        // quiet during a pause instead of carrying a frame per 20 ms.
        guard written > 1 else {
            guard written >= 0 else { throw OpusEncoderError.frameRejected(status: written) }
            return 0
        }
        return Int(written)
    }

    public func setBitrate(_ bitsPerSecond: Int) {
        gate.withLock { _ in
            _ = copus_encoder_set_bitrate(encoder, Int32(bitsPerSecond))
        }
    }
}
