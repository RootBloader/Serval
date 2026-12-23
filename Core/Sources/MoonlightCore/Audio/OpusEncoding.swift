/// Interleaved float samples in, one Opus packet out.
///
/// The mirror of ``OpusDecoding``, and a protocol for the same reason: the
/// capture path can be tested without a codec, and a test encoder that records
/// what it was handed is worth more than one that really encodes.
///
/// ### Threading
///
/// An implementation is built on the capture setup path and then used from one
/// thread only, the encode thread that drains the microphone ring. It must not
/// block, allocate, or take a lock the capture callback also takes. Every buffer
/// it needs is allocated in ``init(configuration:)``.
public protocol OpusEncoding: AnyObject, Sendable {
    /// Builds an encoder for exactly the stream the mic path will send.
    /// Throwing is how an encoder says it cannot handle this configuration.
    init(configuration: OpusEncoderConfiguration) throws

    /// Encodes one frame of interleaved 32-bit float samples into one packet.
    ///
    /// `frames` holds exactly `samplesPerFrame * channelCount` values; libopus
    /// rejects a partial frame rather than padding it, so the caller buffers up
    /// to a whole frame before calling. `packet` is the caller's memory and
    /// must be at least ``OpusEncoderConfiguration/maximumPacketBytes`` long.
    ///
    /// Returns the number of bytes written. Zero means the encoder chose to
    /// send nothing for this frame, which is not an error.
    func encode(_ frames: UnsafeBufferPointer<Float>,
                into packet: UnsafeMutableRawBufferPointer) throws -> Int

    /// Changes the target bitrate on an encoder that is already running.
    ///
    /// This exists for the Xbox 360 effect, which drops the rate to a period
    /// -accurate 8 kbps while it is on. libopus applies the change from the
    /// next frame; nothing is reallocated and no packet is lost.
    func setBitrate(_ bitsPerSecond: Int)
}

/// What one Opus encoder should produce.
///
/// Deliberately not ``OpusStreamConfiguration``: that type carries the
/// multistream fields a surround *decoder* needs (stream counts, coupling, a
/// speaker mapping), and every one of them is meaningless for a single mono
/// microphone. Sharing it would mean four fields that must always be set to the
/// same values and can never be read.
public struct OpusEncoderConfiguration: Sendable, Hashable {
    public var sampleRate: Int
    public var channelCount: Int
    /// Samples per channel in one packet. 960 is 20 ms at 48 kHz.
    public var samplesPerFrame: Int
    /// Target bitrate. libopus treats this as an average, not a ceiling.
    public var bitrate: Int
    /// What the encoder should assume about loss when deciding how much
    /// forward error correction to spend. Only read when `inbandFEC` is on.
    public var expectedPacketLossPercent: Int
    /// Whether to carry a low-bitrate copy of the previous frame in each
    /// packet, so one lost packet is recoverable from the next.
    public var inbandFEC: Bool

    /// The largest packet libopus will emit for a single frame. From the
    /// library's own documentation; the encode buffer is sized from this rather
    /// than from the bitrate, because a rate is an average and a frame is not.
    public static let maximumPacketBytes = 1275

    /// What the microphone sends: one mono channel at 48 kHz in 20 ms frames.
    ///
    /// 20 ms rather than the 5 ms the *incoming* game audio uses. That path is
    /// pinned to 5 ms because `CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION` is
    /// deliberately off and the host is held to it; this direction negotiates
    /// separately and voice does not need the same latency floor. 20 ms is a
    /// quarter of the packet rate for the same audio, which matters more here
    /// because every packet carries its own IP and RTP headers.
    public static let microphone = OpusEncoderConfiguration(
        sampleRate: 48_000,
        channelCount: 1,
        samplesPerFrame: 960,
        bitrate: 24_000,
        expectedPacketLossPercent: 10,
        inbandFEC: true)

    public init(sampleRate: Int,
                channelCount: Int,
                samplesPerFrame: Int,
                bitrate: Int,
                expectedPacketLossPercent: Int,
                inbandFEC: Bool) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.samplesPerFrame = samplesPerFrame
        self.bitrate = bitrate
        self.expectedPacketLossPercent = expectedPacketLossPercent
        self.inbandFEC = inbandFEC
    }
}

/// What can go wrong building or running an encoder.
public enum OpusEncoderError: Error, Hashable {
    /// The configuration is one this encoder has no way to produce. The string
    /// says which part was the problem.
    case unsupportedConfiguration(String)
    /// libopus refused to build the encoder. The value is its error code.
    case encoderUnavailable(status: Int32)
    /// A frame failed to encode. The stream survives this; one frame does not.
    case frameRejected(status: Int32)
}
