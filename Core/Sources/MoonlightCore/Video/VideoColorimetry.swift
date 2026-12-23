import CMoonlight
import CoreGraphics
import CoreVideo
import Foundation

// MARK: - Colorimetry

/// The colour signalling one decoded frame carries: which primaries, transfer
/// function and matrix its samples must be interpreted through, and whether
/// that combination is HDR.
///
/// The same three axes describe both what the host is asked to encode
/// (``StreamSettings`` writes ``hostColorSpace`` into `STREAM_CONFIGURATION`)
/// and what a decoded `CVImageBuffer` is tagged with before it reaches the
/// display layer. Getting it wrong crushes blacks: limited-range Rec.709 shown
/// as Rec.601, or SDR shown as PQ.
///
/// ### Extending
///
/// 4:4:4 changes chroma sampling, not colorimetry, so it reuses these
/// values unchanged. AV1 reuses them too. HLG, if it is ever wanted,
/// is one more case here plus one row in ``forFrame(codec:hdrActive:colorSpaceCode:)``.
enum Colorimetry: Sendable, Hashable {
    /// SD SDR. Rec.601 matrix with SMPTE-C primaries, the shape a host encodes
    /// sub-720p desktop content as.
    case rec601
    /// HD SDR. Rec.709 throughout, the default for streamed desktop content.
    case rec709
    /// SDR in Rec.2020: wide-gamut matrix and primaries under the SDR curve. A
    /// host answers this shape when a client negotiated Rec.2020 but the
    /// content is SDR (Sunshine logs it as "SDR (Rec. 2020)"). Colour space and
    /// dynamic range are independent axes, and tagging this as plain Rec.709
    /// decodes the 2020 matrix with the wrong coefficients, which oversaturates
    /// reds.
    case rec2020
    /// HDR10. Rec.2020 primaries and matrix with the SMPTE ST 2084 (PQ)
    /// transfer function. The only HDR path Serval decodes.
    case rec2020PQ

    /// The `COLORSPACE_*` value handed to the host encoder. HDR-ness is carried
    /// separately by the 10-bit format and the per-frame `hdrActive` flag, so
    /// PQ collapses to `COLORSPACE_REC_2020` here.
    var hostColorSpace: Int32 {
        switch self {
        case .rec601: COLORSPACE_REC_601
        case .rec709: COLORSPACE_REC_709
        case .rec2020, .rec2020PQ: COLORSPACE_REC_2020
        }
    }

    var isHDR: Bool { self == .rec2020PQ }

    /// `kCVImageBufferColorPrimaries_*`, the chromaticities of the primaries.
    var colorPrimaries: CFString {
        switch self {
        case .rec601: kCVImageBufferColorPrimaries_SMPTE_C
        case .rec709: kCVImageBufferColorPrimaries_ITU_R_709_2
        case .rec2020, .rec2020PQ: kCVImageBufferColorPrimaries_ITU_R_2020
        }
    }

    /// `kCVImageBufferTransferFunction_*`, the opto-electronic curve. SDR
    /// shares the Rec.709 curve whatever the gamut; HDR is PQ. Transfer and
    /// matrix are independent axes, which is what lets SDR-in-2020 tag
    /// truthfully.
    var transferFunction: CFString {
        switch self {
        case .rec601, .rec709, .rec2020: kCVImageBufferTransferFunction_ITU_R_709_2
        case .rec2020PQ: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        }
    }

    /// `kCVImageBufferYCbCrMatrix_*`, the matrix that took RGB to the Y′CbCr
    /// the buffer holds.
    var yCbCrMatrix: CFString {
        switch self {
        case .rec601: kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .rec709: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case .rec2020, .rec2020PQ: kCVImageBufferYCbCrMatrix_ITU_R_2020
        }
    }

    /// The concrete RGB color space Moonlight-Qt attaches alongside the
    /// CoreVideo primaries, transfer, and matrix keys. In particular,
    /// ITU-R 2100 PQ is what lets the display layer opt itself into HDR
    /// without writing the layer's dynamic-range property separately.
    var cgColorSpaceName: CFString {
        switch self {
        case .rec601: CGColorSpace.sRGB
        case .rec709: CGColorSpace.itur_709
        case .rec2020: CGColorSpace.itur_2020
        case .rec2020PQ: CGColorSpace.itur_2100_PQ
        }
    }

    /// The color space for the same gamut under a piecewise-sRGB decode,
    /// used only when a Caracal host has confirmed the SDR wire carries
    /// desktop sRGB (Caracal Color, mechanism "srgb").
    ///
    /// The default tags above decode as BT.1886 on this OS (measured: every
    /// mid-gray landed on encoded^2.4), which renders a piecewise-sRGB-encoded
    /// desktop darker in the mid-tones than the same pixels drawn natively. The
    /// gamut half of the tag is untouched: sRGB shares Rec.709 primaries, and
    /// SDR-in-2020 keeps its wide matrix under the sRGB curve, which is what
    /// `itur_2020_sRGBGamma` says. PQ is not an SDR shape and never re-tags.
    var sRGBDecodedCGColorSpaceName: CFString {
        switch self {
        case .rec601, .rec709: CGColorSpace.sRGB
        case .rec2020: CGColorSpace.itur_2020_sRGBGamma
        case .rec2020PQ: CGColorSpace.itur_2100_PQ
        }
    }
}

extension Colorimetry {
    /// The colorimetry of one frame, from the codec that was negotiated and the
    /// per-frame HDR signalling the core reports on the `DECODE_UNIT`.
    ///
    /// An 8-bit codec cannot carry HDR, so it never resolves to PQ regardless
    /// of what a frame claims. Otherwise the frame's own `colorspace` code
    /// decides between the two SDR shapes, and a host in HDR mode (`hdrActive`)
    /// on a 10-bit stream is PQ.
    static func forFrame(codec: VideoCodec, hdrActive: Bool, colorSpaceCode: UInt8) -> Colorimetry {
        if hdrActive && codec.bitDepth >= 10 {
            return .rec2020PQ
        }
        switch Int32(colorSpaceCode) {
        case COLORSPACE_REC_601: return .rec601
        // SDR content coded in Rec.2020: the SDR curve, but the 2020 matrix
        // and primaries, which must be tagged as what they are. Reading these
        // frames as Rec.709 decodes the matrix with the wrong coefficients.
        case COLORSPACE_REC_2020: return .rec2020
        // A 10-bit stream the host has dropped out of HDR in Rec.709 decodes
        // through the Rec.709 curve.
        default: return .rec709
        }
    }

    /// The colorimetry to request of the host, decided before any frame has
    /// arrived. HDR when the client asked for a 10-bit format and intends to
    /// use it; otherwise Rec.709 for HD and Rec.601 for anything smaller, which
    /// is what a host encodes SDR content as.
    static func requested(width: Int, height: Int, hdr: Bool) -> Colorimetry {
        if hdr { return .rec2020PQ }
        return height >= 720 ? .rec709 : .rec601
    }
}

// MARK: - HDR metadata

/// A chromaticity point, normalised to 50,000, as the host and the CoreVideo
/// blobs both express primaries and the white point.
struct Chromaticity: Sendable, Hashable {
    var x: UInt16
    var y: UInt16
}

/// The host's HDR metadata as a plain Swift value.
///
/// A translation of `SS_HDR_METADATA`, which cannot be read field-by-field in
/// Swift because its primary and white-point members are anonymous C structs
/// the importer drops. ``HDRMetadata/current()`` reads the C struct's raw bytes
/// into this; keeping the conversion pure keeps it testable.
struct HostHDRMetadata: Sendable {
    /// Display primaries in R, G, B order, as the host sends them.
    var primariesRGB: (r: Chromaticity, g: Chromaticity, b: Chromaticity)
    var whitePoint: Chromaticity
    /// Peak luminance of the mastering display, in whole nits.
    var maxDisplayLuminanceNits: UInt16
    /// Black level of the mastering display, in units of 1/10,000 nit.
    var minDisplayLuminance: UInt16
    /// Peak content luminance, in nits. Zero when the host does not report it.
    var maxContentLightLevel: UInt16
    /// Frame-average content luminance, in nits. Zero when not reported.
    var maxFrameAverageLightLevel: UInt16
}

/// The mastering-display and content-light blobs a decoded HDR buffer is tagged
/// with, in the byte layout CoreVideo's attachment keys expect.
///
/// The values come from the host over a Sunshine protocol extension
/// (`LiGetHdrMetadata`), describing the monitor the content was mastered on and
/// its light levels. A display that shows HDR uses them to tone-map; without
/// them the picture is still HDR but mapped against defaults.
enum HDRMetadata {
    struct Blobs: Sendable {
        /// 24 bytes for `kCVImageBufferMasteringDisplayColorVolumeKey`.
        var masteringDisplay: Data
        /// 4 bytes for `kCVImageBufferContentLightLevelInfoKey`, or nil when the
        /// host reports no content-light values.
        var contentLightLevel: Data?
    }

    /// The host's current HDR metadata, or nil when it reports none. Only valid
    /// to call while HDR is active on the host.
    ///
    /// `SS_HDR_METADATA` is all `uint16_t`, so its fields sit at fixed even
    /// byte offsets with no interior padding: primaries R, G, B (indices 0-5),
    /// white point (6-7), max and min display luminance (8-9), then the content
    /// and frame-average light levels (10-11). Reading them by offset sidesteps
    /// the anonymous inner structs the Swift importer cannot surface.
    static func current() -> Blobs? {
        var raw = SS_HDR_METADATA()
        guard LiGetHdrMetadata(&raw) else { return nil }
        let fields = withUnsafeBytes(of: raw) { buffer in
            (0..<12).map { buffer.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self) }
        }
        let metadata = HostHDRMetadata(
            primariesRGB: (Chromaticity(x: fields[0], y: fields[1]),
                           Chromaticity(x: fields[2], y: fields[3]),
                           Chromaticity(x: fields[4], y: fields[5])),
            whitePoint: Chromaticity(x: fields[6], y: fields[7]),
            maxDisplayLuminanceNits: fields[8],
            minDisplayLuminance: fields[9],
            maxContentLightLevel: fields[10],
            maxFrameAverageLightLevel: fields[11])
        return blobs(from: metadata)
    }

    /// Converts the host's metadata into the CoreVideo blobs, or nil when the
    /// reading is not trustworthy.
    ///
    /// A mastering-display max luminance of zero is the signature of a read
    /// taken while the host's HDR state was still settling (the.3a
    /// startup flip, or a mid-stream Windows-HDR toggle): the colorspace
    /// already reads HDR but the luminance has not populated yet. Tagging a
    /// frame with a zero-luminance mastering blob makes the compositor scale
    /// PQ content up to blown-out white, so such a reading is rejected here
    /// and the caller keeps its last valid metadata instead. A host that
    /// never populates luminance simply never gets a mastering blob, which
    /// `tag` already handles: the frame stays HDR by primaries and transfer,
    /// just without mastering data, the existing graceful case.
    ///
    /// The mastering-display blob is the 'mdcv' box payload: primaries in G, B,
    /// R order (the host sends R, G, B), everything big-endian, chromaticities
    /// normalised to 50,000, luminance in units of 0.0001 cd/m². The host's max
    /// luminance is in whole nits, so it is scaled up; its min is already in
    /// 1/10,000 nit, so it passes through. Content light levels are two nits
    /// values, big-endian.
    static func blobs(from metadata: HostHDRMetadata) -> Blobs? {
        guard metadata.maxDisplayLuminanceNits > 0 else { return nil }
        var mastering = Data()
        // 'mdcv' order is G, B, R, not the R, G, B the host sends.
        for point in [metadata.primariesRGB.g, metadata.primariesRGB.b, metadata.primariesRGB.r] {
            mastering.appendBigEndian(point.x)
            mastering.appendBigEndian(point.y)
        }
        mastering.appendBigEndian(metadata.whitePoint.x)
        mastering.appendBigEndian(metadata.whitePoint.y)
        mastering.appendBigEndian(UInt32(metadata.maxDisplayLuminanceNits) * 10_000)
        mastering.appendBigEndian(UInt32(metadata.minDisplayLuminance))

        var contentLight: Data?
        if metadata.maxContentLightLevel != 0 || metadata.maxFrameAverageLightLevel != 0 {
            var light = Data()
            light.appendBigEndian(metadata.maxContentLightLevel)
            light.appendBigEndian(metadata.maxFrameAverageLightLevel)
            contentLight = light
        }

        return Blobs(masteringDisplay: mastering, contentLightLevel: contentLight)
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

// MARK: - HDR negotiation

/// The user's HDR preference: AUTO engages HDR
/// when both the display and the stream can carry it, with a graceful SDR
/// fallback otherwise; a manual choice overrides.
public enum HDRMode: String, Sendable, CaseIterable {
    /// HDR when the display reports EDR headroom, SDR when it does not.
    case auto
    /// Always request HDR, even on an SDR panel, where the system tone-maps it.
    case on
    /// Never request HDR.
    case off
}

/// The user's codec choice, a manual override on top of automatic negotiation.
///
/// ``automatic`` offers every codec both ends share and lets the host pick,
/// which the C core ranks AV1 first, then HEVC, then H.264. A forced case
/// narrows the offer to a single family so the host has nothing else to pick.
/// The narrowing happens in ``VideoFormatNegotiation/request`` and composes with
/// the HDR and 4:4:4 rules, which still apply within the chosen family.
public enum CodecPreference: String, Sendable, CaseIterable {
    /// Offer everything shared; the host picks, newest codec first.
    case automatic
    /// Restrict the offer to H.264 profiles.
    case h264
    /// Restrict the offer to HEVC profiles.
    case hevc
    /// Restrict the offer to AV1 profiles.
    case av1

    /// The codec-family mask to intersect the shared formats with, or nil for
    /// ``automatic``, which restricts nothing.
    var familyMask: VideoFormat? {
        switch self {
        case .automatic: nil
        case .h264: .anyH264
        case .hevc: .anyH265
        case .av1: .anyAV1
        }
    }
}

/// Chooses the video formats to request of a host, and whether that request is
/// an HDR one.
///
/// This is the one place the HDR-AUTO decision is made, kept pure so it can be
/// tested without a display or a host. The renderer decodes whatever comes
/// back; ``StreamSettings`` carries the HDR bit into the host's colour space.
public enum VideoFormatNegotiation {
    public struct Request: Sendable, Hashable {
        /// The formats to advertise as supported. May be empty when the host
        /// and this decoder share nothing; the caller supplies its own floor.
        public var formats: VideoFormat
        /// Whether HDR was requested, which decides the host's colour space.
        public var hdr: Bool
    }

    /// - Parameters:
    ///   - hostFormats: what the host advertised it can encode.
    ///   - decoderFormats: what this Mac's decoder can decode
    ///     (``VideoToolboxRenderer/supportedFormats``).
    ///   - displaySupportsHDR: whether the output display reports EDR headroom.
    ///   - hdrMode: the user's HDR toggle.
    ///   - yuv444: the 4:4:4 request. The app's Settings toggle defaults it
    ///     on; this parameter's own default stays off so a caller that says
    ///     nothing gets the ordinary set.
    ///
    /// ### 4:4:4 and the "no silent fallback" rule
    ///
    /// 4:4:4 is an explicit choice, and it must deliver real chroma detail
    /// rather than quietly become 4:2:0. That shapes the offered set two
    /// ways:
    ///
    ///   - **Off:** the 4:4:4 profiles are stripped even when both
    ///     ends support them, so a host can never negotiate 4:4:4 the user did
    ///     not ask for.
    ///   - **On, and this host and decoder share a 4:4:4 profile:** *only* 4:4:4
    ///     profiles are offered. The host has nothing 4:2:0 to fall back to
    ///     within a codec, so what it picks is 4:4:4. (The one 4:2:0 escape left
    ///     is a host that advertised a 4:4:4 profile it cannot actually encode,
    ///     which the C core resolves to that codec's base profile; no
    ///     client-side format list can prevent that.)
    ///   - **On, but no shared 4:4:4 profile:** 4:4:4 is impossible on this
    ///     host, so the request degrades to the ordinary 4:2:0 set. The UI is
    ///     what tells the user the host cannot do it; the stream still runs.
    ///
    /// HDR composes with all three. A 10-bit 4:4:4 profile carries both, so when
    /// 4:4:4 is on and HDR is wanted the 10-bit 4:4:4 profiles are kept and the
    /// host prefers them. When only 8-bit 4:4:4 is available, 4:4:4 wins and HDR
    /// gives way, because 4:4:4 is the request that must not fall back while HDR
    /// is the one that may.
    ///   - codec: the user's manual codec override, default ``CodecPreference/automatic``.
    ///
    /// ### Forcing a codec, and the fallback
    ///
    /// A forced codec intersects the shared set with that family's mask before
    /// any of the HDR or 4:4:4 work, so those rules then run inside the one
    /// family. The force only takes hold when this host and decoder actually
    /// share a profile in it; if they share none, the codec is impossible on
    /// this pairing and the offer falls back to the full shared set rather than
    /// going empty. An empty set would strand the caller on its H.264 floor and
    /// drop HDR and 4:4:4 with it, so a fallback to Automatic keeps a better
    /// stream than a forced codec neither end can run.
    public static func request(hostFormats: VideoFormat,
                               decoderFormats: VideoFormat,
                               displaySupportsHDR: Bool,
                               hdrMode: HDRMode,
                               yuv444: Bool = false,
                               codec: CodecPreference = .automatic) -> Request {
        let sharedAll = hostFormats.intersection(decoderFormats)

        // A forced codec narrows the offer to its family, but only when both
        // ends share a profile in it. An impossible force falls back to the full
        // shared set; see the note above.
        let shared: VideoFormat
        if let family = codec.familyMask, !sharedAll.intersection(family).isEmpty {
            shared = sharedAll.intersection(family)
        } else {
            shared = sharedAll
        }

        let hdrWanted: Bool
        switch hdrMode {
        case .auto: hdrWanted = displaySupportsHDR
        case .on: hdrWanted = true
        case .off: hdrWanted = false
        }

        // Narrow to 4:4:4 when it is asked for and available; otherwise strip
        // 4:4:4 so it is never negotiated automatically.
        let base: VideoFormat
        if yuv444 && !shared.intersection(.anyYUV444).isEmpty {
            base = shared.intersection(.anyYUV444)
        } else {
            base = shared.subtracting(.anyYUV444)
        }

        // HDR needs a 10-bit profile both sides support. If there is none, the
        // request degrades to SDR cleanly rather than failing. Under a 4:4:4
        // request `base` is already the 4:4:4 subset, so this keeps 4:4:4 and
        // only adds HDR when a 10-bit 4:4:4 profile exists.
        let hdrPossible = !base.intersection(.any10Bit).isEmpty
        let result: Request
        if hdrWanted && hdrPossible {
            result = Request(formats: base, hdr: true)
        } else {
            // Drop the 10-bit profiles so a host cannot negotiate HDR the client
            // did not ask for.
            result = Request(formats: base.subtracting(.any10Bit), hdr: false)
        }

        // An impossible force can still empty the set here: a forced family whose
        // only shared profiles are 10-bit, with HDR off, has every format stripped
        // by the line above. Forcing is what makes this reachable, because it
        // removes the H.264 8-bit floor the automatic path keeps. Fall back to
        // Automatic rather than return nothing, which is the forced-codec contract.
        // (The HDR-true branch cannot empty: `base` held a 10-bit profile to reach it.)
        if result.formats.isEmpty, codec.familyMask != nil {
            return request(hostFormats: hostFormats,
                           decoderFormats: decoderFormats,
                           displaySupportsHDR: displaySupportsHDR,
                           hdrMode: hdrMode,
                           yuv444: yuv444,
                           codec: .automatic)
        }
        return result
    }
}

/// How macOS puts PQ on a particular display, which decides whether a client
/// can name one SDR white level that will match.
///
/// Two behaviours, measured on an Apple silicon Mac with an external HDR
/// monitor attached:
///
/// - **Normalised.** For a display macOS has no calibration for — any
///   third-party HDR monitor — it emits PQ and normalises against a fixed
///   reference white. One value lands streamed white on SDR white and stays
///   there at every brightness, because the divisor cannot be derived from a
///   panel the system knows nothing about.
/// - **Absolute.** For a panel whose luminance macOS drives directly, PQ is
///   composited near-absolutely. The matching level is then the display's own
///   SDR white in nits, which moves with the brightness slider: around 280 on
///   the Air at half brightness, and past the 480 Windows accepts at full. No
///   public API reports it, so there is nothing to send.
public enum DisplayPQHandling: Sendable, Equatable {
    case normalised
    case absolute

    /// Apple's PNP vendor ID, three five-bit letters: "APP". Checked against a
    /// Dell display, which packs "DEL" as `0x10ac`.
    static let appleVendorID: UInt32 = 0x610

    /// Apple external panels are reported to composite absolutely like the
    /// built-in, so the vendor is what decides rather than "is it internal".
    public static func forDisplay(isBuiltin: Bool, vendorID: UInt32) -> DisplayPQHandling {
        (isBuiltin || vendorID == appleVendorID) ? .absolute : .normalised
    }
}
