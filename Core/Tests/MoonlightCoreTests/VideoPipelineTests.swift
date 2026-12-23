import CoreMedia
import CMoonlight
import CoreVideo
import Foundation
import Synchronization
import Testing
import VideoToolbox
@testable import MoonlightCore

// The video pipeline without a host and without a stream. The bitstream below
// is real: an H.264 and an HEVC keyframe of a 128x128 test pattern, produced by
// VideoToolbox's own encoders and pasted in as bytes, so the parameter sets are
// ones a decoder accepts and the picture data is one a decoder decodes. Small
// enough to read, real enough that a passing test means the path works.

// MARK: - Bitstream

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

/// A NAL unit with the four-byte start code the C core delivers it behind.
private func annexB(_ payload: [UInt8]) -> [UInt8] {
    [0x00, 0x00, 0x00, 0x01] + payload
}

private enum H264 {
    static let sps = bytes("2764000BAC5683047821D0")
    static let pps = bytes("28EE3CB0")
    static let sei = bytes(
        "06052D47564ADC5C4C433F94EFC5113CD143A80100000300010300000300010200030D40" +
        "0B00000300000300000300E60C03911D0180")
    static let slice = bytes(
        "25B8201FDE08E54CFF82B8EC078904C6187D738AD23DBC724D20D4A25B9FD5287F9F535C" +
        "FF23E819AFB2F2002866CDE38A5B79A459D215948C1B6DF110C3570EF16E740AD2BC6221" +
        "4EDEBCAD691D8F61669113F30B2AE3C779166C4CF81C0B5CB90566479A9251BF25BB8F0A" +
        "8C5D8F7C85278BABD0AA3D885C6A1605AC27B5D1CE89FF6E4E86BE577C4AA31D1CAADE79" +
        "033029EB181A11C2BAECC941DE31C8E3AA3010E5BCC57946D411A93A5CFAA0EFA48A9445" +
        "488A8C5852152B5F6D7DD14DB557129BE8EAA3BAD8AF87815E5FC10013F894BFA60A145F" +
        "550700DA4010F279CF50E4BEB7CABBA2201E837E7C1CCD4A2FE00CB076DB8D750B5EF3A7" +
        "01DB411072826221D249F3074F9AA61D76AD01EFC0E8AA012B1CA8B98AA18734380DCA74" +
        "BDB10DF921F0AEC5CAE721490F5BBFC15ADB54B48EA8")
}

private enum HEVC {
    static let vps = bytes("40010C01FFFF016000000300B0000003000003003C170240")
    static let sps = bytes("420101016000000300B0000003000003003CA0142020708F8817B916452FFCB9FC4FE880")
    static let pps = bytes("4401C072F05324")
    static let sei = bytes(
        "4E01053247564ADC5C4C433F94EFC5113CD143A80100000300010300000300010200030D" +
        "400B00000300000300000300F00C03911D010DFFFFFFFF80")
    static let slice = bytes(
        "2801AF290F8ABD38EBD9997FFF4C1F4CE146FD443EC68AB7D800F60AF57957BFFB4E6F97" +
        "FFE620E21065717FFC3780787FF86D170E22EEFF992B1327F2A9C7F4D990FE2719FDAFEF" +
        "6ED8C4D4A7E1422880F7DE4A8C5CC3F67BB210FF42AB0D26A7F75C414D7687318C637A58" +
        "C4787D8D5BEE577049F8217749784157C2B73C1B5079F5199B4EFCD0F08E1B5FBCC76309" +
        "B5F932009C9BDF5335AAE7933EBACF43DEBE991ECDF2CE1F3222FBE807097B4665C320BF" +
        "A9EFEDA3E836BA9961FC88E8C6565B0BDD3FE831A81412A3F577D9A86F1AF9495E8718C5" +
        "F7D004CDFAD86375427CBB0D0A557DC42F08BAFE84AC251E05D3F447BDD8FA4A7CBD6EFC" +
        "D35BFDB084B17B466991445FA001FCCBD233FD2A69F74FFF7588BC150B57AC7E005FA26F" +
        "98578209116F3BA121047A7E2104ACBDA32E2FED3D6393E42BFCAFBFAC4AFC825900FA16" +
        "56E3FDF52BD94EBDEB3B547B7FE311C547A845BC8EF3F74FA45DF9E7D4F5DEBE6643BD62" +
        "8D")
}

// MARK: - Helpers

/// Runs `body` with `entries` presented the way the C core presents them: raw
/// memory that belongs to somebody else and is gone the moment `body` returns.
private func withVideoBuffers(_ entries: [(type: VideoBufferType, bytes: [UInt8])],
                              _ body: ([VideoBuffer]) -> Void) {
    var allocations: [UnsafeMutableRawBufferPointer] = []
    defer { allocations.forEach { $0.deallocate() } }

    var buffers: [VideoBuffer] = []
    for entry in entries {
        let allocation = UnsafeMutableRawBufferPointer.allocate(byteCount: max(entry.bytes.count, 1),
                                                                alignment: 1)
        entry.bytes.withUnsafeBytes { allocation.copyMemory(from: $0) }
        allocations.append(allocation)
        buffers.append(VideoBuffer(type: entry.type,
                                   bytes: UnsafeRawBufferPointer(start: allocation.baseAddress,
                                                                 count: entry.bytes.count)))
    }
    body(buffers)
}

/// The whole Annex B conversion, as the renderer runs it but into an array.
private func lengthPrefixed(_ chunks: [[UInt8]]) -> [UInt8] {
    var allocations: [UnsafeMutableRawBufferPointer] = []
    defer { allocations.forEach { $0.deallocate() } }

    var raw: [UnsafeRawBufferPointer] = []
    for chunk in chunks {
        let allocation = UnsafeMutableRawBufferPointer.allocate(byteCount: max(chunk.count, 1),
                                                                alignment: 1)
        chunk.withUnsafeBytes { allocation.copyMemory(from: $0) }
        allocations.append(allocation)
        raw.append(UnsafeRawBufferPointer(start: allocation.baseAddress, count: chunk.count))
    }

    let units = AnnexB.nalUnits(in: raw)
    var output = [UInt8](repeating: 0, count: AnnexB.lengthPrefixedByteCount(of: units))
    output.withUnsafeMutableBytes { AnnexB.writeLengthPrefixed(units, from: raw, to: $0) }
    return output
}

private func ingest(_ sets: [(type: VideoBufferType, bytes: [UInt8])]) -> ParameterSets {
    var parameterSets = ParameterSets()
    withVideoBuffers(sets) { buffers in
        for buffer in buffers {
            _ = parameterSets.ingest(buffer.type, bytes: buffer.bytes)
        }
    }
    return parameterSets
}

// MARK: - Annex B

@Suite struct AnnexBTests {
    @Test func multipleNALUnitsBecomeLengthPrefixes() {
        // Two units, a four-byte start code then a three-byte one, which is
        // what an encoder that only pads the first unit produces.
        let input: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65, 0xAA, 0xBB,
                              0x00, 0x00, 0x01, 0x41, 0xCC, 0xDD]
        #expect(lengthPrefixed([input]) == [0x00, 0x00, 0x00, 0x03, 0x65, 0xAA, 0xBB,
                                            0x00, 0x00, 0x00, 0x03, 0x41, 0xCC, 0xDD])
    }

    @Test func aThreeByteStartCodeIsAStartCode() {
        let input: [UInt8] = [0x00, 0x00, 0x01, 0x67, 0x10, 0x20, 0x30]
        #expect(lengthPrefixed([input]) == [0x00, 0x00, 0x00, 0x04, 0x67, 0x10, 0x20, 0x30])
    }

    @Test func aUnitSplitAcrossBuffersIsStillOneUnit() {
        // The depacketizer hands over one buffer per received packet, so both a
        // unit and the start code after it can straddle the boundary.
        let first: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65, 0xAA, 0x00, 0x00]
        let second: [UInt8] = [0x01, 0x41, 0xBB, 0xCC]
        #expect(lengthPrefixed([first, second]) == [0x00, 0x00, 0x00, 0x02, 0x65, 0xAA,
                                                    0x00, 0x00, 0x00, 0x03, 0x41, 0xBB, 0xCC])
    }

    @Test func bytesBeforeTheFirstStartCodeBelongToNothing() {
        let input: [UInt8] = [0xDE, 0xAD, 0x00, 0x00, 0x00, 0x01, 0x41, 0x99]
        #expect(lengthPrefixed([input]) == [0x00, 0x00, 0x00, 0x02, 0x41, 0x99])
    }

    @Test func aBufferWithNoStartCodeProducesNothing() {
        #expect(lengthPrefixed([[0x41, 0x99, 0x00]]).isEmpty)
        #expect(lengthPrefixed([[]]).isEmpty)
    }

    @Test func zerosAfterTheLastUnitArePaddingNotPartOfIt() {
        // Nothing follows the last unit to absorb its trailing zeros as a start
        // code's leading bytes would, so the scan has to trim them itself.
        #expect(lengthPrefixed([[0x00, 0x00, 0x01, 0x65, 0xAA, 0x00, 0x00, 0x00]])
            == [0x00, 0x00, 0x00, 0x02, 0x65, 0xAA])
        // The same when the padding arrives in a later buffer.
        #expect(lengthPrefixed([[0x00, 0x00, 0x01, 0x65, 0xAA, 0x00], [0x00, 0x00]])
            == [0x00, 0x00, 0x00, 0x02, 0x65, 0xAA])
        // A start code followed only by zeros describes no unit at all.
        #expect(lengthPrefixed([[0x00, 0x00, 0x01, 0x00, 0x00]]).isEmpty)
    }
}

// MARK: - Parameter sets

@Suite struct VideoParameterSetTests {
    @Test func spsAndPpsCompleteAnH264Description() throws {
        let sets = ingest([(.sps, annexB(H264.sps)), (.pps, annexB(H264.pps))])
        let description = try #require(sets.makeFormatDescription(codec: .h264))
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_H264)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        #expect(dimensions.width == 128)
        #expect(dimensions.height == 128)
    }

    @Test func vpsSpsAndPpsCompleteAnHevcDescription() throws {
        let sets = ingest([(.vps, annexB(HEVC.vps)),
                           (.sps, annexB(HEVC.sps)),
                           (.pps, annexB(HEVC.pps))])
        let description = try #require(sets.makeFormatDescription(codec: .hevc))
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_HEVC)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        #expect(dimensions.width == 128)
        #expect(dimensions.height == 128)
    }

    @Test func anIncompleteSetProducesNoDescription() {
        // An IDR whose PPS packet was lost, and an HEVC IDR missing its VPS.
        #expect(ingest([(.sps, annexB(H264.sps))]).makeFormatDescription(codec: .h264) == nil)
        #expect(ingest([]).makeFormatDescription(codec: .h264) == nil)
        #expect(ingest([(.sps, annexB(HEVC.sps)), (.pps, annexB(HEVC.pps))])
            .makeFormatDescription(codec: .hevc) == nil)
    }

    @Test func paddingAfterAParameterSetIsNotPartOfIt() {
        var sets = ParameterSets()
        withVideoBuffers([(.sps, annexB(H264.sps) + [0x00, 0x00]), (.sps, annexB(H264.sps))]) { buffers in
            let padded = sets.ingest(.sps, bytes: buffers[0].bytes)
            #expect(padded)
            // Same payload once the padding is gone, so not a change.
            let unpadded = sets.ingest(.sps, bytes: buffers[1].bytes)
            #expect(!unpadded)
        }
    }

    @Test func repeatedParameterSetsDoNotLookLikeAChange() {
        var sets = ParameterSets()
        withVideoBuffers([(.sps, annexB(H264.sps)), (.sps, annexB(H264.sps))]) { buffers in
            // Every IDR repeats them; only the first arrival is a change.
            let first = sets.ingest(.sps, bytes: buffers[0].bytes)
            let second = sets.ingest(.sps, bytes: buffers[1].bytes)
            #expect(first)
            #expect(!second)
        }
    }
}

// MARK: - Renderer


/// Frame timing for a test. The values matter only where a test says so; what
/// the renderer needs is a well-formed struct.
private func timing(frame: Int, presentationUs: UInt64) -> VideoFrameTiming {
    VideoFrameTiming(frameNumber: frame,
                     receiveTimeUs: LiGetMicroseconds(),
                     enqueueTimeUs: LiGetMicroseconds(),
                     presentationTimeUs: presentationUs,
                     rtpTimestamp: UInt32(truncatingIfNeeded: presentationUs * 90 / 1000),
                     hostProcessingMilliseconds: 4)
}

@Suite @MainActor struct VideoToolboxRendererTests {
    @Test func negotiatedDimensionsFollowHostSetupAndClearOnCleanup() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.negotiatedDimensions == nil)
        #expect(renderer.setup(format: .h264, width: 1920, height: 1200, refreshRate: 60))
        #expect(renderer.negotiatedDimensions == .init(width: 1920, height: 1200))
        renderer.cleanup()
        #expect(renderer.negotiatedDimensions == nil)
    }

    @Test func onlyAGoneSessionIsRebuiltAndABadFrameIsNot() {
        let gone: [OSStatus] = [kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr,
                                kVTVideoDecoderRemovedErr, kVTSessionMalfunctionErr,
                                kVTVideoDecoderCallbackMessagingErr]
        for status in gone {
            #expect(VideoToolboxRenderer.isSessionFatal(status))
        }
        // Bad data and a missing reference are repaired by the next IDR on the
        // same session; tearing it down for them would cost a rebuild per hit.
        let frameLevel: [OSStatus] = [noErr, kVTVideoDecoderBadDataErr,
                                      kVTVideoDecoderReferenceMissingErr,
                                      kVTVideoDecoderUnsupportedDataFormatErr]
        for status in frameLevel {
            #expect(!VideoToolboxRenderer.isSessionFatal(status))
        }
    }

    @Test func submitBeforeSetupReturnsFalse() {
        let renderer = VideoToolboxRenderer()
        withVideoBuffers([(.picture, annexB([0x41, 0xAA]))]) { buffers in
            #expect(!renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 0)))
        }
        #expect(renderer.statistics.framesSubmitted == 1)
        #expect(renderer.statistics.framesDropped == 1)
        #expect(renderer.statistics.framesDecoded == 0)
    }

    @Test func theLayersExpectedDynamicRangeIsTheSessionsDepthAndNothingElse() {
        let renderer = VideoToolboxRenderer()
        // A 10-bit negotiated format means HDR was requested: the negotiation
        // strips every 10-bit profile when it was not, so depth and HDR are
        // the same fact by the time setup sees a format.
        #expect(renderer.setup(format: .h265Main10, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.layerExpectedExtendedRange)

        // Frames do not move the expected session range. The display layer is
        // left to derive its actual range from each buffer's color space.
        withVideoBuffers([(.picture, annexB([0x41, 0xAA]))]) { buffers in
            _ = renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 0))
        }
        #expect(renderer.layerExpectedExtendedRange)

        // An 8-bit session cannot carry HDR, so standard range is expected.
        #expect(renderer.setup(format: .h265, width: 1920, height: 1080, refreshRate: 60))
        #expect(!renderer.layerExpectedExtendedRange)

        // Ending the stream clears the expectation with the rest of its state.
        #expect(renderer.setup(format: .h265Main10, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.layerExpectedExtendedRange)
        renderer.cleanup()
        #expect(!renderer.layerExpectedExtendedRange)
    }

    @Test func setupRefusesWhatItCannotDecode() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h264, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .h265, width: 1920, height: 1080, refreshRate: 60))
        // 10-bit HEVC is accepted.
        #expect(renderer.setup(format: .h265Main10, width: 1920, height: 1080, refreshRate: 60))
        // AV1 is accepted structurally. Whether a session then builds is the
        // hardware's business, checked at decode.
        #expect(renderer.setup(format: .av1Main8, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .av1Main10, width: 1920, height: 1080, refreshRate: 60))
        // Every 4:4:4 profile is accepted structurally, the same as AV1.
        // Whether the session then decodes 4:4:4 is the hardware's business.
        #expect(renderer.setup(format: .h264High8_444, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .h265Rext8_444, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .h265Rext10_444, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .av1High8_444, width: 1920, height: 1080, refreshRate: 60))
        #expect(renderer.setup(format: .av1High10_444, width: 1920, height: 1080, refreshRate: 60))
        // A format that is not a single negotiated bit is still refused.
        #expect(!renderer.setup(format: [.h264, .h265], width: 1920, height: 1080, refreshRate: 60))
        #expect(!renderer.setup(format: .h264, width: 0, height: 0, refreshRate: 60))
    }

    @Test func aFrameBeforeTheFirstIdrAsksForAnIdr() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        // A P-frame with no parameter sets behind it: nothing to decode against.
        withVideoBuffers([(.picture, annexB(H264.slice))]) { buffers in
            #expect(!renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 0)))
        }
        #expect(renderer.statistics.framesDropped == 1)
        renderer.cleanup()
    }

    @Test func anH264IdrDecodesAndIsPresented() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        withVideoBuffers([(.sps, annexB(H264.sps)),
                          (.pps, annexB(H264.pps)),
                          (.picture, annexB(H264.sei) + annexB(H264.slice))]) { buffers in
            #expect(renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 16)))
        }
        // Decode is asynchronous now; the counters settle when the output
        // callback has run, which drain waits for.
        renderer.drain()
        let statistics = renderer.statistics
        #expect(statistics.framesSubmitted == 1)
        #expect(statistics.framesDecoded == 1)
        #expect(statistics.framesDropped == 0)
        #expect(statistics.lastDecodeDuration > .zero)
        renderer.stop()
        renderer.cleanup()
    }

    @Test func firstFramePresentationIsReportedOncePerStart() {
        let renderer = VideoToolboxRenderer()
        let reports = Mutex(0)
        renderer.setFirstFramePresentedHandler {
            reports.withLock { $0 += 1 }
        }
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))

        let idr: [(type: VideoBufferType, bytes: [UInt8])] = [
            (.sps, annexB(H264.sps)),
            (.pps, annexB(H264.pps)),
            (.picture, annexB(H264.sei) + annexB(H264.slice))
        ]

        renderer.start()
        for frame in 1...2 {
            withVideoBuffers(idr) { buffers in
                #expect(renderer.submit(
                    units: buffers,
                    timing: timing(frame: frame, presentationUs: UInt64(frame) * 16)))
            }
        }
        renderer.drain()
        #expect(renderer.hasPresentedFrameInCurrentSession)
        #expect(reports.withLock { $0 } == 1)

        renderer.stop()
        renderer.start()
        #expect(!renderer.hasPresentedFrameInCurrentSession)
        withVideoBuffers(idr) { buffers in
            #expect(renderer.submit(units: buffers,
                                    timing: timing(frame: 3, presentationUs: 48)))
        }
        renderer.drain()
        #expect(reports.withLock { $0 } == 2)
        renderer.cleanup()
    }

    @Test func anHevcIdrDecodesAndIsPresented() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h265, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        withVideoBuffers([(.vps, annexB(HEVC.vps)),
                          (.sps, annexB(HEVC.sps)),
                          (.pps, annexB(HEVC.pps)),
                          (.picture, annexB(HEVC.sei) + annexB(HEVC.slice))]) { buffers in
            #expect(renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 16)))
        }
        renderer.drain()
        #expect(renderer.statistics.framesDecoded == 1)
        renderer.cleanup()
    }

    /// Only a 10-bit stream can carry HDR, and only one that asked for exact
    /// HDR leaves the video layer.
    @Test(arguments: [(VideoFormat.h265Main10, true, true), (.h265Main10, false, false), (.h265, true, false)])
    func exactHDRShowsFramesOnItsOwnLayer(format: VideoFormat, exactHDR: Bool, usesExact: Bool) throws {
        let renderer = VideoToolboxRenderer(exactHDR: exactHDR)
        let exact = try #require(renderer.displayLayer as? StreamLayer).exact
        #expect(renderer.setup(format: format, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        withVideoBuffers([(.vps, annexB(HEVC.vps)),
                          (.sps, annexB(HEVC.sps)),
                          (.pps, annexB(HEVC.pps)),
                          (.picture, annexB(HEVC.sei) + annexB(HEVC.slice))]) { buffers in
            #expect(renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 16)))
        }
        renderer.drain()
        #expect(renderer.statistics.framesDecoded == 1)
        #expect(exact.isHidden == !usesExact)
        #expect((exact.contents != nil) == usesExact)
        renderer.cleanup()
    }

    @Test func aCorruptFrameAsksForAnIdr() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        withVideoBuffers([(.sps, annexB(H264.sps)),
                          (.pps, annexB(H264.pps)),
                          (.picture, annexB(H264.sei) + annexB(H264.slice))]) { buffers in
            #expect(renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 0)))
        }

        // A slice header the decoder cannot make sense of. With asynchronous
        // decode the failure surfaces in the output callback after this call
        // returns, so the refusal the bridge turns into DR_NEED_IDR lands on
        // the NEXT submit: one frame later than the synchronous pipeline, and
        // the same recovery.
        let corrupt = annexB([0x21] + [UInt8](repeating: 0xFF, count: 96))
        withVideoBuffers([(.picture, corrupt)]) { buffers in
            _ = renderer.submit(units: buffers, timing: timing(frame: 2, presentationUs: 16))
        }
        renderer.drain()
        // The pipeline has reported the failure; a perfectly good frame is now
        // refused once so the host sends an IDR.
        withVideoBuffers([(.sps, annexB(H264.sps)),
                          (.pps, annexB(H264.pps)),
                          (.picture, annexB(H264.sei) + annexB(H264.slice))]) { buffers in
            #expect(!renderer.submit(units: buffers, timing: timing(frame: 3, presentationUs: 32)))
        }
        renderer.drain()
        #expect(renderer.statistics.framesDropped == 2)
        renderer.cleanup()
    }

    @Test func countersMoveAsFramesAreSubmitted() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.statistics == VideoStatistics())
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))
        renderer.start()

        let idr: [(type: VideoBufferType, bytes: [UInt8])] = [
            (.sps, annexB(H264.sps)),
            (.pps, annexB(H264.pps)),
            (.picture, annexB(H264.sei) + annexB(H264.slice))
        ]
        for frame in 0..<3 {
            withVideoBuffers(idr) { buffers in
                #expect(renderer.submit(units: buffers, timing: timing(frame: frame, presentationUs: UInt64(frame) * 16_000)))
            }
        }
        // One undecodable frame on the end, so submitted and decoded part ways.
        withVideoBuffers([(.picture, [0x41, 0xAA])]) { buffers in
            #expect(!renderer.submit(units: buffers, timing: timing(frame: 3, presentationUs: 48)))
        }

        renderer.drain()
        let statistics = renderer.statistics
        #expect(statistics.framesSubmitted == 4)
        #expect(statistics.framesDecoded == 3)
        #expect(statistics.framesDropped == 1)
        // The window opened with the session, so its delta matches the total,
        // and the pipeline was at least one deep while each frame decoded.
        #expect(statistics.framesDroppedInWindow == 1)
        #expect(statistics.worstInFlightFrames >= 1)

        // The instant read reports the same counters, drained back to empty,
        // without opening a new window.
        let instant = renderer.instant
        #expect(instant.framesSubmitted == 4)
        #expect(instant.framesDecoded == 3)
        #expect(instant.inFlightFrames == 0)
        #expect(renderer.statistics.worstInFlightFrames >= 1)
        renderer.cleanup()
    }

    @Test func beginningAWindowKeepsTheCumulativeCountersAndResetsTheMaxima() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.setup(format: .h264, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        withVideoBuffers([(.sps, annexB(H264.sps)),
                          (.pps, annexB(H264.pps)),
                          (.picture, annexB(H264.sei) + annexB(H264.slice))]) { buffers in
            #expect(renderer.submit(units: buffers, timing: timing(frame: 1, presentationUs: 16)))
        }
        renderer.drain()
        let before = renderer.statistics
        #expect(before.worstInFlightFrames >= 1)
        #expect(before.worstClientMilliseconds > 0)
        #expect(before.worstHostMilliseconds == 4)

        renderer.beginStatisticsWindow()
        let after = renderer.statistics
        // The session's story survives the window turning over.
        #expect(after.framesSubmitted == before.framesSubmitted)
        #expect(after.framesDecoded == before.framesDecoded)
        #expect(after.framesDropped == before.framesDropped)
        // The window's own numbers start from nothing.
        #expect(after.framesDroppedInWindow == 0)
        #expect(after.worstInFlightFrames == 0)
        #expect(after.worstClientMilliseconds == 0)
        #expect(after.worstHostMilliseconds == 0)
        renderer.cleanup()
    }

    @Test func hdrFramesRaiseTheStreamingHDRFlagAndCleanupClearsIt() {
        let renderer = VideoToolboxRenderer()
        #expect(!renderer.isStreamingHDR)
        // Main10 negotiated: a frame the host flags HDR resolves to PQ. The
        // bitstream is the 8-bit test IDR; the flag follows the negotiated
        // codec and the host's per-frame signal, not the pixels.
        #expect(renderer.setup(format: .h265Main10, width: 128, height: 128, refreshRate: 60))
        renderer.start()
        var hdr = timing(frame: 1, presentationUs: 16)
        hdr.hdrActive = true
        let idr: [(type: VideoBufferType, bytes: [UInt8])] = [
            (.vps, annexB(HEVC.vps)),
            (.sps, annexB(HEVC.sps)),
            (.pps, annexB(HEVC.pps)),
            (.picture, annexB(HEVC.sei) + annexB(HEVC.slice))
        ]
        withVideoBuffers(idr) { buffers in
            _ = renderer.submit(units: buffers, timing: hdr)
        }
        renderer.drain()
        #expect(renderer.isStreamingHDR)

        // The host dropping out of HDR mid-stream drops the flag with it.
        // Twice, because if the HDR frame's decode failed, the first SDR
        // submit is spent on the DR_NEED_IDR refusal and never resolves its
        // colorimetry; the flag must fall either way.
        for frame in 2...3 {
            withVideoBuffers(idr) { buffers in
                _ = renderer.submit(units: buffers, timing: timing(frame: frame, presentationUs: UInt64(frame) * 16))
            }
        }
        renderer.drain()
        #expect(!renderer.isStreamingHDR)

        // And cleanup resets it regardless of what the last frame said.
        withVideoBuffers(idr) { buffers in
            var again = timing(frame: 4, presentationUs: 64)
            again.hdrActive = true
            _ = renderer.submit(units: buffers, timing: again)
        }
        renderer.drain()
        renderer.cleanup()
        #expect(!renderer.isStreamingHDR)
    }

    @Test func theLayerIsTheSameOneEveryTime() {
        let renderer = VideoToolboxRenderer()
        #expect(renderer.displayLayer === renderer.displayLayer)
    }

    @Test func displaySamplesUseHostTimeAndImmediateDisplay() throws {
        var createdPixelBuffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16,
                                    kCVPixelFormatType_32BGRA, nil,
                                    &createdPixelBuffer) == kCVReturnSuccess)
        let pixelBuffer = try #require(createdPixelBuffer)

        var createdDescription: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &createdDescription) == noErr)
        let description = try #require(createdDescription)

        let hostTime: UInt64 = 123_456_789
        let sample = try #require(MoonlightDisplaySample.make(
            imageBuffer: pixelBuffer,
            formatDescription: description,
            hostTime: hostTime))
        #expect(CMSampleBufferGetPresentationTimeStamp(sample)
            == CMClockMakeHostTimeFromSystemUnits(hostTime))
        #expect(!CMSampleBufferGetDuration(sample).isValid)

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                      to: CFDictionary.self)
            #expect(CFDictionaryContainsKey(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()))
        } else {
            Issue.record("display sample has no attachment dictionary")
        }
    }

    @Test func supportedFormatsCarryTheSdrFloorAndGateAv1OnHardware() {
        let formats = VideoToolboxRenderer.supportedFormats
        // The always-present floor: H.264, HEVC, and 10-bit HEVC for HDR.
        #expect(formats.contains(.h264))
        #expect(formats.contains(.h265))
        #expect(formats.contains(.h265Main10))
        // AV1 appears exactly where this Mac can hardware-decode it (M3 and
        // later), and not where it cannot, so negotiation never lands on a
        // format the decoder would refuse.
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        #expect(formats.contains(.av1Main8) == av1)
        #expect(formats.contains(.av1Main10) == av1)
    }

    @Test func negotiatedFormatNamesItsCodecDepthAndChroma() {
        // What goes in the stream log so a measurement says which format it
        // measured. The request is not the answer: a Mac with no AV1 decoder
        // asks for AV1 and streams HEVC, and both used to read the same.
        #expect(VideoFormat.h265.name == "hevc 8-bit 4:2:0")
        #expect(VideoFormat.h265Main10.name == "hevc 10-bit 4:2:0")
        #expect(VideoFormat.h265Rext10_444.name == "hevc 10-bit 4:4:4")
        #expect(VideoFormat.h264.name == "h264 8-bit 4:2:0")
        #expect(VideoFormat.h264High8_444.name == "h264 8-bit 4:4:4")
        #expect(VideoFormat.av1Main10.name == "av1 10-bit 4:2:0")
        #expect(VideoFormat([]).name == "unknown 8-bit 4:2:0")
    }

    @Test func supportedFormatsCarry444BehindTheirCodecFamily() {
        let formats = VideoToolboxRenderer.supportedFormats
        // HEVC and H.264 4:4:4 ride with their always-present families. Whether
        // the chip decodes 4:4:4 specifically is a physical fact this list
        // cannot read.
        #expect(formats.contains(.h265Rext8_444))
        #expect(formats.contains(.h265Rext10_444))
        #expect(formats.contains(.h264High8_444))
        // AV1 4:4:4 is gated on AV1 hardware exactly like AV1 4:2:0.
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        #expect(formats.contains(.av1High8_444) == av1)
        #expect(formats.contains(.av1High10_444) == av1)
    }
}

// MARK: - Statistics windows

/// The counters straight, without a decoder in the way, because the windowed
/// semantics are a contract the overlay and the session recorder both build
/// on: maxima and the drop delta belong to one window, cumulative counts to
/// the session, and the instant read to neither.
@Suite struct ColorTapeTests {
    @Test func countsFramesBySideAndResetsEachWindow() {
        let tape = ColorTape()
        tape.countFrame(isHDR: true)
        tape.countFrame(isHDR: true)
        tape.countFrame(isHDR: false)
        var sample = tape.take()
        #expect(sample.pqFrames == 2)
        #expect(sample.sdrFrames == 1)
        // Each second describes itself, the same way the video window does.
        sample = tape.take()
        #expect(sample.pqFrames == 0)
        #expect(sample.sdrFrames == 0)
    }

    @Test func transitionsCountWithoutProfilingAndOnlyRecordLinesWithIt() {
        let tape = ColorTape()
        tape.begin(atNanoseconds: 1_000_000_000)
        tape.note(.tag, "rec709 -> rec2020PQ", atNanoseconds: 1_500_000_000)
        var sample = tape.take()
        // The counter runs either way; the line costs an allocation, so it is
        // Advanced Profiling only.
        #expect(sample.tagChanges == 1)
        #expect(sample.events.isEmpty)

        tape.setRecordsEvents(true)
        tape.note(.layer, "standard -> high", atNanoseconds: 1_750_000_000)
        sample = tape.take()
        #expect(sample.layerWrites == 1)
        #expect(sample.events.count == 1)
        // Stamped in milliseconds from the anchor, so a line says when.
        #expect(sample.events[0].contains("750.0"))
        #expect(sample.events[0].contains("layer"))
    }

    @Test func aQuietSecondIsRecognisedSoItNeedNotBeLogged() {
        let tape = ColorTape()
        tape.countFrame(isHDR: true)
        #expect(tape.take().isQuiet)
        tape.note(.hostPush, "host announced an HDR-mode change", atNanoseconds: 0)
        #expect(!tape.take().isQuiet)
    }

    @Test func aFloodOfTransitionsIsCountedRatherThanFillingTheLog() {
        let tape = ColorTape()
        tape.setRecordsEvents(true)
        tape.begin(atNanoseconds: 0)
        // A stream flashing at frame rate: the ring holds its cap and the rest
        // survive as a count, so the log stays readable and nothing is hidden.
        for frame in 0..<600 {
            tape.note(.tag, "flip \(frame)", atNanoseconds: UInt64(frame) * 1_000_000)
        }
        let sample = tape.take()
        #expect(sample.tagChanges == 600)
        #expect(sample.events.count == 512)
        #expect(sample.eventsDropped == 88)
    }

    @Test func decodedLumaReportsRangeJumpsAndCoherentPulses() {
        let tape = ColorTape()
        tape.setRecordsEvents(true)
        tape.begin(atNanoseconds: 1_000_000_000)
        tape.recordLuma([0.20, 0.30, 0.40, 0.50], atNanoseconds: 1_100_000_000)
        // Every point rises by the same amount: unlike ordinary local motion,
        // this is the signature of a whole-picture brightness pulse.
        tape.recordLuma([0.22, 0.32, 0.42, 0.52], atNanoseconds: 1_133_000_000)
        tape.countLumaSampleSkipped()

        let sample = tape.take()
        #expect(sample.lumaSamples == 2)
        #expect(abs(sample.lumaMeanMin - 0.35) < 0.0001)
        #expect(abs(sample.lumaMeanMax - 0.37) < 0.0001)
        #expect(abs(sample.lumaMaxJump - 0.02) < 0.0001)
        #expect(abs(sample.lumaMaxPulse - 0.02) < 0.0001)
        #expect(sample.lumaPulseCount == 1)
        #expect(sample.lumaSamplesSkipped == 1)
        #expect(sample.events.count == 2)
        #expect(sample.events[1].contains("luma"))
        #expect(sample.events[1].contains("shift=+0.0200"))

        // The previous grid survives the one-second drain so a pulse across a
        // sample boundary is still measured, while the window's values reset.
        tape.recordLuma([0.24, 0.34, 0.44, 0.54], atNanoseconds: 2_100_000_000)
        let next = tape.take()
        #expect(next.lumaSamples == 1)
        #expect(next.lumaPulseCount == 1)
    }
}

@Suite struct LowLatencyFrameQueueTests {
    @Test func aLiveTickTakesTheNewestFrameAndDiscardsStalePredecessors() throws {
        var queue = LowLatencyFrameQueue<Int>(capacity: 3)
        #expect(queue.append(1) == 0)
        #expect(queue.append(2) == 0)
        #expect(queue.append(3) == 0)

        let result = queue.takeNewest()
        let taken = try #require(result)
        #expect(taken.element == 3)
        #expect(taken.discarded == 2)
        #expect(queue.isEmpty)
    }

    @Test func theBoundEvictsTheOldestFrameBeforeItCanGrowLatency() {
        var queue = LowLatencyFrameQueue<Int>(capacity: 2)
        #expect(queue.append(1) == 0)
        #expect(queue.append(2) == 0)
        #expect(queue.append(3) == 1)
        #expect(queue.takeOldest() == 2)
        #expect(queue.takeOldest() == 3)
        #expect(queue.isEmpty)
    }
}

@Suite struct VideoCounterWindowTests {
    @Test func windowMaximaHoldTheWorstFrameNotTheLast() {
        let counters = VideoCounters()
        counters.record(clientMicroseconds: 2_000, receptionMilliseconds: 1, hostMilliseconds: 4)
        counters.record(clientMicroseconds: 9_000, receptionMilliseconds: 1, hostMilliseconds: 12)
        counters.record(clientMicroseconds: 3_000, receptionMilliseconds: 1, hostMilliseconds: 6)
        let statistics = counters.snapshot()
        #expect(abs(statistics.clientMilliseconds - (14.0 / 3.0)) < 0.0001)
        #expect(statistics.worstClientMilliseconds == 9)
        #expect(statistics.worstHostMilliseconds == 12)
    }

    @Test func aNewWindowStartsItsMaximaFromNothing() {
        let counters = VideoCounters()
        counters.record(clientMicroseconds: 9_000, receptionMilliseconds: 1, hostMilliseconds: 12)
        counters.recordInFlight(3)
        counters.beginWindow()
        var statistics = counters.snapshot()
        #expect(statistics.worstClientMilliseconds == 0)
        #expect(statistics.worstHostMilliseconds == 0)
        #expect(statistics.worstInFlightFrames == 0)
        // The next window's worst is its own, not a memory of the old one's.
        counters.record(clientMicroseconds: 5_000, receptionMilliseconds: 1, hostMilliseconds: 7)
        counters.recordInFlight(2)
        statistics = counters.snapshot()
        #expect(statistics.worstClientMilliseconds == 5)
        #expect(statistics.worstHostMilliseconds == 7)
        #expect(statistics.worstInFlightFrames == 2)
    }

    @Test func inFlightWorstIsThePeakDepthOfTheWindow() {
        let counters = VideoCounters()
        counters.recordInFlight(2)
        counters.recordInFlight(3)
        // The pipeline draining back down is not a new worst.
        counters.recordInFlight(1)
        #expect(counters.snapshot().worstInFlightFrames == 3)
    }

    @Test func theDropDeltaIsTheWindowsWhileTheTotalIsTheSessions() {
        let counters = VideoCounters()
        counters.countDropped()
        counters.countDropped()
        var statistics = counters.snapshot()
        #expect(statistics.framesDropped == 2)
        #expect(statistics.framesDroppedInWindow == 2)

        counters.beginWindow()
        statistics = counters.snapshot()
        #expect(statistics.framesDropped == 2)
        #expect(statistics.framesDroppedInWindow == 0)

        counters.countDropped()
        statistics = counters.snapshot()
        #expect(statistics.framesDropped == 3)
        #expect(statistics.framesDroppedInWindow == 1)
    }

    @Test func theInstantReadReportsNowAndLeavesTheWindowAlone() {
        let counters = VideoCounters()
        counters.countSubmitted()
        counters.countDecoded()
        counters.countDropped()
        counters.record(clientMicroseconds: 4_000, receptionMilliseconds: 1, hostMilliseconds: 5)

        let instant = counters.instant(inFlightFrames: 2)
        #expect(instant.inFlightFrames == 2)
        #expect(instant.framesSubmitted == 1)
        #expect(instant.framesDecoded == 1)
        #expect(instant.lastFrameAge == .microseconds(4_000))

        // Reading it changed nothing the window reports.
        let statistics = counters.snapshot()
        #expect(statistics.worstClientMilliseconds == 4)
        #expect(statistics.worstHostMilliseconds == 5)
        #expect(statistics.framesDroppedInWindow == 1)
    }

    @Test func theInstantReadCarriesTheOpenWindowsSpikes() {
        let counters = VideoCounters()
        counters.recordInFlight(3)
        counters.record(clientMicroseconds: 9_000, receptionMilliseconds: 1, hostMilliseconds: 4)
        counters.countDropped()

        // The spikes are readable mid-window, which is what lets an 8 Hz
        // overlay show a backlog while it is happening rather than up to a
        // second later when the 1 Hz sample closes the window.
        var instant = counters.instant(inFlightFrames: 0)
        #expect(instant.worstInFlightFrames == 3)
        #expect(instant.worstClientMilliseconds == 9)
        #expect(instant.framesDroppedInWindow == 1)

        // A new window clears them from the instant read too; the cumulative
        // counts stay the session's.
        counters.countSubmitted()
        counters.beginWindow()
        instant = counters.instant(inFlightFrames: 0)
        #expect(instant.worstInFlightFrames == 0)
        #expect(instant.worstClientMilliseconds == 0)
        #expect(instant.framesDroppedInWindow == 0)
        #expect(instant.framesSubmitted == 1)
    }

    @Test func cvTimingReportsTheOpenProfilingWindowAndResets() {
        let counters = VideoCounters()
        counters.recordCVCallback(periodNanoseconds: nil, leadNanoseconds: 2_000_000)
        counters.recordCVCallback(periodNanoseconds: 16_666_667, leadNanoseconds: 1_000_000)
        counters.recordCVPresentation(waitNanoseconds: 5_000_000, lateNanoseconds: 0)
        counters.recordCVPresentation(waitNanoseconds: 9_000_000, lateNanoseconds: 2_000_000)

        var statistics = counters.snapshot()
        #expect(statistics.cvDisplayLinkCallbacks == 2)
        #expect(abs(statistics.cvDisplayPeriodMilliseconds - 16.666667) < 0.000001)
        #expect(statistics.cvCallbackLeadMilliseconds == 1.5)
        #expect(statistics.cvPacedFrames == 2)
        #expect(statistics.cvPacerWaitMilliseconds == 7)
        #expect(statistics.cvWorstPacerWaitMilliseconds == 9)
        #expect(statistics.cvPresentationLateMilliseconds == 1)
        #expect(statistics.cvLateFrames == 1)

        counters.beginWindow()
        statistics = counters.snapshot()
        #expect(statistics.cvDisplayLinkCallbacks == 0)
        #expect(statistics.cvPacedFrames == 0)
        #expect(statistics.cvWorstPacerWaitMilliseconds == 0)
        #expect(statistics.cvLateFrames == 0)
    }
}

// MARK: - Codec decomposition

@Suite struct VideoCodecTests {
    @Test func everySupportedFormatMapsToACodec() {
        #expect(VideoCodec(format: .h264) == .h264)
        #expect(VideoCodec(format: .h265) == .hevc)

        let main10 = VideoCodec(format: .h265Main10)
        #expect(main10?.family == .hevc)
        #expect(main10?.bitDepth == 10)
        #expect(main10?.chroma == .yuv420)

        // AV1 arrived with.
        #expect(VideoCodec(format: .av1Main8) == .av1)
        let av1Main10 = VideoCodec(format: .av1Main10)
        #expect(av1Main10?.family == .av1)
        #expect(av1Main10?.bitDepth == 10)
        #expect(av1Main10?.chroma == .yuv420)

        // Every family carries a 4:4:4 profile, and the chroma axis is what
        // tells them apart from their 4:2:0 siblings.
        #expect(VideoCodec(format: .h264High8_444)?.family == .h264)
        #expect(VideoCodec(format: .h264High8_444)?.chroma == .yuv444)
        #expect(VideoCodec(format: .h265Rext8_444)?.chroma == .yuv444)
        let rext10 = VideoCodec(format: .h265Rext10_444)
        #expect(rext10?.family == .hevc)
        #expect(rext10?.bitDepth == 10)
        #expect(rext10?.chroma == .yuv444)
        let av1High10 = VideoCodec(format: .av1High10_444)
        #expect(av1High10?.family == .av1)
        #expect(av1High10?.bitDepth == 10)
        #expect(av1High10?.chroma == .yuv444)
        // A format that is not a single negotiated bit does not map.
        #expect(VideoCodec(format: [.h264, .h265]) == nil)
    }

    @Test func pixelFormatFollowsBitDepthAndChroma() {
        #expect(VideoCodec.h264.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(VideoCodec.hevc.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(VideoCodec.av1.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        // 10-bit is P010, the HDR path, for either codec.
        #expect(VideoCodec(format: .h265Main10)?.pixelFormat
            == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(VideoCodec(format: .av1Main10)?.pixelFormat
            == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        // 4:4:4 outputs the bi-planar video-range 4:4:4 buffers, 8- and 10-bit,
        // so the display layer takes them without a conversion pass.
        #expect(VideoCodec(format: .h264High8_444)?.pixelFormat
            == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        #expect(VideoCodec(format: .h265Rext8_444)?.pixelFormat
            == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        #expect(VideoCodec(format: .h265Rext10_444)?.pixelFormat
            == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        #expect(VideoCodec(format: .av1High8_444)?.pixelFormat
            == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        #expect(VideoCodec(format: .av1High10_444)?.pixelFormat
            == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
    }

    @Test func aTenBitFormatBuildsTheSameHevcDescriptionAsEightBit() throws {
        // Bit depth lives in the SPS, so the HVCC constructor is the same one;
        // Main10 must not need a separate parameter-set path.
        let sets = ingest([(.vps, annexB(HEVC.vps)),
                           (.sps, annexB(HEVC.sps)),
                           (.pps, annexB(HEVC.pps))])
        let codec = try #require(VideoCodec(format: .h265Main10))
        let description = try #require(sets.makeFormatDescription(codec: codec))
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_HEVC)
    }
}
