import CMoonlight
import Foundation

// MARK: - Video

/// One buffer out of a frame's buffer chain.
///
/// An IDR frame arrives as its parameter sets followed by picture data: SPS,
/// PPS, and for HEVC a VPS, then one or more ``VideoBufferType/picture``
/// buffers. A P-frame is picture data alone. Every buffer is Annex B
/// elementary stream, start codes included, and the buffers of one frame are
/// contiguous in the order given.
///
/// `bytes` points into memory the C core owns. **It is valid only until
/// ``VideoRenderer/submit(units:timing:)``
/// returns.** A renderer that needs the data afterwards copies it, or hands it
/// to an API that copies it synchronously. Keeping the pointer is a
/// use-after-free that will not reproduce reliably.
public struct VideoBuffer: @unchecked Sendable {
    public var type: VideoBufferType
    public var bytes: UnsafeRawBufferPointer

    public init(type: VideoBufferType, bytes: UnsafeRawBufferPointer) {
        self.type = type
        self.bytes = bytes
    }
}

// `UnsafeRawBufferPointer` is not `Sendable`, and this type is not really
// sendable either: the buffer belongs to the core's thread for the duration of
// one call. The conformance exists because `VideoRenderer` is `Sendable` and
// its parameters must be expressible across that boundary. It is a statement
// about the protocol's shape, not a licence to move a `VideoBuffer` anywhere.

/// What a buffer holds, from the `BUFFER_TYPE_*` constants. Only H.264 and
/// HEVC split codec configuration out; for anything else every buffer is
/// ``picture``.
public enum VideoBufferType: String, Codable, Sendable, Hashable {
    case picture
    case sps
    case pps
    case vps

    init(rawValue: Int32) {
        switch rawValue {
        case BUFFER_TYPE_SPS: self = .sps
        case BUFFER_TYPE_PPS: self = .pps
        case BUFFER_TYPE_VPS: self = .vps
        default: self = .picture
        }
    }
}

/// What the core knows about one frame besides its bytes.
///
/// Every field here is measured by the core or reported by the host, and all of
/// it used to be thrown away at the bridge. Between them they split the delay
/// between a game drawing something and this Mac showing it into host, network
/// and client, which is the first question anyone asks about a stream that
/// feels slow.
public struct VideoFrameTiming: Codable, Sendable, Hashable {
    public var frameNumber: Int
    /// When the core finished receiving the frame, on its own clock. Compare
    /// against `LiGetMicroseconds()` and nothing else: it comes from
    /// `CLOCK_UPTIME_RAW` minus an epoch taken at library init, so subtracting
    /// a `DispatchTime` from it yields the machine's uptime, not a latency.
    public var receiveTimeUs: UInt64
    /// When the core handed it on. `enqueueTimeUs - receiveTimeUs` is how long
    /// the frame took to arrive over the network.
    public var enqueueTimeUs: UInt64
    /// The host's capture timestamp.
    public var presentationTimeUs: UInt64
    /// The same instant in the RTP clock's 90 kHz units, which is exact where
    /// the microsecond value has already been rounded.
    public var rtpTimestamp: UInt32
    /// How long the host spent capturing and encoding this frame, in
    /// milliseconds. Sunshine reports it per frame. A healthy host with a
    /// hardware encoder sits at 3 to 8 ms; 15 to 30 means the problem is on
    /// that side and no amount of client work will fix it.
    public var hostProcessingMilliseconds: Double
    /// Whether the host signalled this frame as HDR. Straight off the
    /// `DECODE_UNIT`: the core does not parse it from the bitstream, so a
    /// client with its own parser would prefer that, but Serval trusts the
    /// host. A renderer pairs it with the negotiated bit depth to decide
    /// whether to tag the buffer PQ.
    public var hdrActive: Bool
    /// The frame's colour space as a `COLORSPACE_*` code, off the `DECODE_UNIT`.
    /// Distinguishes the SDR shapes; HDR-ness comes from ``hdrActive``.
    public var colorSpaceCode: UInt8

    public init(frameNumber: Int, receiveTimeUs: UInt64, enqueueTimeUs: UInt64,
                presentationTimeUs: UInt64, rtpTimestamp: UInt32,
                hostProcessingMilliseconds: Double,
                hdrActive: Bool = false, colorSpaceCode: UInt8 = 0) {
        self.frameNumber = frameNumber
        self.receiveTimeUs = receiveTimeUs
        self.enqueueTimeUs = enqueueTimeUs
        self.presentationTimeUs = presentationTimeUs
        self.rtpTimestamp = rtpTimestamp
        self.hostProcessingMilliseconds = hostProcessingMilliseconds
        self.hdrActive = hdrActive
        self.colorSpaceCode = colorSpaceCode
    }

    /// How long the frame spent reaching us.
    public var receptionMilliseconds: Double {
        Double(enqueueTimeUs &- receiveTimeUs) / 1000
    }
}

/// The decoder a ``StreamSession`` feeds.
///
/// ### Threading
///
/// Every method here is called synchronously on a thread the C core owns, and
/// `submit` is called once per frame for as long as the stream runs. There is
/// no actor between the core and this protocol and there must never be one:
/// hopping to an actor to hand over a frame adds a scheduling delay to every
/// frame, and the buffers would be freed before the hop completed. That is why
/// the protocol is `AnyObject, Sendable` with synchronous methods rather than
/// an actor, and why nothing on this path is `async`.
///
/// An implementation therefore has to be thread-safe on its own terms, must
/// not block (a blocked `submit` stalls the core's decoder queue and the frame
/// after it), and must not allocate unboundedly.
///
/// `setup` runs during connection establishment, before `start`. `stop` and
/// `cleanup` run during teardown: frames may still arrive between `stop` and
/// `cleanup` and can be discarded.
public protocol VideoRenderer: AnyObject, Sendable {
    /// Configure for the format the host and client negotiated. `format` is a
    /// single ``VideoFormat`` bit, not a set. Return false to fail the
    /// connection.
    func setup(format: VideoFormat, width: Int, height: Int, refreshRate: Int) -> Bool
    /// Frames start arriving after this returns.
    func start()
    /// The stream is ending. Frames submitted after this may be discarded.
    func stop()
    /// Tear down. No more frames will arrive.
    func cleanup()
    /// Hand over one frame. Called on the core's thread, synchronously; see
    /// the note above before doing anything expensive here.
    ///
    /// `units` and the memory they point at are valid only until this returns.
    ///
    /// Return false to ask the host for a new IDR frame (`DR_NEED_IDR`),
    /// which is the right answer whenever the decoder's reference state is
    /// broken and a P-frame cannot help it.
    func submit(units: [VideoBuffer], timing: VideoFrameTiming) -> Bool

    /// The host announced over the control stream (`setHdrMode`, opcode
    /// `0x010e`) that its HDR mode changed. That callback fires at the one
    /// instant the host's HDR mastering metadata is race-free to read, so a
    /// renderer that consumes it should refresh its metadata at the next
    /// frame rather than guessing from the video signal. Default no-op for
    /// renderers that carry no HDR metadata.
    func hdrModeDidChange()
}

public extension VideoRenderer {
    func hdrModeDidChange() {}
}

// MARK: - Audio

/// The Opus multistream parameters the host negotiated, from
/// `OPUS_MULTISTREAM_CONFIGURATION`. These are the arguments an Opus
/// multistream decoder is created with; passing anything else produces noise.
public struct OpusStreamConfiguration: Sendable, Hashable {
    public var sampleRate: Int
    public var channelCount: Int
    public var streams: Int
    public var coupledStreams: Int
    /// Samples per channel in one packet. Usually 240 (5 ms at 48 kHz), but
    /// not always, so buffer sizing reads this rather than assuming.
    public var samplesPerFrame: Int
    /// Channel mapping, `channelCount` entries, indexed in the order the
    /// header documents: front L, front R, centre, LFE, back L, back R, side
    /// L, side R. Reorder the values to match the output device's channel
    /// order if it differs.
    public var mapping: [UInt8]

    public init(sampleRate: Int,
                channelCount: Int,
                streams: Int,
                coupledStreams: Int,
                samplesPerFrame: Int,
                mapping: [UInt8]) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.streams = streams
        self.coupledStreams = coupledStreams
        self.samplesPerFrame = samplesPerFrame
        self.mapping = mapping
    }

    init(_ configuration: OPUS_MULTISTREAM_CONFIGURATION) {
        let channelCount = Int(configuration.channelCount)
        self.sampleRate = Int(configuration.sampleRate)
        self.channelCount = channelCount
        self.streams = Int(configuration.streams)
        self.coupledStreams = Int(configuration.coupledStreams)
        self.samplesPerFrame = Int(configuration.samplesPerFrame)
        // The C array is always eight wide; only the first channelCount
        // entries mean anything.
        let allChannels = withUnsafeBytes(of: configuration.mapping) { Array($0) }
        self.mapping = Array(allChannels.prefix(max(channelCount, 0)))
    }
}

/// The audio output a ``StreamSession`` feeds.
///
/// ### Threading
///
/// The same rule as ``VideoRenderer``: `play` is called synchronously on the
/// core's audio thread, roughly every 5 ms, with no actor in between and no
/// `await` available. An actor hop here would add scheduling jitter to a
/// path whose whole job is to stay ahead of the output device, and the sample
/// buffer would be gone by the time it landed. Decode into a lock-free ring
/// buffer or an audio queue and return.
public protocol AudioRenderer: AnyObject, Sendable {
    /// Configure for the layout the host negotiated, which may be narrower
    /// than the one that was asked for. Return false to fail the connection.
    func setup(configuration: AudioConfiguration, opus: OpusStreamConfiguration) -> Bool
    /// Samples start arriving after this returns.
    func start()
    /// The stream is ending. Samples submitted after this may be discarded.
    func stop()
    /// Tear down. No more samples will arrive.
    func cleanup()
    /// One Opus packet, still encoded. Valid only until this returns.
    func play(sample: UnsafeRawBufferPointer)
    /// A packet was lost.
    ///
    /// The core signals this by calling its audio callback with a NULL buffer,
    /// which is how libopus is told to run packet-loss concealment. Ignoring it
    /// is not free: the renderer either conceals the gap or at minimum keeps
    /// its own timing honest about the packet that never arrived. Called on the
    /// same thread and under the same rules as ``play(sample:)``.
    func concealLostPacket()
}

public extension AudioRenderer {
    /// Renderers that cannot conceal are not required to pretend.
    func concealLostPacket() {}
}
