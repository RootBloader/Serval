import CMoonlight
import Darwin
import Foundation
import Synchronization

/// A few seconds of a stream's encoded video, so the same frames can be played
/// again without a host. It holds whatever was on screen, which is why
/// ``defaultURL`` is outside the folder people attach logs from.
public struct StreamClip: Sendable {
    struct Unit: Codable, Sendable, Hashable {
        var type: VideoBufferType
        var length: Int
    }

    struct Frame: Codable, Sendable, Hashable {
        var timing: VideoFrameTiming
        var isKeyframe: Bool
        var units: [Unit]
    }

    struct Header: Codable, Sendable {
        var format: Int32
        var width: Int
        var height: Int
        var refreshRate: Int
        var hdrMetadata: HDRMetadata.Blobs?
        var frames: [Frame]
    }

    let header: Header
    /// Every frame's units, back to back.
    let payload: Data
    /// Where each frame starts in ``payload``.
    let offsets: [Int]

    public var format: VideoFormat { VideoFormat(rawValue: header.format) }
    public var width: Int { header.width }
    public var height: Int { header.height }
    public var framesPerSecond: Int { header.refreshRate }
    public var frameCount: Int { header.frames.count }
    public var byteCount: Int { payload.count }
    public var summary: String {
        "\(frameCount) frames of \(format.name) at \(width)x\(height)@\(framesPerSecond), "
            + "\(byteCount / 1_000_000) MB"
    }

    /// The one saved clip. Recording again replaces it.
    public static let defaultURL = ServalLog.directory
        .deletingLastPathComponent()
        .appending(path: "Clips", directoryHint: .isDirectory)
        .appending(path: "clip.servalclip")

    public static var isSaved: Bool { FileManager.default.fileExists(atPath: defaultURL.path) }

    private static let magic = Data("SERVCLP1".utf8)

    public enum ClipError: Error, LocalizedError {
        case unreadable
        case alreadyRecording
        case nothingRecorded
        case notPlayable

        public var errorDescription: String? {
            switch self {
            case .unreadable: "The saved clip is damaged. Record it again."
            case .alreadyRecording: "A clip is already being recorded."
            case .nothingRecorded: "No complete picture arrived while recording. Move something on the host & record again."
            case .notPlayable: "This Mac can't decode the clip's video format."
            }
        }
    }

    init(header: Header, payload: Data) throws {
        var offsets: [Int] = []
        offsets.reserveCapacity(header.frames.count)
        var offset = 0
        for frame in header.frames {
            offsets.append(offset)
            for unit in frame.units {
                guard unit.length > 0, unit.length <= payload.count - offset else {
                    throw ClipError.unreadable
                }
                offset += unit.length
            }
        }
        guard offset == payload.count, header.frames.first?.isKeyframe == true,
              (1...StreamLimits.maximumDimension).contains(header.width),
              (1...StreamLimits.maximumDimension).contains(header.height),
              header.refreshRate > 0 else { throw ClipError.unreadable }
        self.header = header
        self.payload = payload
        self.offsets = offsets
    }

    public init(contentsOf url: URL) throws {
        let file = try Data(contentsOf: url)
        let prefix = Self.magic.count + MemoryLayout<UInt64>.size
        guard file.count > prefix, file.prefix(Self.magic.count) == Self.magic else {
            throw ClipError.unreadable
        }
        let length = file.withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: Self.magic.count, as: UInt64.self))
        }
        guard length <= UInt64(file.count - prefix) else { throw ClipError.unreadable }
        let headerEnd = prefix + Int(length)
        guard let header = try? JSONDecoder().decode(Header.self, from: file[prefix..<headerEnd]) else {
            throw ClipError.unreadable
        }
        try self.init(header: header, payload: file[headerEnd...])
    }

    public func write(to url: URL) throws {
        let encoded = try JSONEncoder().encode(header)
        var start = Self.magic
        withUnsafeBytes(of: UInt64(encoded.count).littleEndian) { start.append(contentsOf: $0) }
        start.append(encoded)

        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Written beside the old clip, which stays playable until this one is whole.
        let partial = url.appendingPathExtension("partial")
        try start.write(to: partial)
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: payload)
        guard rename(partial.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Lends one frame's units for the length of `body`.
    func withUnits<T>(ofFrame index: Int, _ body: ([VideoBuffer]) -> T) -> T {
        payload.withUnsafeBytes { bytes in
            var offset = offsets[index]
            return body(header.frames[index].units.map { unit in
                defer { offset += unit.length }
                return VideoBuffer(type: unit.type,
                                   bytes: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + unit.length]))
            })
        }
    }
}

/// Copies a running stream's frames into memory it set aside beforehand.
///
/// ``record(units:timing:isKeyframe:accepted:)`` runs on the core's receive
/// thread. While nothing is recording it costs one atomic load. While something
/// is, it takes a lock nobody else wants until the end, copies the frame, and
/// never waits for a file.
final class StreamClipRecorder: Sendable {
    private struct State: @unchecked Sendable {
        let storage: UnsafeMutableRawPointer
        let capacity: Int
        var used = 0
        var frames: [StreamClip.Frame] = []
    }

    private let isRecording = Atomic<Bool>(false)
    private let state = Mutex<State?>(nil)

    func record(units: [VideoBuffer], timing: VideoFrameTiming, isKeyframe: Bool, accepted: Bool) {
        guard isRecording.load(ordering: .acquiring) else { return }
        state.withLock { state in
            guard state != nil else { return }
            // A refused frame breaks the chain, so what came before it can't
            // lead into what comes after. Start over at the next keyframe.
            guard accepted else {
                state!.frames.removeAll(keepingCapacity: true)
                state!.used = 0
                return
            }
            guard isKeyframe || !state!.frames.isEmpty else { return }
            let length = units.reduce(0) { $0 + $1.bytes.count }
            guard length > 0 else { return }
            // Full. A smaller frame after this one might fit, but would be
            // missing the picture it builds on.
            guard length <= state!.capacity - state!.used else {
                isRecording.store(false, ordering: .relaxed)
                return
            }
            for unit in units {
                guard let base = unit.bytes.baseAddress else { continue }
                state!.storage.advanced(by: state!.used).copyMemory(from: base, byteCount: unit.bytes.count)
                state!.used += unit.bytes.count
            }
            state!.frames.append(StreamClip.Frame(
                timing: timing, isKeyframe: isKeyframe,
                units: units.map { .init(type: $0.type, length: $0.bytes.count) }))
        }
    }

    /// Records for `seconds`, starting at the next keyframe, which `begin`
    /// asks the host for.
    func capture(seconds: Int, bitrateKbps: Int, framesPerSecond: Int,
                 begin: () -> Void) async throws -> (frames: [StreamClip.Frame], payload: Data) {
        // Half as much again as the bitrate promises, plus room for keyframes.
        let capacity = min(bitrateKbps * 125 * seconds * 3 / 2 + 16_000_000, 512_000_000)
        let reserved = await Task.detached(priority: .utility) { () -> UInt? in
            guard let storage = malloc(capacity) else { return nil }
            // Touched here, so the receive thread doesn't take the page faults.
            memset(storage, 0, capacity)
            return UInt(bitPattern: storage)
        }.value
        guard let reserved, let storage = UnsafeMutableRawPointer(bitPattern: reserved) else {
            throw CocoaError(.fileReadTooLarge)
        }
        let claimed = state.withLock { state in
            guard state == nil else { return false }
            var fresh = State(storage: storage, capacity: capacity)
            fresh.frames.reserveCapacity(framesPerSecond * seconds * 2)
            state = fresh
            return true
        }
        guard claimed else {
            free(storage)
            throw StreamClip.ClipError.alreadyRecording
        }
        isRecording.store(true, ordering: .releasing)
        begin()
        try? await Task.sleep(for: .seconds(seconds))
        isRecording.store(false, ordering: .releasing)
        let finished = state.withLock { state in
            defer { state = nil }
            return state
        }
        guard let finished, !finished.frames.isEmpty else {
            free(storage)
            throw StreamClip.ClipError.nothingRecorded
        }
        return (finished.frames, Data(bytesNoCopy: storage, count: finished.used, deallocator: .free))
    }
}

/// Feeds a clip to a renderer over & over at one steady rate, from a thread of
/// its own, the way the core's receive thread feeds a live stream.
final class StreamClipPlayer: Sendable {
    private let clip: StreamClip
    private let submit: @Sendable ([VideoBuffer], VideoFrameTiming) -> Bool
    private let isStopping = Atomic<Bool>(false)
    private let finished = DispatchSemaphore(value: 0)

    init(clip: StreamClip, submit: @escaping @Sendable ([VideoBuffer], VideoFrameTiming) -> Bool) {
        self.clip = clip
        self.submit = submit
    }

    func start() {
        let thread = Thread { [self] in
            play()
            finished.signal()
        }
        thread.name = "com.rootbloader.serval.clip-player"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Returns once no more frames can arrive.
    func stop() {
        isStopping.store(true, ordering: .releasing)
        finished.wait()
    }

    private func play() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let period = 1_000_000_000 / UInt64(clip.framesPerSecond)
            * UInt64(timebase.denom) / UInt64(timebase.numer)
        var due = mach_absolute_time()
        var index = 0
        var sequence = 0
        while !isStopping.load(ordering: .acquiring) {
            mach_wait_until(due)
            sequence += 1
            let timing = Self.timing(for: clip.header.frames[index].timing, sequence: sequence,
                                     framesPerSecond: clip.framesPerSecond, now: LiGetMicroseconds())
            let accepted = clip.withUnits(ofFrame: index) { submit($0, timing) }
            // The first frame is a keyframe, which is what a refusal asks for.
            index = accepted ? (index + 1) % clip.frameCount : 0
            due += period
            // After a stall, carry on at the same rate instead of catching up
            // in a burst no host would send.
            let now = mach_absolute_time()
            if now > due + period { due = now }
        }
    }

    /// A recorded frame's timing, moved to now. The frame number keeps counting
    /// across loops, so no two frames in a trace share one.
    static func timing(for recorded: VideoFrameTiming, sequence: Int,
                       framesPerSecond: Int, now: UInt64) -> VideoFrameTiming {
        var timing = recorded
        let reception = recorded.enqueueTimeUs - min(recorded.receiveTimeUs, recorded.enqueueTimeUs)
        timing.frameNumber = sequence
        // The core's clock reads zero at its first use, which can be this
        // frame. One that took longer to arrive than the clock has run is
        // stamped that much ahead, so it keeps its reception time.
        timing.enqueueTimeUs = max(now, reception)
        timing.receiveTimeUs = timing.enqueueTimeUs - reception
        timing.presentationTimeUs = UInt64(sequence) * 1_000_000 / UInt64(framesPerSecond)
        timing.rtpTimestamp = UInt32(truncatingIfNeeded: sequence * 90_000 / framesPerSecond)
        return timing
    }
}
