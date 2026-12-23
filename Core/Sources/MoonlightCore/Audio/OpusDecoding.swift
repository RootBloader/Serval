/// One Opus packet in, interleaved float samples out.
///
/// The protocol exists so the decoder can be replaced without touching the
/// renderer. Two replacements are already foreseeable: surround needs Opus
/// multistream, which Core Audio does not decode, and a test needs a decoder
/// that does not depend on a system framework at all.
///
/// ### Threading
///
/// An implementation is constructed on the connection's setup path and then
/// used only from the C core's audio thread, one call per packet. It must not
/// block, allocate, or take a lock: see ``AudioEngineRenderer`` for why. Any
/// buffer the decoder needs is allocated in ``init(configuration:)``.
public protocol OpusDecoding: AnyObject, Sendable {
    /// Builds a decoder for exactly the stream the host negotiated. Throwing is
    /// how a decoder says it cannot handle this configuration; the renderer
    /// turns that into a refused setup rather than into silence.
    init(configuration: OpusStreamConfiguration) throws

    /// Decodes one packet into interleaved 32-bit float samples.
    ///
    /// Returns the number of *frames* written, meaning samples per channel, so
    /// the number of `Float` values written is the return value times the
    /// stream's channel count. It can be smaller than the configuration's
    /// `samplesPerFrame`: a decoder skips its own priming delay at the start of
    /// a stream, and a packet may legitimately carry less.
    ///
    /// `packet` is the caller's memory and is valid only for the duration of
    /// the call. `output` is at least `samplesPerFrame * channelCount` long and
    /// must not be written past.
    func decode(_ packet: UnsafeRawBufferPointer, into output: UnsafeMutableBufferPointer<Float>) throws -> Int
}

/// What can go wrong building or running a decoder.
public enum OpusDecoderError: Error, Hashable {
    /// The host negotiated a stream this decoder has no way to handle. The
    /// string says which part of the configuration was the problem.
    case unsupportedConfiguration(String)
    /// Core Audio refused to build the converter. The value is the `OSStatus`,
    /// which for the audio APIs is usually a four-character code.
    case converterUnavailable(status: Int32)
    /// A packet failed to decode. The stream survives this; one packet does not.
    case packetRejected(status: Int32)
}
