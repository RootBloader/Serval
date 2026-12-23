import CMoonlight
import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import MoonlightCore

// The colour and HDR plumbing, none of which needs a decoder or a host. It
// pins the three places a codec stage plugs into: how a negotiated format
// resolves to colorimetry, how the host's HDR metadata becomes CoreVideo
// blobs, and how the HDR-AUTO decision picks formats.

private func bigEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
    (UInt16(data[data.startIndex + offset]) << 8) | UInt16(data[data.startIndex + offset + 1])
}

private func bigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
    var value: UInt32 = 0
    for index in 0..<4 {
        value = (value << 8) | UInt32(data[data.startIndex + offset + index])
    }
    return value
}

@Suite struct ColorimetryTests {
    @Test func requestedColorSpaceFollowsResolutionAndHDR() {
        #expect(Colorimetry.requested(width: 640, height: 480, hdr: false) == .rec601)
        #expect(Colorimetry.requested(width: 1280, height: 720, hdr: false) == .rec709)
        #expect(Colorimetry.requested(width: 1920, height: 1080, hdr: false) == .rec709)
        // HDR wins over resolution.
        #expect(Colorimetry.requested(width: 320, height: 240, hdr: true) == .rec2020PQ)
    }

    @Test func hostColorSpaceMapsToTheHeaderConstants() {
        #expect(Colorimetry.rec601.hostColorSpace == COLORSPACE_REC_601)
        #expect(Colorimetry.rec709.hostColorSpace == COLORSPACE_REC_709)
        #expect(Colorimetry.rec2020PQ.hostColorSpace == COLORSPACE_REC_2020)
    }

    @Test func onlyPQIsHDR() {
        #expect(!Colorimetry.rec601.isHDR)
        #expect(!Colorimetry.rec709.isHDR)
        #expect(Colorimetry.rec2020PQ.isHDR)
        // PQ is the only case that carries the ST 2084 transfer function.
        #expect(Colorimetry.rec2020PQ.transferFunction == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
    }

    /// Windows draws an SDR desktop with the sRGB curve and the host encodes
    /// those values unchanged. macOS decodes BT.709 as BT.1886, which darkens
    /// every mid-tone, so no SDR shape may carry that tag.
    @Test func everySDRShapeDecodesWithTheSRGBCurve() {
        for shape in [Colorimetry.rec601, .rec709, .rec2020] {
            #expect(shape.transferFunction == kCVImageBufferTransferFunction_sRGB)
        }
        #expect(Colorimetry.rec601.cgColorSpaceName == CGColorSpace.sRGB)
        #expect(Colorimetry.rec709.cgColorSpaceName == CGColorSpace.sRGB)
        #expect(Colorimetry.rec2020.cgColorSpaceName == CGColorSpace.itur_2020_sRGBGamma)
        #expect(Colorimetry.rec2020PQ.cgColorSpaceName == CGColorSpace.itur_2100_PQ)
    }

    /// The same check in light rather than in tags: encoded mid-grey has to
    /// come out at sRGB's 0.214, not at BT.1886's 0.189.
    @Test func encodedMidGreyDecodesToSRGBLight() throws {
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        for shape in [Colorimetry.rec709, .rec2020] {
            let space = try #require(CGColorSpace(name: shape.cgColorSpaceName))
            let grey = try #require(CGColor(colorSpace: space, components: [0.5, 0.5, 0.5, 1]))
            let light = try #require(grey.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components)
            #expect(abs(light[1] - 0.214) < 0.002)
        }
    }

    @Test func aTenBitHDRFrameResolvesToPQ() {
        let codec = VideoCodec.hevc  // 8-bit
        let main10 = VideoCodec(format: .h265Main10)!  // 10-bit

        // 8-bit can never be HDR, whatever the frame claims; the 2020 coding
        // survives as SDR-in-2020, because the matrix is real even when the
        // dynamic range is not.
        #expect(Colorimetry.forFrame(codec: codec, hdrActive: true,
                                     colorSpaceCode: UInt8(COLORSPACE_REC_2020)) == .rec2020)
        // 10-bit with the HDR flag set is PQ.
        #expect(Colorimetry.forFrame(codec: main10, hdrActive: true,
                                     colorSpaceCode: UInt8(COLORSPACE_REC_2020)) == .rec2020PQ)
        // 10-bit with the host out of HDR falls back to SDR cleanly.
        #expect(Colorimetry.forFrame(codec: main10, hdrActive: false,
                                     colorSpaceCode: UInt8(COLORSPACE_REC_709)) == .rec709)
        // The SD colour space still resolves to Rec.601.
        #expect(Colorimetry.forFrame(codec: codec, hdrActive: false,
                                     colorSpaceCode: UInt8(COLORSPACE_REC_601)) == .rec601)
    }

    /// Colour space and dynamic range are independent axes. A host that codes
    /// SDR content in Rec.2020 (Sunshine's "SDR (Rec. 2020)") gets the 2020
    /// matrix and primaries under the sRGB curve, not a Rec.709 mis-tag: the
    /// wrong matrix shifts every saturated colour.
    @Test func sdrInRec2020TagsTheWideMatrixUnderTheSRGBCurve() {
        let frame = Colorimetry.forFrame(codec: VideoCodec.hevc, hdrActive: false,
                                         colorSpaceCode: UInt8(COLORSPACE_REC_2020))
        #expect(frame == .rec2020)
        #expect(!frame.isHDR)
        #expect(frame.colorPrimaries == kCVImageBufferColorPrimaries_ITU_R_2020)
        #expect(frame.yCbCrMatrix == kCVImageBufferYCbCrMatrix_ITU_R_2020)
        #expect(frame.transferFunction == kCVImageBufferTransferFunction_sRGB)
    }
}

@Suite struct HDRMetadataTests {
    /// Rec.2020 mastering display on a 1000-nit panel, primaries in the R, G, B
    /// order the host sends them.
    private func sampleMetadata() -> HostHDRMetadata {
        HostHDRMetadata(
            primariesRGB: (r: Chromaticity(x: 35_400, y: 14_600),
                           g: Chromaticity(x: 8_500, y: 39_850),
                           b: Chromaticity(x: 6_550, y: 2_300)),
            whitePoint: Chromaticity(x: 15_635, y: 16_450),
            maxDisplayLuminanceNits: 1_000,
            minDisplayLuminance: 1,   // 1/10000 nit
            maxContentLightLevel: 1_000,
            maxFrameAverageLightLevel: 400)
    }

    @Test func masteringDisplayBlobIsMdcvOrderAndScale() throws {
        let blobs = try #require(HDRMetadata.blobs(from: sampleMetadata()))
        let mdcv = blobs.masteringDisplay
        #expect(mdcv.count == 24)

        // 'mdcv' order is G, B, R, not the R, G, B the host sent.
        #expect(bigEndianUInt16(mdcv, at: 0) == 8_500)   // G x
        #expect(bigEndianUInt16(mdcv, at: 2) == 39_850)  // G y
        #expect(bigEndianUInt16(mdcv, at: 4) == 6_550)   // B x
        #expect(bigEndianUInt16(mdcv, at: 8) == 35_400)  // R x
        // White point follows the three primaries.
        #expect(bigEndianUInt16(mdcv, at: 12) == 15_635)
        #expect(bigEndianUInt16(mdcv, at: 14) == 16_450)
        // Max luminance is scaled from nits to units of 0.0001 cd/m².
        #expect(bigEndianUInt32(mdcv, at: 16) == 10_000_000)
        // Min luminance is already in those units, so it passes through.
        #expect(bigEndianUInt32(mdcv, at: 20) == 1)
    }

    @Test func contentLightLevelBlobIsTwoNitsValues() throws {
        let blobs = try #require(HDRMetadata.blobs(from: sampleMetadata()))
        let cll = try #require(blobs.contentLightLevel)
        #expect(cll.count == 4)
        #expect(bigEndianUInt16(cll, at: 0) == 1_000)  // max content light
        #expect(bigEndianUInt16(cll, at: 2) == 400)    // max frame-average light
    }

    @Test func absentContentLightIsNil() throws {
        var metadata = sampleMetadata()
        metadata.maxContentLightLevel = 0
        metadata.maxFrameAverageLightLevel = 0
        let blobs = try #require(HDRMetadata.blobs(from: metadata))
        #expect(blobs.contentLightLevel == nil)
        // The mastering display blob is still produced.
        #expect(blobs.masteringDisplay.count == 24)
    }

    /// A zero mastering-display peak is the signature of a reading taken while
    /// the host's HDR state was still settling. Trusting it makes the
    /// compositor blow PQ content out to white, so it is rejected and the
    /// caller keeps its last valid metadata.
    @Test func zeroMasteringLuminanceIsRejected() {
        var metadata = sampleMetadata()
        metadata.maxDisplayLuminanceNits = 0
        #expect(HDRMetadata.blobs(from: metadata) == nil)
        // A nonzero peak still converts.
        #expect(HDRMetadata.blobs(from: sampleMetadata()) != nil)
    }
}

@Suite struct VideoFormatNegotiationTests {
    // A host that can do H.264, HEVC and HEVC Main10.
    private let host: VideoFormat = [.h264, .h265, .h265Main10]
    private let decoder = VideoToolboxRenderer.supportedFormats

    @Test func autoEngagesHDROnAnHDRDisplay() {
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: decoder,
            displaySupportsHDR: true, hdrMode: .auto)
        #expect(request.hdr)
        #expect(request.formats.contains(.h265Main10))
    }

    @Test func autoFallsBackToSDROnAnSDRDisplay() {
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: decoder,
            displaySupportsHDR: false, hdrMode: .auto)
        #expect(!request.hdr)
        // The 10-bit profile is dropped so the host cannot pick HDR.
        #expect(!request.formats.contains(.h265Main10))
        #expect(request.formats.contains(.h265))
    }

    @Test func onForcesHDREvenOnAnSDRDisplay() {
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: decoder,
            displaySupportsHDR: false, hdrMode: .on)
        #expect(request.hdr)
        #expect(request.formats.contains(.h265Main10))
    }

    @Test func offNeverRequestsHDR() {
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: decoder,
            displaySupportsHDR: true, hdrMode: .off)
        #expect(!request.hdr)
        #expect(!request.formats.contains(.h265Main10))
    }

    @Test func aHostWithoutTenBitCannotEngageHDR() {
        // Even asked to force HDR, a host that advertises no 10-bit profile
        // degrades to SDR rather than requesting something impossible.
        let request = VideoFormatNegotiation.request(
            hostFormats: [.h264, .h265], decoderFormats: decoder,
            displaySupportsHDR: true, hdrMode: .on)
        #expect(!request.hdr)
        #expect(request.formats == [.h264, .h265])
    }
}

@Suite struct VideoFormat444NegotiationTests {
    // A host and decoder that both do plain HEVC plus HEVC 4:4:4 in 8- and
    // 10-bit, so the choice between 4:2:0 and 4:4:4 is real either way the
    // toggle goes.
    private let both: VideoFormat = [.h264, .h265, .h265Main10,
                                     .h265Rext8_444, .h265Rext10_444]

    @Test func offStrips444EvenWhenBothEndsSupportIt() {
        // The opt-in is off, so 4:4:4 must not be offered even though both ends
        // can do it. Otherwise a host could negotiate 4:4:4 nobody asked for.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, yuv444: false)
        #expect(request.formats.intersection(.anyYUV444).isEmpty)
        #expect(request.formats.contains(.h265))
    }

    @Test func onOffersOnly444SoTheHostCannotFallToTwoByZero() {
        // With the opt-in on and a shared 4:4:4 profile, only 4:4:4 is offered:
        // there is no 4:2:0 profile left for the host to pick within the codec.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, yuv444: true)
        #expect(!request.formats.isEmpty)
        #expect(request.formats.subtracting(.anyYUV444).isEmpty)
        #expect(!request.formats.contains(.h265))
        #expect(!request.formats.contains(.h265Main10))
    }

    @Test func onAndSdrOffersEightBit444Only() {
        // SDR 4:4:4: the 10-bit 4:4:4 profile is dropped so the host cannot turn
        // the request into HDR the client did not ask for.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, yuv444: true)
        #expect(!request.hdr)
        #expect(request.formats.contains(.h265Rext8_444))
        #expect(!request.formats.contains(.h265Rext10_444))
    }

    @Test func onAndHDRKeepsTenBit444SoOneStreamCarriesBoth() {
        // A 10-bit 4:4:4 profile satisfies HDR and 4:4:4 at once, so it stays
        // and the host prefers it.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: true, hdrMode: .auto, yuv444: true)
        #expect(request.hdr)
        #expect(request.formats.contains(.h265Rext10_444))
        // Still no 4:2:0 escape.
        #expect(request.formats.subtracting(.anyYUV444).isEmpty)
    }

    @Test func fourFourFourWinsWhenOnlyEightBit444OrTenBit420IsPossible() {
        // The host can do 10-bit 4:2:0 (HDR) or 8-bit 4:4:4 (SDR), not both at
        // once. 4:4:4 is the explicit no-fallback request, so it wins and HDR
        // gives way: 8-bit 4:4:4, SDR.
        let host: VideoFormat = [.h265, .h265Main10, .h265Rext8_444]
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: host,
            displaySupportsHDR: true, hdrMode: .on, yuv444: true)
        #expect(!request.hdr)
        #expect(request.formats == [.h265Rext8_444])
    }

    @Test func onButHostHasNo444DegradesToTheOrdinarySet() {
        // The opt-in is on, but this host advertises no 4:4:4 profile the
        // decoder shares. 4:4:4 is impossible, so the request falls to the
        // ordinary 4:2:0 set and the stream still runs; the UI is what tells the
        // user the host cannot do it.
        let host: VideoFormat = [.h264, .h265, .h265Main10]
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: host,
            displaySupportsHDR: true, hdrMode: .auto, yuv444: true)
        #expect(request.hdr)
        #expect(request.formats.contains(.h265Main10))
        #expect(request.formats.intersection(.anyYUV444).isEmpty)
    }
}

@Suite struct VideoFormatCodecNegotiationTests {
    // A host and decoder that both do H.264, HEVC (with 10-bit), and AV1
    // (8- and 10-bit), so any of the three families can be forced.
    private let both: VideoFormat = [.h264, .h265, .h265Main10,
                                     .av1Main8, .av1Main10]

    @Test func automaticOffersEverySharedFamily() {
        // The default restricts nothing: all three codecs stay on offer.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, codec: .automatic)
        #expect(!request.formats.intersection(.anyH264).isEmpty)
        #expect(!request.formats.intersection(.anyH265).isEmpty)
        #expect(!request.formats.intersection(.anyAV1).isEmpty)
    }

    @Test func automaticIsUnchangedFromTheDefaultParameter() {
        // Passing .automatic explicitly matches leaving the parameter off, so the
        // override is invisible when nobody sets it.
        let explicit = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: true, hdrMode: .auto, yuv444: false, codec: .automatic)
        let defaulted = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: true, hdrMode: .auto, yuv444: false)
        #expect(explicit == defaulted)
    }

    @Test func forcingHEVCRestrictsToThatFamily() {
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, codec: .hevc)
        // Only HEVC survives; H.264 and AV1 are gone.
        #expect(!request.formats.isEmpty)
        #expect(request.formats.subtracting(.anyH265).isEmpty)
        #expect(request.formats.intersection(.anyH264).isEmpty)
        #expect(request.formats.intersection(.anyAV1).isEmpty)
    }

    @Test func forcingH264RestrictsToThatFamily() {
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, codec: .h264)
        #expect(request.formats.subtracting(.anyH264).isEmpty)
        #expect(!request.formats.intersection(.anyH264).isEmpty)
    }

    @Test func forcingAV1RestrictsToThatFamily() {
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, codec: .av1)
        #expect(request.formats.subtracting(.anyAV1).isEmpty)
        #expect(!request.formats.intersection(.anyAV1).isEmpty)
    }

    @Test func forcingACodecStillRespectsHDRWithinTheFamily() {
        // Force HEVC and ask for HDR: the 10-bit HEVC profile stays and HDR
        // engages, so the override composes with the HDR rule.
        let request = VideoFormatNegotiation.request(
            hostFormats: both, decoderFormats: both,
            displaySupportsHDR: true, hdrMode: .auto, codec: .hevc)
        #expect(request.hdr)
        #expect(request.formats.contains(.h265Main10))
        #expect(request.formats.subtracting(.anyH265).isEmpty)
    }

    @Test func forcingAnUnavailableCodecFallsBackToAutomatic() {
        // The host and decoder share only H.264 and HEVC. Forcing AV1 is
        // impossible, so the offer falls back to the full shared set rather than
        // going empty.
        let shared: VideoFormat = [.h264, .h265]
        let request = VideoFormatNegotiation.request(
            hostFormats: shared, decoderFormats: shared,
            displaySupportsHDR: false, hdrMode: .off, codec: .av1)
        #expect(request.formats == [.h264, .h265])
    }

    @Test func forcingACodecTheHostLacksFallsBackNotEmpty() {
        // A host that only encodes H.264, asked to force HEVC, must still get a
        // usable offer rather than an empty set that strands it on its floor.
        let host: VideoFormat = [.h264]
        let request = VideoFormatNegotiation.request(
            hostFormats: host, decoderFormats: both,
            displaySupportsHDR: false, hdrMode: .off, codec: .hevc)
        #expect(!request.formats.isEmpty)
        #expect(request.formats.contains(.h264))
    }

    @Test func forcingATenBitOnlyFamilyWithHDROffFallsBackNotEmpty() {
        // The forced family IS shared, so the family filter takes hold, but its
        // only shared profile is 10-bit. With HDR off the 10-bit strip empties
        // the offer. This must fall back to Automatic's SDR set (the H.264 floor
        // a force removes), not return an empty request.
        let shared: VideoFormat = [.h264, .h265Main10]  // no 8-bit HEVC
        let request = VideoFormatNegotiation.request(
            hostFormats: shared, decoderFormats: shared,
            displaySupportsHDR: false, hdrMode: .off, codec: .hevc)
        #expect(!request.formats.isEmpty)
        #expect(request.formats == [.h264])
        #expect(!request.hdr)
    }
}
