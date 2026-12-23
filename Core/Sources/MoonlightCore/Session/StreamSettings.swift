import CMoonlight
import Foundation

// MARK: - Video formats

/// Codecs and profiles, as the `VIDEO_FORMAT_*` bit masks in `Limelight.h`.
///
/// Used two ways: as a set in ``StreamSettings/supportedVideoFormats``, where
/// it says what this client is willing to decode, and as a single bit in
/// ``VideoRenderer/setup(format:width:height:refreshRate:)``, where it is the
/// one format the host and client agreed on.
public struct VideoFormat: OptionSet, Sendable, Hashable {
    public let rawValue: Int32

    public init(rawValue: Int32) {
        self.rawValue = rawValue
    }

    public static let h264 = VideoFormat(rawValue: VIDEO_FORMAT_H264)
    public static let h264High8_444 = VideoFormat(rawValue: VIDEO_FORMAT_H264_HIGH8_444)
    public static let h265 = VideoFormat(rawValue: VIDEO_FORMAT_H265)
    public static let h265Main10 = VideoFormat(rawValue: VIDEO_FORMAT_H265_MAIN10)
    public static let h265Rext8_444 = VideoFormat(rawValue: VIDEO_FORMAT_H265_REXT8_444)
    public static let h265Rext10_444 = VideoFormat(rawValue: VIDEO_FORMAT_H265_REXT10_444)
    public static let av1Main8 = VideoFormat(rawValue: VIDEO_FORMAT_AV1_MAIN8)
    public static let av1Main10 = VideoFormat(rawValue: VIDEO_FORMAT_AV1_MAIN10)
    public static let av1High8_444 = VideoFormat(rawValue: VIDEO_FORMAT_AV1_HIGH8_444)
    public static let av1High10_444 = VideoFormat(rawValue: VIDEO_FORMAT_AV1_HIGH10_444)

    /// Every H.264 profile. Codec-family masks let a renderer answer "can I
    /// decode this?" without listing profiles it does not care about.
    public static let anyH264 = VideoFormat(rawValue: VIDEO_FORMAT_MASK_H264)
    /// Every HEVC profile.
    public static let anyH265 = VideoFormat(rawValue: VIDEO_FORMAT_MASK_H265)
    /// Every AV1 profile.
    public static let anyAV1 = VideoFormat(rawValue: VIDEO_FORMAT_MASK_AV1)
    /// The 10-bit profiles, which are the ones that can carry HDR.
    public static let any10Bit = VideoFormat(rawValue: VIDEO_FORMAT_MASK_10BIT)
    /// The 4:4:4 profiles, across every codec family. A per-host opt-in offers
    /// these and only these; with the opt-in off they are stripped, so 4:4:4 is
    /// never negotiated by accident.
    public static let anyYUV444 = VideoFormat(rawValue: VIDEO_FORMAT_MASK_YUV444)

    /// Codec, bit depth and chroma sampling of the single format the core
    /// negotiated, for the diagnostics record.
    ///
    /// What the stream got, not what the client asked for. A session that
    /// requested AV1 and ran HEVC, which is what a Mac with no AV1 decoder
    /// correctly does, would otherwise read identically to one that got AV1 in
    /// every client-side record.
    public var name: String {
        let codec = if !isDisjoint(with: .anyH264) { "h264" }
                    else if !isDisjoint(with: .anyH265) { "hevc" }
                    else if !isDisjoint(with: .anyAV1) { "av1" }
                    else { "unknown" }
        return "\(codec) \(isDisjoint(with: .any10Bit) ? 8 : 10)-bit "
             + (isDisjoint(with: .anyYUV444) ? "4:2:0" : "4:4:4")
    }

    /// The formats a host advertises in its serverinfo `ServerCodecModeSupport`.
    ///
    /// The two numbering schemes are unrelated: `SCM_HEVC_REXT8_444` is
    /// `0x00080000` while the format bit for the same profile is `0x0400`, so
    /// this is a translation table rather than a mask. Bits the host sets that
    /// have no format equivalent are dropped.
    ///
    /// The result is what the *host* can encode, not what this client can
    /// decode. Callers intersect it with their decoder's formats before
    /// putting it in ``StreamSettings/supportedVideoFormats``.
    ///
    /// A host that reports 0 advertises nothing and yields an empty set. Every
    /// GameStream host can encode H.264 regardless of what it advertises, so
    /// a caller that needs a floor inserts ``h264`` itself. The C core refuses
    /// to start a connection whose `serverCodecModeSupport` is 0, so an empty
    /// result also means the serverinfo parse produced nothing usable.
    public static func supportedByHost(serverCodecModeSupport: Int) -> VideoFormat {
        let advertised = Int32(truncatingIfNeeded: serverCodecModeSupport)
        var formats: VideoFormat = []
        let table: [(scm: Int32, format: VideoFormat)] = [
            (SCM_H264, .h264),
            (SCM_H264_HIGH8_444, .h264High8_444),
            (SCM_HEVC, .h265),
            (SCM_HEVC_MAIN10, .h265Main10),
            (SCM_HEVC_REXT8_444, .h265Rext8_444),
            (SCM_HEVC_REXT10_444, .h265Rext10_444),
            (SCM_AV1_MAIN8, .av1Main8),
            (SCM_AV1_MAIN10, .av1Main10),
            (SCM_AV1_HIGH8_444, .av1High8_444),
            (SCM_AV1_HIGH10_444, .av1High10_444)
        ]
        for entry in table where advertised & entry.scm != 0 {
            formats.insert(entry.format)
        }
        return formats
    }
}

// MARK: - Audio

/// Channel layout to ask the host for.
///
/// The host may negotiate something narrower; ``AudioRenderer/setup(configuration:opus:)``
/// receives what was actually agreed, which is the value to build the output
/// device around.
/// The `String` raw value is the `UserDefaults` key the app persists the user's
/// choice under; it is unrelated to ``rawConfiguration``, which is the C
/// `MAKE_AUDIO_CONFIGURATION` integer. `CaseIterable` is what the Settings
/// picker iterates.
public enum AudioConfiguration: String, Sendable, Hashable, CaseIterable {
    case stereo
    case surround51
    case surround71

    /// Speaker count, the `channelCount` half of `MAKE_AUDIO_CONFIGURATION`.
    public var channelCount: Int {
        switch self {
        case .stereo: 2
        case .surround51: 6
        case .surround71: 8
        }
    }

    /// Windows channel mask, the `channelMask` half of
    /// `MAKE_AUDIO_CONFIGURATION`. 5.1 is front L/R, centre, LFE, back L/R;
    /// 7.1 adds side L/R, which is why its mask is 0x63F and not 0xFF.
    public var channelMask: Int {
        switch self {
        case .stereo: 0x3
        case .surround51: 0x3F
        case .surround71: 0x63F
        }
    }

    /// The `surroundAudioInfo` value the host expects in the `/launch` query.
    ///
    /// `SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION` in `Limelight.h`. Like
    /// `rikey`, this has to agree with what the C core is told, so it is
    /// derived here rather than recomputed by whoever builds the request.
    public var surroundAudioInfo: Int {
        channelMask << 16 | channelCount
    }

    /// `MAKE_AUDIO_CONFIGURATION(channelCount, channelMask)`. The macro is
    /// function-like, so it is not imported into Swift and is reproduced here.
    /// The trailing `0xCA` is a magic byte the core validates before it will
    /// start a connection.
    var rawConfiguration: Int32 {
        Int32(channelMask << 16 | channelCount << 8 | 0xCA)
    }

    /// Reads back a configuration the host negotiated. Returns nil for a
    /// layout this client has no case for, which the audio renderer should
    /// treat as a reason to refuse setup rather than to guess.
    init?(rawConfiguration: Int32) {
        switch rawConfiguration {
        case AudioConfiguration.stereo.rawConfiguration: self = .stereo
        case AudioConfiguration.surround51.rawConfiguration: self = .surround51
        case AudioConfiguration.surround71.rawConfiguration: self = .surround71
        default: return nil
        }
    }
}

// MARK: - Transport shape

/// Whether to apply the core's remote-streaming tuning.
///
/// `auto` is almost always right: the core looks at the resolved address and
/// picks `local` for RFC 1918 space and `remote` for anything else, then caps
/// the packet size to survive the internet's MTU.
public enum StreamingRemotely: Sendable, Hashable {
    case auto
    case local
    case remote

    var rawValue: Int32 {
        switch self {
        case .auto: STREAM_CFG_AUTO
        case .local: STREAM_CFG_LOCAL
        case .remote: STREAM_CFG_REMOTE
        }
    }
}

/// Which streams may be encrypted when the host supports it.
///
/// Remote input is always encrypted regardless of this value. Video and audio
/// encryption cost CPU on both ends, which is the only reason to send anything
/// other than ``all``.
public struct EncryptionFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let none = EncryptionFlags([])
    public static let audio = EncryptionFlags(rawValue: UInt32(ENCFLG_AUDIO))
    public static let video = EncryptionFlags(rawValue: UInt32(ENCFLG_VIDEO))
    /// `ENCFLG_ALL`, which is every bit set rather than `audio` plus `video`,
    /// so a future core that learns to encrypt something else gets it too.
    public static let all = EncryptionFlags(rawValue: ENCFLG_ALL)
}

// MARK: - Settings

/// What to ask the host for. Maps to `STREAM_CONFIGURATION` field for field.
public struct StreamSettings: Sendable, Hashable {
    public var width: Int
    public var height: Int
    public var fps: Int
    /// Total stream bitrate including forward error correction, so the encoder
    /// runs about 20% below this. Audio is on top of it, roughly 1 Mbps.
    public var bitrateKbps: Int
    /// Video packet payload size. The core rounds this down to a multiple of
    /// 16 because FEC works in 16-byte chunks, and caps it for remote streams.
    public var packetSize: Int
    public var audioConfiguration: AudioConfiguration
    public var supportedVideoFormats: VideoFormat
    /// The client display's refresh rate times 100, so 59.94 Hz is 5994.
    /// Recent GFE uses it to pace frames. 0 means unspecified; there is no
    /// safe guess to make on the client's behalf, since a 120 Hz panel
    /// streaming at 60 fps is a different situation from a 60 Hz one.
    public var clientRefreshRateX100: Int
    public var streamingRemotely: StreamingRemotely
    public var encryptionFlags: EncryptionFlags
    /// Whether this is an HDR request. Decides the colour space the host is
    /// asked to encode in: HDR means Rec.2020, SDR means Rec.709 (or Rec.601
    /// below 720p). It does not by itself put a 10-bit format in
    /// ``supportedVideoFormats``; the caller that sets one sets the other, via
    /// ``VideoFormatNegotiation``.
    public var requestsHDR: Bool
    /// Whether the client waits for its display's v-sync before handing over a
    /// decoded frame. This is client-only and is not written to the C core's
    /// `STREAM_CONFIGURATION`.
    public var vSyncEnabled: Bool

    /// 1080p60 at 20 Mbps over H.264, the shape every host can serve.
    ///
    /// `supportedVideoFormats` deliberately defaults to H.264 alone: it is the
    /// only format guaranteed to work, and widening it is a decision for
    /// whoever knows both what the host advertised
    /// (``VideoFormat/supportedByHost(serverCodecModeSupport:)``) and what the
    /// local decoder can handle.
    public init(width: Int = 1920,
                height: Int = 1080,
                fps: Int = 60,
                bitrateKbps: Int = 20_000,
                packetSize: Int = 1392,
                audioConfiguration: AudioConfiguration = .stereo,
                supportedVideoFormats: VideoFormat = .h264,
                clientRefreshRateX100: Int = 0,
                streamingRemotely: StreamingRemotely = .auto,
                encryptionFlags: EncryptionFlags = .all,
                requestsHDR: Bool = false,
                vSyncEnabled: Bool = false) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.packetSize = packetSize
        self.audioConfiguration = audioConfiguration
        self.supportedVideoFormats = supportedVideoFormats
        self.clientRefreshRateX100 = clientRefreshRateX100
        self.streamingRemotely = streamingRemotely
        self.encryptionFlags = encryptionFlags
        self.requestsHDR = requestsHDR
        self.vSyncEnabled = vSyncEnabled
    }

    /// Rejects the values the C core would either assert on or silently
    /// reinterpret. Everything here is checked before `LiStartConnection`,
    /// because the core's own reaction to a bad value is a log line and a
    /// generic failure code that tells the user nothing.
    func validate() throws {
        func require(_ condition: Bool, _ problem: String) throws {
            if !condition { throw SessionError.invalidSettings(problem) }
        }
        try require(width > 0 && height > 0, "Resolution must be positive, not \(width)x\(height).")
        try require(width <= StreamLimits.maximumDimension && height <= StreamLimits.maximumDimension,
                    "Resolutions above 8K are not supported by any host.")
        try require(fps > 0, "Frame rate must be positive, not \(fps).")
        try require(bitrateKbps > 0, "Bitrate must be positive, not \(bitrateKbps) kbps.")
        // The core rounds down to a multiple of 16 and refuses a result of 0.
        try require(packetSize >= 16, "Packet size must be at least 16 bytes, not \(packetSize).")
        try require(!supportedVideoFormats.isEmpty, "At least one video format must be supported.")
        try require(clientRefreshRateX100 >= 0, "Refresh rate cannot be negative.")
    }

    /// Builds the C struct. `remoteInputKey` lands in `remoteInputAesKey` and
    /// `remoteInputAesIv`, which must match the `rikey`/`rikeyid` the `/launch`
    /// request already sent; see ``RemoteInputKey``.
    func streamConfiguration(remoteInputKey: RemoteInputKey) -> STREAM_CONFIGURATION {
        var config = STREAM_CONFIGURATION()
        LiInitializeStreamConfiguration(&config)
        config.width = Int32(clamping: width)
        config.height = Int32(clamping: height)
        config.fps = Int32(clamping: fps)
        config.bitrate = Int32(clamping: bitrateKbps)
        config.packetSize = Int32(clamping: packetSize)
        config.streamingRemotely = streamingRemotely.rawValue
        config.audioConfiguration = audioConfiguration.rawConfiguration
        config.supportedVideoFormats = supportedVideoFormats.rawValue
        config.clientRefreshRateX100 = Int32(clamping: clientRefreshRateX100)
        // Colour space follows the request: Rec.2020 for HDR, otherwise Rec.709
        // for HD and Rec.601 below 720p, which is what a host encodes SDR
        // content as. A mismatch shows as crushed blacks. The renderer tags
        // decoded buffers with the matching ``Colorimetry`` so the two ends
        // agree. Full colour range stays off here.
        let colorimetry = Colorimetry.requested(width: width, height: height, hdr: requestsHDR)
        config.colorSpace = colorimetry.hostColorSpace
        config.colorRange = COLOR_RANGE_LIMITED
        config.encryptionFlags = Int32(bitPattern: encryptionFlags.rawValue)
        remoteInputKey.fill(&config)
        return config
    }
}
