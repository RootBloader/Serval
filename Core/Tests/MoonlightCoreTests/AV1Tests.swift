import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import MoonlightCore

// AV1's route from an OBU stream to a CoreMedia format description, without a
// host and without hardware. Hardware AV1 decode is an M3-and-later capability,
// so the decode itself cannot run here; what these tests pin is the part that is
// pure bytes: finding the sequence header, parsing it, and turning it into the
// `av1C` box VideoToolbox needs.

// MARK: - Test vector

private func bytes(_ hex: String) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        result.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return result
}

/// A hand-built AV1 sequence header OBU for a 1920x1080, profile-0, 8-bit 4:2:0
/// stream at `seq_level_idx 0`, `seq_tier 0`.
///
/// Constructed field by field from the AV1 spec (section 5.5), so the assertions
/// below check the parser against a bitstream whose every field is known rather
/// than against the parser's own output. `0A` is the OBU header (type 1,
/// has_size_field), `0B` is the leb128 length (11), and the eleven payload bytes
/// encode, most-significant bit first:
///
///   seq_profile=0, still_picture=0, reduced_still_picture_header=0,
///   timing_info_present=0, initial_display_delay_present=0,
///   operating_points_cnt_minus_1=0, operating_point_idc=0, seq_level_idx[0]=0
///   (so no seq_tier), frame_width_bits_minus_1=10, frame_height_bits_minus_1=10,
///   max_frame_width_minus_1=1919, max_frame_height_minus_1=1079, then the
///   remaining flags this parser does not read.
private let sequenceHeaderOBU = bytes("0A0B00000005577F86EE13CC02")

/// The `av1C` header the record builder must produce for that stream: marker and
/// version (`0x81`), seq_profile 0 with seq_level_idx 0 (`0x00`), then
/// tier 0 / 8-bit / not-monochrome / 4:2:0 (`0x0C`), then a zero delay byte. The
/// `81 xx 0C 00` shape is the well-known signature of an 8-bit 4:2:0 profile-0
/// av1C, which is the external check on the byte layout.
private let av1CHeaderMain8 = bytes("81000C00")

private func withRawBytes<Result>(_ array: [UInt8], _ body: (UnsafeRawBufferPointer) -> Result) -> Result {
    array.withUnsafeBytes { body($0) }
}

// MARK: - OBU stream

@Suite struct AV1OBUTests {
    @Test func theSequenceHeaderIsFoundAmongTheOtherObus() {
        // A key frame's temporal unit: temporal delimiter (type 2, empty),
        // then the sequence header, then a frame OBU (type 6).
        let temporalDelimiter = bytes("1200")
        let frame = bytes("3203AABBCC")
        let temporalUnit = temporalDelimiter + sequenceHeaderOBU + frame

        let found = withRawBytes(temporalUnit) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == sequenceHeaderOBU)
    }

    @Test func anInterFrameCarriesNoSequenceHeader() {
        // A temporal delimiter and a frame OBU, no sequence header: the held one
        // must stand, which the scanner signals by returning nil.
        let interFrame = bytes("1200") + bytes("3203AABBCC")
        let found = withRawBytes(interFrame) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == nil)
    }

    @Test func aTruncatedObuStreamDoesNotReadPastItsEnd() {
        // An OBU whose size field claims more bytes than are present.
        let truncated = bytes("0A20AABB")
        let found = withRawBytes(truncated) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == nil)
    }

    @Test func anObuWithTheForbiddenBitSetIsNotAnObuStream() {
        let found = withRawBytes(bytes("8A00")) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == nil)
    }

    @Test func anExtensionFlagWithNoExtensionByteStopsTheScan() {
        // Type 1 with the extension and size flags set, then the buffer ends.
        let found = withRawBytes(bytes("0E")) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == nil)
    }

    @Test func anObuSizeAtTheLebLimitIsRefusedNotWrapped() {
        // Eight bytes of leb128 can claim 2^56 - 1, far past the two bytes
        // left. The scan has to refuse that, not trap or wrap into range.
        let claimsEverything = bytes("0A" + "FFFFFFFFFFFFFF7F" + "AABB")
        let found = withRawBytes(claimsEverything) { AV1.sequenceHeaderOBU(in: $0) }
        #expect(found == nil)
    }

    @Test func aLeb128PastEightBytesIsRefused() {
        let ninth = bytes("808080808080808001")
        let tooLong = withRawBytes(ninth) { AV1.readLEB128($0, at: 0) }
        #expect(tooLong == nil)
        // And one that ends mid-value.
        let cutShort = bytes("8080")
        let truncated = withRawBytes(cutShort) { AV1.readLEB128($0, at: 0) }
        #expect(truncated == nil)
    }

    @Test func leb128ReadsMultiByteValues() {
        // 0x81 0x01 is 129 across two bytes; the low seven bits then the next.
        let encoded = bytes("8101")
        let decoded = withRawBytes(encoded) { AV1.readLEB128($0, at: 0) }
        #expect(decoded?.value == 129)
        #expect(decoded?.bytesRead == 2)
    }
}

// MARK: - Sequence header parse

@Suite struct AV1SequenceHeaderTests {
    @Test func theHeaderParsesToItsProfileLevelAndSize() throws {
        let header = try #require(SequenceHeader(obu: sequenceHeaderOBU))
        #expect(header.profile == 0)
        #expect(header.levelIdx0 == 0)
        #expect(header.tier0 == 0)
        #expect(header.width == 1920)
        #expect(header.height == 1080)
    }

    @Test func aTruncatedHeaderFailsToParse() {
        // The OBU header and size promise a payload the bytes do not contain.
        #expect(SequenceHeader(obu: bytes("0A0B00")) == nil)
        #expect(SequenceHeader(obu: []) == nil)
    }

    @Test func theConfigurationRecordMatchesTheKnownAv1CForMain8() throws {
        let header = try #require(SequenceHeader(obu: sequenceHeaderOBU))
        let record = header.configurationRecord(codec: .av1, sequenceHeaderOBU: sequenceHeaderOBU)
        // Four header bytes, then the sequence header OBU as the config OBU.
        #expect(Array(record) == av1CHeaderMain8 + sequenceHeaderOBU)
    }

    @Test func tenBitSetsTheHighBitdepthFlag() throws {
        let header = try #require(SequenceHeader(obu: sequenceHeaderOBU))
        let codec = try #require(VideoCodec(format: .av1Main10))
        let record = header.configurationRecord(codec: codec, sequenceHeaderOBU: sequenceHeaderOBU)
        // Byte 2 gains the high_bitdepth bit (0x40) over the 8-bit 0x0C.
        #expect(record[2] == 0x4C)
    }
}

// MARK: - Format description

@Suite struct AV1FormatDescriptionTests {
    @Test func theSequenceHeaderBecomesAnAv1FormatDescription() throws {
        let description = try #require(AV1.formatDescription(codec: .av1,
                                                             sequenceHeaderOBU: sequenceHeaderOBU))
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_AV1)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        #expect(dimensions.width == 1920)
        #expect(dimensions.height == 1080)

        // The av1C atom rides in the extensions, which is how VideoToolbox is
        // handed the sequence header.
        let extensions = CMFormatDescriptionGetExtensions(description) as? [CFString: Any]
        let atoms = extensions?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms]
            as? [CFString: Any]
        let av1C = atoms?["av1C" as CFString] as? Data
        #expect(av1C.map(Array.init) == av1CHeaderMain8 + sequenceHeaderOBU)
    }

    @Test func garbageDoesNotBecomeADescription() {
        #expect(AV1.formatDescription(codec: .av1, sequenceHeaderOBU: bytes("0A0B00")) == nil)
    }
}

// MARK: - Ingest

@Suite struct AV1IngestTests {
    private func ingest(_ frame: [UInt8], into sets: inout ParameterSets) -> Bool {
        withRawBytes(frame) { sets.ingestAV1SequenceHeader(in: $0) }
    }

    @Test func theFirstKeyFrameChangesAndRepeatsDoNot() {
        var sets = ParameterSets()
        let keyFrame = bytes("1200") + sequenceHeaderOBU + bytes("3203AABBCC")

        // The first key frame installs the sequence header; the next repeats it.
        #expect(ingest(keyFrame, into: &sets))
        #expect(!ingest(keyFrame, into: &sets))
        #expect(sets.av1SequenceHeader == sequenceHeaderOBU)
    }

    @Test func anInterFrameLeavesTheHeaderInPlace() {
        var sets = ParameterSets()
        let keyFrame = bytes("1200") + sequenceHeaderOBU + bytes("3203AABBCC")
        let interFrame = bytes("1200") + bytes("3203DDEEFF")

        #expect(ingest(keyFrame, into: &sets))
        // An inter frame carries no sequence header: no change, and the held one
        // survives so the P frames between key frames still have a description.
        #expect(!ingest(interFrame, into: &sets))
        #expect(sets.av1SequenceHeader == sequenceHeaderOBU)
    }

    @Test func theCodecBuildsADescriptionFromTheIngestedHeader() throws {
        var sets = ParameterSets()
        let keyFrame = bytes("1200") + sequenceHeaderOBU + bytes("3203AABBCC")
        #expect(ingest(keyFrame, into: &sets))
        let description = try #require(sets.makeFormatDescription(codec: .av1))
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_AV1)
    }
}
