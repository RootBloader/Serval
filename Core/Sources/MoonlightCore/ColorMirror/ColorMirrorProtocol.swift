import Foundation

/// The Caracal Color profile-mirror wire contract, shared with Caracal's
/// `src/platform/windows/color_profile_mirror.h`.
///
/// ### Where it runs
///
/// One route on the existing mutually authenticated TLS API, refused unless
/// the request certificate is paired *and* owns the running stream:
///
/// | Route | Direction | Shape |
/// | --- | --- | --- |
/// | `POST /color-profile/apply` | client to host | apply, answered when the host knows the outcome |
///
/// The POST fires after the stream is running, off the connect path, and
/// re-fires on every reconnect: applying is idempotent on the host, which
/// keeps one undo record per session however many times the profile arrives.
///
/// ### The body
///
/// The client sends its display profile two ways at once: the raw ICC bytes,
/// which the host copies tag-for-tag when the profile is a matrix-shaper so
/// no component invents color, and a parametric summary for LUT-based
/// profiles whose matrix tags do not exist. `profileIsMatrixShaper` is the
/// client-side verdict that picks the branch.
///
/// ```json
/// {"mode":"sdr","iccBase64":"...","profileIsMatrixShaper":true,
///  "profileName":"Display P3",
///  "parametric":{"redXY":[0.680,0.320],"greenXY":[0.265,0.690],
///                "blueXY":[0.150,0.060],"whiteXY":[0.3127,0.3290],
///                "transfer":"srgb","gamma":2.2,
///                "maxLuminanceNits":718,"minLuminanceNits":0,
///                "sdrWhiteNits":200}}
/// ```
///
/// ### The reply
///
/// The host answers with what it actually achieved, and the client's tagging
/// switch runs on the reply, never ahead of it. `mechanism` is "srgb" for an
/// SDR session — the wire carries sRGB and the client should tag it so — and
/// "pq" for HDR, where tagging stays as negotiated. `hostDisplayMode` reports
/// the streamed display's own mode so an SDR-session-on-HDR-display mismatch
/// is visible instead of silent.
public enum ColorMirrorProtocol {
    /// `POST` path for the apply.
    public static let applyPath = "color-profile/apply"

    /// The request ceiling. The host waits for the streamed display to become
    /// enumerable before it can touch a profile slot, which is seconds on a
    /// cold virtual display, and answers only once the slot read back.
    public static let applyTimeout: TimeInterval = 25

    /// The ceiling on the ICC payload, matching the host's own refusal. A Mac
    /// display profile is a few hundred bytes to a few hundred kilobytes; a
    /// pathological calibrated cLUT profile tops out around two megabytes.
    public static let maxICCBytes = 4 * 1024 * 1024
}

/// The parametric half of the body. Values describe the panel natively
/// (illuminant-relative chromaticities); the host does its own D50 adaptation
/// when it builds a profile from these.
public struct ColorMirrorParametric: Codable, Sendable, Hashable {
    public var redXY: [Double]
    public var greenXY: [Double]
    public var blueXY: [Double]
    public var whiteXY: [Double]
    /// "srgb", "gamma", or "bt709" — the host's closed vocabulary.
    public var transfer: String
    /// Exponent when `transfer` is "gamma".
    public var gamma: Double
    public var maxLuminanceNits: Double
    public var minLuminanceNits: Double
    public var sdrWhiteNits: Int

    public init(redXY: [Double], greenXY: [Double], blueXY: [Double], whiteXY: [Double],
                transfer: String, gamma: Double,
                maxLuminanceNits: Double, minLuminanceNits: Double, sdrWhiteNits: Int) {
        self.redXY = redXY
        self.greenXY = greenXY
        self.blueXY = blueXY
        self.whiteXY = whiteXY
        self.transfer = transfer
        self.gamma = gamma
        self.maxLuminanceNits = maxLuminanceNits
        self.minLuminanceNits = minLuminanceNits
        self.sdrWhiteNits = sdrWhiteNits
    }
}

/// The full apply body.
public struct ColorMirrorRequest: Codable, Sendable, Hashable {
    /// "sdr" or "hdr" — the negotiated stream mode, which picks the host's
    /// profile slot. Never the display's own mode.
    public var mode: String
    public var iccBase64: String?
    public var profileIsMatrixShaper: Bool
    public var profileName: String
    public var parametric: ColorMirrorParametric?

    public init(mode: String, iccData: Data?, profileIsMatrixShaper: Bool,
                profileName: String, parametric: ColorMirrorParametric?) {
        self.mode = mode
        self.iccBase64 = iccData?.base64EncodedString()
        self.profileIsMatrixShaper = profileIsMatrixShaper
        self.profileName = profileName
        self.parametric = parametric
    }
}

/// What the host reports back.
public struct ColorMirrorReply: Codable, Sendable, Hashable {
    public var applied: Bool
    /// "srgb" or "pq". The tagging switch keys on "srgb" alone.
    public var mechanism: String
    /// "standard" or "extended" — which slot the host wrote.
    public var slot: String
    /// "icc" when the host copied the raw profile's tags, "parametric" for
    /// the LUT-profile fallback.
    public var source: String
    /// "SDR", "WCG", "HDR", or "unknown" — the streamed display's own mode.
    public var hostDisplayMode: String
    /// The installed profile file name on the host.
    public var profile: String
    /// Failure token when `applied` is false.
    public var error: String?
}

/// Why an apply produced no usable reply.
public enum ColorMirrorTransportError: Error, Sendable, Hashable {
    /// The host answered with a status outside 2xx; carries the token from
    /// the reply body when there was one.
    case refused(status: Int, token: String)
    /// The connection produced no HTTP response at all. An old Caracal has no
    /// default POST handler and closes the connection without answering, so
    /// this is also the version-skew signal: treat it as "host too old" and
    /// change nothing.
    case unsupportedOrUnreachable
    /// The reply was not parseable as the contract above.
    case malformedReply
}
