import CoreMedia
import CoreVideo
import Foundation

/// A negotiated video format, decomposed into the three axes the decode path
/// actually branches on: the codec family (which bitstream parser and which
/// CoreMedia constructor), the bit depth (which pixel format), and the chroma
/// sampling.
///
/// ``VideoFormat`` packs all three into one bit per profile;
/// ``init(format:)`` splits them back out so each consumer reads only the axis
/// it needs. ``VideoRenderer/setup(format:width:height:refreshRate:)`` is handed
/// a single ``VideoFormat`` bit and turns it into one of these.
///
/// ### Extending
///
/// AV1 landed as the `.av1` family below. Its format description is
/// built from an OBU sequence header rather than parameter-set NAL units, so it
/// has its own branch in ``ParameterSets/makeFormatDescription(codec:)`` and a
/// different assembly path than the AVCC/HVCC one HEVC and H.264 share; see
/// ``AV1``.
///
/// 4:4:4 landed as the `.yuv444` chroma rows below: one per profile in
/// ``init(format:)`` and the two bi-planar 4:4:4 pixel formats in
/// ``pixelFormat``. Chroma sampling is orthogonal to everything else the decode
/// path branches on, so it needed no new format-description constructor and no
/// colour change; see ``Colorimetry``. The whole family axis (H.264, HEVC, AV1)
/// carries a 4:4:4 profile, and the format description is still built the same
/// way per family, because bit depth and chroma live inside the parameter sets
/// or the sequence header the constructor already reads.
struct VideoCodec: Sendable, Hashable {
    /// Which bitstream, and which CoreMedia format-description constructor.
    enum Family: Sendable, Hashable {
        case h264
        case hevc
        case av1
    }

    /// Chroma subsampling. 4:2:0 is every profile Serval decodes today.
    enum Chroma: Sendable, Hashable {
        case yuv420
        case yuv444
    }

    var family: Family
    /// 8 or 10. 10-bit is the HDR path and needs a P010 pixel buffer.
    var bitDepth: Int
    var chroma: Chroma

    /// 8-bit 4:2:0 H.264 High.
    static let h264 = VideoCodec(family: .h264, bitDepth: 8, chroma: .yuv420)
    /// 8-bit 4:2:0 HEVC Main.
    static let hevc = VideoCodec(family: .hevc, bitDepth: 8, chroma: .yuv420)
    /// 8-bit 4:2:0 AV1 Main.
    static let av1 = VideoCodec(family: .av1, bitDepth: 8, chroma: .yuv420)

    private init(family: Family, bitDepth: Int, chroma: Chroma) {
        self.family = family
        self.bitDepth = bitDepth
        self.chroma = chroma
    }

    /// The codec for a negotiated format, or nil for one this renderer does not
    /// decode. ``VideoRenderer/setup(format:width:height:refreshRate:)`` is
    /// handed a single bit, never a set.
    init?(format: VideoFormat) {
        switch format {
        case .h264: self.init(family: .h264, bitDepth: 8, chroma: .yuv420)
        case .h265: self.init(family: .hevc, bitDepth: 8, chroma: .yuv420)
        case .h265Main10: self.init(family: .hevc, bitDepth: 10, chroma: .yuv420)
        case .av1Main8: self.init(family: .av1, bitDepth: 8, chroma: .yuv420)
        case .av1Main10: self.init(family: .av1, bitDepth: 10, chroma: .yuv420)
        case .h264High8_444: self.init(family: .h264, bitDepth: 8, chroma: .yuv444)
        case .h265Rext8_444: self.init(family: .hevc, bitDepth: 8, chroma: .yuv444)
        case .h265Rext10_444: self.init(family: .hevc, bitDepth: 10, chroma: .yuv444)
        case .av1High8_444: self.init(family: .av1, bitDepth: 8, chroma: .yuv444)
        case .av1High10_444: self.init(family: .av1, bitDepth: 10, chroma: .yuv444)
        default: return nil
        }
    }

    /// The CoreVideo pixel format the decompression session is asked to output,
    /// chosen so the display layer takes it without a conversion pass.
    ///
    /// 8-bit 4:2:0 is the bi-planar video-range format Apple's decoders and the
    /// display layer share; 10-bit 4:2:0 is P010, the HDR path. 4:4:4 uses the
    /// bi-planar video-range 4:4:4 formats that mirror them, `'444v'` for 8-bit
    /// and `'x444'` for 10-bit, so the display layer still takes the decoder's
    /// output without a conversion pass.
    var pixelFormat: OSType {
        switch (bitDepth, chroma) {
        case (10, .yuv420): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (8, .yuv420): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (10, .yuv444): return kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        case (8, .yuv444): return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
        default: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }
}

/// The codec configuration NAL units an IDR frame carries ahead of its picture
/// data, held across frames.
///
/// They arrive in the same `submit` call as the picture they configure, so the
/// format description cannot exist before that call and must be built partway
/// through it. Holding them also covers the host changing resolution mid-stream:
/// different bytes mean a new format description, and a new format description
/// means a new decompression session.
struct ParameterSets {
    private(set) var sps: [UInt8]?
    private(set) var pps: [UInt8]?
    private(set) var vps: [UInt8]?
    /// AV1's equivalent, and the reason its handling looks different: not a NAL
    /// unit split out by the core but a whole sequence header OBU, header and
    /// size field included, carved out of a key frame's picture data by
    /// ``ingestAV1SequenceHeader(in:)``.
    private(set) var av1SequenceHeader: [UInt8]?

    /// Records one parameter set with its start code stripped, and reports
    /// whether it differs from what was already held.
    ///
    /// Every IDR frame repeats the same sets, so the answer is almost always
    /// false and the format description is almost never rebuilt.
    mutating func ingest(_ type: VideoBufferType, bytes: UnsafeRawBufferPointer) -> Bool {
        guard let payload = AnnexB.firstNALUnit(in: bytes) else { return false }
        switch type {
        case .sps:
            guard sps != payload else { return false }
            sps = payload
        case .pps:
            guard pps != payload else { return false }
            pps = payload
        case .vps:
            guard vps != payload else { return false }
            vps = payload
        case .picture:
            return false
        }
        return true
    }

    /// Records the sequence header out of an AV1 key frame's contiguous picture
    /// data, and reports whether it differs from what was already held.
    ///
    /// AV1 sends no separate configuration buffers; the sequence header rides
    /// inside the picture data of every key frame and nowhere else. A frame that
    /// carries none, which is every inter frame, leaves the held header in place
    /// and reports no change, so the format description survives across the P
    /// frames between key frames exactly as the NAL sets do.
    mutating func ingestAV1SequenceHeader(in bytes: UnsafeRawBufferPointer) -> Bool {
        guard let header = AV1.sequenceHeaderOBU(in: bytes) else { return false }
        guard av1SequenceHeader != header else { return false }
        av1SequenceHeader = header
        return true
    }

    /// The format description these sets describe, or nil while the set is
    /// short one. HEVC needs a VPS on top of the SPS and PPS H.264 needs, and
    /// an IDR whose VPS packet was lost is an IDR that cannot be decoded.
    func makeFormatDescription(codec: VideoCodec) -> CMVideoFormatDescription? {
        // The constructor is chosen by family alone: the same AVCC/HVCC path
        // builds an 8-bit and a 10-bit HEVC description, since bit depth lives
        // in the SPS the sets already carry. AV1 builds from its sequence
        // header OBU instead, which is why it is a branch of its own.
        switch codec.family {
        case .av1:
            guard let av1SequenceHeader else { return nil }
            return AV1.formatDescription(codec: codec, sequenceHeaderOBU: av1SequenceHeader)
        case .h264:
            guard let sps, let pps else { return nil }
            return Self.build([sps, pps]) { pointers, sizes, count, description in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: description)
            }
        case .hevc:
            guard let vps, let sps, let pps else { return nil }
            return Self.build([vps, sps, pps]) { pointers, sizes, count, description in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: description)
            }
        }
    }

    // MARK: - Private

    /// Runs `create` with the sets exposed as the parallel pointer and size
    /// arrays the CoreMedia constructors take.
    ///
    /// The sets are flattened into one buffer so the pointers can be handed
    /// over as an array rather than through as many nested `withUnsafeBytes`
    /// scopes as there are sets. That is a copy of a few dozen bytes, and it
    /// only happens when the parameter sets change.
    private static func build(
        _ sets: [[UInt8]],
        _ create: (UnsafePointer<UnsafePointer<UInt8>>,
                   UnsafePointer<Int>,
                   Int,
                   UnsafeMutablePointer<CMVideoFormatDescription?>) -> OSStatus
    ) -> CMVideoFormatDescription? {
        let flattened = Array(sets.joined())
        let sizes = sets.map(\.count)
        var description: CMVideoFormatDescription?

        let status = flattened.withUnsafeBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kCMFormatDescriptionBridgeError_InvalidParameter }
            var pointers: [UnsafePointer<UInt8>] = []
            pointers.reserveCapacity(sizes.count)
            var offset = 0
            for size in sizes {
                pointers.append(base + offset)
                offset += size
            }
            return pointers.withUnsafeBufferPointer { pointers in
                sizes.withUnsafeBufferPointer { sizes in
                    withUnsafeMutablePointer(to: &description) { description in
                        create(pointers.baseAddress!, sizes.baseAddress!, sets.count, description)
                    }
                }
            }
        }
        return status == noErr ? description : nil
    }
}
