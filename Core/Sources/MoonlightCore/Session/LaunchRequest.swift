import Foundation

/// The query a `/launch` or `/resume` request carries.
///
/// Sunshine and GFE both reject a launch that is missing any of these with
/// `400 Missing launch parameter`, and the failure names no field, so the only
/// way to get it right is to send what the other clients send. This type
/// exists so that set lives in one tested place rather than being assembled at
/// a call site where a missing item looks like nothing at all.
///
/// The values are not free-form: `mode` and `surroundAudioInfo` have to agree
/// with the `STREAM_CONFIGURATION` handed to `LiStartConnection`, the same way
/// `rikey` and `rikeyid` do, which is why they are all derived from the same
/// ``StreamSettings`` and ``RemoteInputKey`` rather than passed separately.
public struct LaunchRequest: Sendable, Hashable {
    /// Settings the mode string and audio fields come from.
    public var settings: StreamSettings

    /// The input key, which also became the config's AES key and IV.
    public var remoteInputKey: RemoteInputKey

    /// Whether the host may change its own desktop resolution to match the
    /// stream. "Optimize game settings" in other clients. Off by default:
    /// changing someone's desktop resolution is not a default worth taking.
    public var optimizeGameSettings: Bool

    /// Whether the host keeps playing audio through its own speakers as well.
    /// Off, because the usual reason to stream is that nobody is at the host.
    public var playAudioOnHost: Bool

    /// Caracal Color: the nit level the host should render SDR white at, or
    /// nil to leave the host's own setting alone.
    ///
    /// Windows bakes its "SDR content brightness" slider into the composited
    /// framebuffer before the host captures it and transmits nothing about it,
    /// while the client divides by its own reference white. The two are set
    /// independently, so streamed desktop white lands anywhere between roughly
    /// 0.4× and 4.8× of the client's white. This is the one number that cannot
    /// be recovered from the stream, so it is the one that has to be sent: PQ
    /// carries every pixel's absolute luminance, but nothing records what
    /// luminance was meant to *be* white.
    ///
    /// The client decides whether to send it & which level; see
    /// `StreamPreferences.caracalColorWhiteLevel(requestsHDR:screen:)` &
    /// `DisplayWhite`. Only meaningful alongside an HDR request: Windows has
    /// no SDR white level while it is not in HDR mode.
    public var sdrWhiteLevelNits: Int?

    /// Caracal Color: the brightest level this display's panel reaches, in
    /// nits, or nil when it isn't known yet.
    ///
    /// It's the panel's own figure (see `DisplayPeak`): what a monitor's EDID
    /// states, or the built-in backlight's calibrated maximum. That number
    /// stays the same when the Mac's brightness setting moves, & macOS scales
    /// the picture under it. Only a display with no such figure sends its HDR
    /// headroom at the current brightness times 203, & a display in SDR sends
    /// 203.
    ///
    /// The virtual display reports it to Windows, so apps that follow it fit
    /// their highlights under it instead of drawing up to the host's 1000-nit
    /// default & leaving macOS to compress the top. The virtual display keeps it
    /// until it's removed at the end of the stream.
    public var hdrPeakNits: Int?

    public init(settings: StreamSettings,
                remoteInputKey: RemoteInputKey,
                optimizeGameSettings: Bool = false,
                playAudioOnHost: Bool = false,
                sdrWhiteLevelNits: Int? = nil,
                hdrPeakNits: Int? = nil) {
        self.settings = settings
        self.remoteInputKey = remoteInputKey
        self.optimizeGameSettings = optimizeGameSettings
        self.playAudioOnHost = playAudioOnHost
        self.sdrWhiteLevelNits = sdrWhiteLevelNits
        self.hdrPeakNits = hdrPeakNits
    }

    /// `WIDTHxHEIGHTxFPS`, the shape both host families parse.
    public var mode: String {
        "\(settings.width)x\(settings.height)x\(settings.fps)"
    }

    /// The HDR launch fields Moonlight-Qt sends together. `hdrMode` tells the
    /// host to run an HDR session; the remaining fields describe the client's
    /// static-metadata capability. SDR sends none of them and relies on the
    /// host's documented zero default.
    private var hdrQueryItems: [URLQueryItem] {
        guard settings.requestsHDR else { return [] }
        return [
            URLQueryItem(name: "hdrMode", value: "1"),
            URLQueryItem(name: "clientHdrCapVersion", value: "0"),
            URLQueryItem(name: "clientHdrCapSupportedFlagsInUint32", value: "0"),
            URLQueryItem(name: "clientHdrCapMetaDataId", value: "NV_STATIC_METADATA_TYPE_1"),
            URLQueryItem(name: "clientHdrCapDisplayData", value: "0x0x0x0x0x0x0x0x0x0x0")
        ]
        // Caracal only. The four `clientHdrCap*` fields above are GameStream
        // legacy that no host in this lineage reads, so this is not folded
        // into them: an old host ignores an unknown query item, and Caracal is
        // version-locked to this client anyway.
        + (sdrWhiteLevelNits.map {
            [URLQueryItem(name: "caracalSdrWhiteNits", value: String($0))]
        } ?? [])
        + (hdrPeakNits.map {
            [URLQueryItem(name: "caracalHdrPeakNits", value: String($0))]
        } ?? [])
    }

    /// Everything `/launch` needs, including what the C core asks to have
    /// added. Order follows what the other clients send; hosts do not depend
    /// on it, but matching makes a captured request comparable to theirs.
    public var queryItems: [URLQueryItem] {
        [
            URLQueryItem(name: "mode", value: mode),
            URLQueryItem(name: "additionalStates", value: "1"),
            URLQueryItem(name: "sops", value: optimizeGameSettings ? "1" : "0")
        ]
        + remoteInputKey.launchQueryItems
        + hdrQueryItems
        + [
            URLQueryItem(name: "localAudioPlayMode", value: playAudioOnHost ? "1" : "0"),
            URLQueryItem(name: "surroundAudioInfo",
                         value: String(settings.audioConfiguration.surroundAudioInfo)),
            URLQueryItem(name: "remoteControllersBitmap", value: "0"),
            URLQueryItem(name: "gcmap", value: "0"),
            URLQueryItem(name: "gcpersist", value: "0")
        ]
        + StreamSession.coreLaunchQueryItems
    }

    /// Moonlight-Qt sends the same parameter set to `/launch` and `/resume`.
    /// Sunshine-family hosts construct a fresh launch-session object for a
    /// resume, so omitting `mode`, `sops`, or the HDR capability fields makes
    /// the resumed capture behave differently from the original stream.
    public var resumeQueryItems: [URLQueryItem] {
        queryItems
    }
}
