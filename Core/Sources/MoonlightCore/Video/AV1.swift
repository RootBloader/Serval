import CoreMedia
import Foundation

/// AV1's route to a CoreMedia format description.
///
/// H.264 and HEVC carry their codec configuration as separate SPS/PPS/VPS NAL
/// units the C core hands over pre-split, and CoreMedia has a constructor that
/// takes those units directly. AV1 has neither: its configuration is a
/// *sequence header OBU* that arrives inside the picture data of a key frame,
/// and CoreMedia's only AV1 entry point is ``CMVideoFormatDescriptionCreate``
/// with an `av1C` configuration-record atom. So this type does the two things
/// the NAL path gets for free: it finds the sequence header in the OBU stream,
/// and it turns that header into the `av1C` box CoreMedia wants.
///
/// The picture data itself needs no conversion. AV1 is delivered as the
/// low-overhead bitstream format (a temporal unit of size-delimited OBUs),
/// which is exactly what VideoToolbox decodes, so the renderer copies a frame's
/// OBUs into the sample buffer verbatim rather than rewriting them the way the
/// AVCC/HVCC path rewrites Annex B.
enum AV1 {
    /// `OBU_SEQUENCE_HEADER`, the one OBU type that carries codec configuration.
    private static let sequenceHeaderType: UInt8 = 1

    /// The sequence header OBU in a frame's OBU stream, or nil when the frame
    /// carries none, which is every frame that is not a key frame.
    ///
    /// Returns the whole OBU, header byte and size field included, because that
    /// is what an `av1C` configuration record embeds. `bytes` is one frame's
    /// picture data laid out contiguously; the renderer has already copied the
    /// frame into the sample buffer's own memory, so the scan reads that rather
    /// than allocating. Only the sequence header, tens of bytes, is copied out.
    static func sequenceHeaderOBU(in bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        var index = 0
        let count = bytes.count
        while index < count {
            let obuStart = index
            let header = bytes[index]
            index += 1
            // The forbidden bit is always zero; anything else means this is not
            // an OBU stream and guessing past it corrupts the scan.
            guard header & 0x80 == 0 else { return nil }
            let type = (header >> 3) & 0x0F
            let hasExtension = header & 0x04 != 0
            let hasSizeField = header & 0x02 != 0
            if hasExtension {
                guard index < count else { return nil }
                index += 1
            }
            let payloadSize: Int
            if hasSizeField {
                guard let leb = readLEB128(bytes, at: index) else { return nil }
                index += leb.bytesRead
                payloadSize = leb.value
            } else {
                // A sizeless OBU runs to the end of the temporal unit, so
                // nothing can follow it.
                payloadSize = count - index
            }
            guard payloadSize >= 0, index + payloadSize <= count else { return nil }
            if type == sequenceHeaderType {
                return Array(UnsafeRawBufferPointer(rebasing: bytes[obuStart..<index + payloadSize]))
            }
            index += payloadSize
        }
        return nil
    }

    /// The CoreMedia format description for a stream whose sequence header is
    /// `sequenceHeaderOBU`, or nil when the header does not parse.
    ///
    /// The `av1C` record's colour fields (bit depth, chroma) come from the
    /// negotiated ``VideoCodec`` rather than from re-parsing `color_config`,
    /// because negotiation already fixed them: a Main10 stream is 10-bit 4:2:0
    /// by definition. The record still embeds the full sequence header as its
    /// configuration OBU, which is the authoritative copy VideoToolbox reads, so
    /// the two cannot disagree. Profile, level, tier and the frame dimensions
    /// are read from the header, because those it does not otherwise know.
    static func formatDescription(codec: VideoCodec,
                                  sequenceHeaderOBU: [UInt8]) -> CMVideoFormatDescription? {
        guard let header = SequenceHeader(obu: sequenceHeaderOBU) else { return nil }
        let av1C = header.configurationRecord(codec: codec, sequenceHeaderOBU: sequenceHeaderOBU)
        let atoms = ["av1C" as CFString: av1C as CFData] as CFDictionary
        let extensions = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms
        ] as CFDictionary

        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_AV1,
            width: Int32(clamping: header.width),
            height: Int32(clamping: header.height),
            extensions: extensions,
            formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    // MARK: - LEB128

    /// One unsigned LEB128 value and the number of bytes it occupied, or nil
    /// when the stream ends mid-value. AV1 caps these at eight bytes.
    static func readLEB128(_ bytes: UnsafeRawBufferPointer, at start: Int) -> (value: Int, bytesRead: Int)? {
        var value = 0
        var index = start
        for shift in stride(from: 0, to: 8 * 7, by: 7) {
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            index += 1
            value |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                return (value, index - start)
            }
        }
        return nil
    }
}

// MARK: - Sequence header

/// The parts of an AV1 sequence header that an `av1C` record and a format
/// description need: the operating point that decides profile, level and tier,
/// and the maximum frame size.
///
/// The parse stops at the frame dimensions and never reaches `color_config`,
/// because the negotiated codec already fixes bit depth and chroma. What it does
/// read it reads exactly, including the operating-points loop with its optional
/// timing, decoder-model and display-delay members, so a header that carries
/// them still lands on the right bits for the size fields that follow.
struct SequenceHeader {
    var profile: Int
    var levelIdx0: Int
    var tier0: Int
    var width: Int
    var height: Int

    /// Parses the fields above out of a sequence header OBU, or fails when the
    /// OBU is truncated. `obu` includes the OBU header byte and size field,
    /// which are skipped to reach the payload the bit syntax describes.
    init?(obu: [UInt8]) {
        guard let first = obu.first else { return nil }
        var payloadStart = 1
        if first & 0x04 != 0 { payloadStart += 1 }  // obu_extension_flag
        if first & 0x02 != 0 {                      // obu_has_size_field
            while true {
                guard payloadStart < obu.count else { return nil }
                let byte = obu[payloadStart]
                payloadStart += 1
                if byte & 0x80 == 0 { break }
            }
        }
        guard payloadStart <= obu.count else { return nil }

        var reader = BitReader(Array(obu[payloadStart...]))

        let profile = reader.f(3)
        _ = reader.f(1)  // still_picture
        let reducedStillPicture = reader.f(1)

        var levelIdx0 = 0
        var tier0 = 0
        if reducedStillPicture == 1 {
            levelIdx0 = reader.f(5)
        } else {
            var decoderModelInfoPresent = false
            var bufferDelayLengthMinus1 = 0
            let timingInfoPresent = reader.f(1)
            if timingInfoPresent == 1 {
                _ = reader.f(32)  // num_units_in_display_tick
                _ = reader.f(32)  // time_scale
                if reader.f(1) == 1 {   // equal_picture_interval
                    _ = reader.uvlc()   // num_ticks_per_picture_minus_1
                }
                decoderModelInfoPresent = reader.f(1) == 1
                if decoderModelInfoPresent {
                    bufferDelayLengthMinus1 = reader.f(5)
                    _ = reader.f(32)  // num_units_in_decoding_tick
                    _ = reader.f(5)   // buffer_removal_time_length_minus_1
                    _ = reader.f(5)   // frame_presentation_time_length_minus_1
                }
            }
            let initialDisplayDelayPresent = reader.f(1)
            let operatingPointsCountMinus1 = reader.f(5)
            for point in 0...operatingPointsCountMinus1 {
                _ = reader.f(12)  // operating_point_idc
                let levelIdx = reader.f(5)
                var tier = 0
                if levelIdx > 7 { tier = reader.f(1) }
                if decoderModelInfoPresent, reader.f(1) == 1 {
                    let bits = bufferDelayLengthMinus1 + 1
                    _ = reader.f(bits)  // decoder_buffer_delay
                    _ = reader.f(bits)  // encoder_buffer_delay
                    _ = reader.f(1)     // low_delay_mode_flag
                }
                if initialDisplayDelayPresent == 1, reader.f(1) == 1 {
                    _ = reader.f(4)     // initial_display_delay_minus_1
                }
                if point == 0 {
                    levelIdx0 = levelIdx
                    tier0 = tier
                }
            }
        }

        let frameWidthBits = reader.f(4) + 1
        let frameHeightBits = reader.f(4) + 1
        let maxFrameWidthMinus1 = reader.f(frameWidthBits)
        let maxFrameHeightMinus1 = reader.f(frameHeightBits)

        guard reader.isValid else { return nil }

        self.profile = profile
        self.levelIdx0 = levelIdx0
        self.tier0 = tier0
        self.width = maxFrameWidthMinus1 + 1
        self.height = maxFrameHeightMinus1 + 1
    }

    /// The `av1C` configuration record (ISOBMFF `AV1CodecConfigurationRecord`):
    /// four bytes of fields the AV1 spec pins, then the sequence header OBU as
    /// the configuration OBU.
    func configurationRecord(codec: VideoCodec, sequenceHeaderOBU: [UInt8]) -> Data {
        let highBitdepth = codec.bitDepth >= 10 ? 1 : 0
        // Serval never negotiates 12-bit, monochrome, or a non-default chroma
        // sample position; the profiles it asks for are 8- or 10-bit 4:2:0
        // (Main) and 4:4:4 (High).
        let (subsamplingX, subsamplingY) = codec.chroma == .yuv444 ? (0, 0) : (1, 1)

        var data = Data(capacity: 4 + sequenceHeaderOBU.count)
        // marker (1) = 1, version (7) = 1.
        data.append(0x81)
        // seq_profile (3), seq_level_idx_0 (5).
        data.append(UInt8((profile & 0x07) << 5 | (levelIdx0 & 0x1F)))
        // seq_tier_0 (1), high_bitdepth (1), twelve_bit (1), monochrome (1),
        // chroma_subsampling_x (1), chroma_subsampling_y (1),
        // chroma_sample_position (2).
        data.append(UInt8((tier0 & 1) << 7
                          | highBitdepth << 6
                          | subsamplingX << 3
                          | subsamplingY << 2))
        // reserved (3) = 0, initial_presentation_delay_present (1) = 0,
        // reserved/initial_presentation_delay_minus_one (4) = 0.
        data.append(0x00)
        data.append(contentsOf: sequenceHeaderOBU)
        return data
    }
}

/// A big-endian, MSB-first bit reader over a byte buffer.
///
/// AV1's `f(n)` reads bits most-significant first within each byte. Reading past
/// the end sets ``isValid`` false and yields zero, so a truncated header fails
/// the parse rather than reading adjacent memory or trapping.
private struct BitReader {
    private let bytes: [UInt8]
    private var bitPosition = 0
    private(set) var isValid = true

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    mutating func f(_ count: Int) -> Int {
        var result = 0
        for _ in 0..<count {
            let byteIndex = bitPosition >> 3
            guard byteIndex < bytes.count else {
                isValid = false
                return result
            }
            let bit = (Int(bytes[byteIndex]) >> (7 - (bitPosition & 7))) & 1
            result = result << 1 | bit
            bitPosition += 1
        }
        return result
    }

    /// Unsigned variable-length code: a run of zero bits, a one, then that many
    /// value bits. The 32-bit ceiling is the spec's, and it also stops a
    /// malformed all-zero run from looping.
    mutating func uvlc() -> Int {
        var leadingZeros = 0
        while true {
            if f(1) == 1 { break }
            if !isValid { return 0 }
            leadingZeros += 1
            if leadingZeros >= 32 {
                isValid = false
                return 0
            }
        }
        guard leadingZeros > 0 else { return 0 }
        return f(leadingZeros) + (1 << leadingZeros) - 1
    }
}
