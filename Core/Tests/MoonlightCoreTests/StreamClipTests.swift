import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

@Suite struct StreamClipTests {
    private func timing(_ number: Int) -> VideoFrameTiming {
        VideoFrameTiming(frameNumber: number, receiveTimeUs: 10_000, enqueueTimeUs: 10_400,
                         presentationTimeUs: 0, rtpTimestamp: 0,
                         hostProcessingMilliseconds: 3, hdrActive: true)
    }

    private func submit(_ bytes: [UInt8], number: Int, key: Bool, accepted: Bool = true,
                        to recorder: StreamClipRecorder) {
        bytes.withUnsafeBytes {
            recorder.record(units: [VideoBuffer(type: .picture, bytes: $0)],
                            timing: timing(number), isKeyframe: key, accepted: accepted)
        }
    }

    private func clip() throws -> StreamClip {
        try StreamClip(
            header: .init(format: VideoFormat.h265Rext10_444.rawValue, width: 3440, height: 1440,
                          refreshRate: 240, hdrMetadata: nil,
                          frames: [.init(timing: timing(1), isKeyframe: true,
                                         units: [.init(type: .sps, length: 2), .init(type: .picture, length: 3)]),
                                   .init(timing: timing(2), isKeyframe: false,
                                         units: [.init(type: .picture, length: 1)])]),
            payload: Data([1, 2, 3, 4, 5, 6]))
    }

    @Test func aClipReadsBackAsItWasWritten() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "serval-clip-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "clip")
        try clip().write(to: url)
        // Recording again replaces the last clip.
        try clip().write(to: url)

        let read = try StreamClip(contentsOf: url)
        #expect(read.format == .h265Rext10_444)
        #expect(read.width == 3440 && read.height == 1440 && read.framesPerSecond == 240)
        #expect(try read.header.frames == clip().header.frames)
        #expect(read.withUnits(ofFrame: 0) { $0.map { Array($0.bytes) } } == [[1, 2], [3, 4, 5]])
        #expect(read.withUnits(ofFrame: 1) { $0.map { Array($0.bytes) } } == [[6]])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["clip"])
    }

    @Test func aDamagedClipIsRefused() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "serval-clip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try clip().write(to: url)
        let whole = try Data(contentsOf: url)
        var longHeader = whole
        longHeader.replaceSubrange(8..<16, with: Data(repeating: 0xFF, count: 8))
        for damaged in [Data(), whole.prefix(12), whole.dropLast(), whole + [0], longHeader,
                        Data("NOTACLIP".utf8) + whole.dropFirst(8)] {
            try damaged.write(to: url)
            #expect(throws: StreamClip.ClipError.unreadable) { try StreamClip(contentsOf: url) }
        }
    }

    @Test func aReplayedFrameKeepsItsReceptionTimeOnAClockThatJustStarted() {
        // The core's clock reads 0 at its first use, then counts up.
        for now: UInt64 in [0, 399, 400, 5_000_000] {
            let moved = StreamClipPlayer.timing(for: timing(1), sequence: 7, framesPerSecond: 240, now: now)
            #expect(moved.receptionMilliseconds == 0.4)
            #expect(moved.enqueueTimeUs == max(now, 400))
            #expect(moved.frameNumber == 7)
        }
        // A clip whose frame claims to have been handed on before it arrived.
        var backwards = timing(1)
        backwards.enqueueTimeUs = 9_999
        let moved = StreamClipPlayer.timing(for: backwards, sequence: 1, framesPerSecond: 240, now: 50)
        #expect(moved.receiveTimeUs == 50 && moved.enqueueTimeUs == 50)
    }

    @Test func aRecordingStartsAtAKeyframeAndAgainAfterARefusal() async throws {
        let recorder = StreamClipRecorder()
        submit([9], number: 1, key: true, to: recorder)
        let captured = try await recorder.capture(seconds: 1, bitrateKbps: 1_000, framesPerSecond: 60) {
            submit([1], number: 2, key: false, to: recorder)
            submit([2], number: 3, key: true, to: recorder)
            submit([3], number: 4, key: false, accepted: false, to: recorder)
            submit([4], number: 5, key: false, to: recorder)
            submit([5], number: 6, key: true, to: recorder)
            submit([6], number: 7, key: false, to: recorder)
        }
        #expect(captured.frames.map(\.timing.frameNumber) == [6, 7])
        #expect(captured.payload == Data([5, 6]))
    }

    @Test func aFullRecordingKeepsNothingAfterTheFrameThatDidNotFit() async throws {
        let recorder = StreamClipRecorder()
        let captured = try await recorder.capture(seconds: 1, bitrateKbps: 0, framesPerSecond: 60) {
            submit([1], number: 1, key: true, to: recorder)
            submit([UInt8](repeating: 2, count: 16_000_000), number: 2, key: false, to: recorder)
            submit([3], number: 3, key: false, to: recorder)
        }
        #expect(captured.frames.map(\.timing.frameNumber) == [1])
    }

    @Test func aRecordingWithoutAKeyframeFailsAndTheNextOneWorks() async throws {
        let recorder = StreamClipRecorder()
        await #expect(throws: StreamClip.ClipError.nothingRecorded) {
            _ = try await recorder.capture(seconds: 1, bitrateKbps: 1_000, framesPerSecond: 60) {}
        }
        let captured = try await recorder.capture(seconds: 1, bitrateKbps: 1_000, framesPerSecond: 60) {
            submit([1], number: 1, key: true, to: recorder)
        }
        #expect(captured.frames.count == 1)
    }
}
