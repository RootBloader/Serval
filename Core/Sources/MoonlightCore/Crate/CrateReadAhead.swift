import Foundation

/// Serves reads of one host file out of a small window of ranges fetched ahead
/// of the reader.
///
/// ### Why it exists
///
/// Finder copies a pasted file by reading it through the Crate drive in pieces
/// of a megabyte or so, one after another, and each piece it asks for waits
/// until the bytes are on this Mac. Fetching exactly what was asked for, when
/// it was asked for, would put a full round trip to the PC in front of every
/// megabyte. So a read that continues where the last one ended counts as
/// sequential, and the next few chunks are already on their way before Finder
/// gets to them.
///
/// ### What it holds
///
/// Chunks of ``CrateProtocol/maxRangeBytes``, in memory, keyed by index. A
/// chunk behind the reader is dropped as soon as the reader has moved past it,
/// and nothing is kept beyond the window ahead, so a 20 GB copy holds about
/// `window + 2` chunks at any moment and never touches the disk. Nothing here
/// outlives the process.
///
/// ### What it does not do
///
/// Prefetch for a read that jumped. Quick Look reading a file's header,
/// Spotlight sampling it, or Finder reading the end of a movie for a
/// thumbnail each want one piece, and fetching a window after it would move
/// megabytes nobody asked for.
public actor CrateReadAhead {
    private let transfer: CrateTransfer
    private let transferID: String
    private let size: UInt64
    private let chunkSize: Int
    private let window: Int

    private var chunks: [Int: Task<Data, Error>] = [:]
    /// How many reads are waiting on each chunk right now.
    private var pins: [Int: Int] = [:]
    /// Chunks dropped from the table while a read was still waiting on them.
    /// They finish for that read and are let go; ``close()`` cancels them too.
    private var detached: [Task<Data, Error>] = []
    /// Where the last read ended, so the next one can be recognized as a
    /// continuation.
    private var lastEnd: UInt64?
    private var closed = false

    /// - Parameters:
    ///   - window: How many chunks to keep in flight past the one being read.
    ///     The engine caps what is actually on the wire at once, so a wider
    ///     window only queues more work; four keeps the pipe full on a LAN.
    public init(transfer: CrateTransfer, transferID: String, size: UInt64,
                chunkSize: Int = CrateProtocol.maxRangeBytes, window: Int = 4) {
        self.transfer = transfer
        self.transferID = transferID
        self.size = size
        self.chunkSize = max(1, min(chunkSize, CrateProtocol.maxRangeBytes))
        self.window = max(0, window)
    }

    private var chunkCount: Int {
        size == 0 ? 0 : Int((size + UInt64(chunkSize) - 1) / UInt64(chunkSize))
    }

    /// The bytes from `offset`, up to `length` of them. Shorter only at the end
    /// of the file, and empty at or past it, which is what a reader expects of
    /// a file.
    public func read(offset: UInt64, length: Int) async throws -> Data {
        guard !closed else { throw CancellationError() }
        guard length > 0, offset < size else { return Data() }
        let end = min(offset + UInt64(length), size)
        let first = Int(offset / UInt64(chunkSize))
        let last = Int((end - 1) / UInt64(chunkSize))
        let sequential = offset == 0 || offset == lastEnd
        lastEnd = end

        for index in first ... last { startChunk(index) }
        if sequential {
            let stop = min(last + window, chunkCount - 1)
            if stop > last {
                for index in (last + 1) ... stop { startChunk(index) }
            }
        }
        // Taken before anything is awaited. Another read of the same file can
        // run while this one waits, and it may drop these chunks from the
        // table; holding the tasks here means that costs nothing.
        let needed = (first ... last).compactMap { index in chunks[index].map { (index, $0) } }
        for (index, _) in needed { pins[index, default: 0] += 1 }
        defer {
            for (index, task) in needed {
                pins[index, default: 1] -= 1
                if pins[index] == 0 { pins.removeValue(forKey: index) }
                detached.removeAll { $0 == task }
            }
        }
        evict(keeping: first ... last, sequential: sequential)

        var result = Data(capacity: Int(end - offset))
        for (index, task) in needed {
            let bytes: Data
            do {
                bytes = try await task.value
            } catch {
                // Forgotten, so the next read asks again instead of being handed
                // the same failure.
                if chunks[index] == task { chunks.removeValue(forKey: index) }
                throw error
            }
            let chunkStart = UInt64(index) * UInt64(chunkSize)
            let from = Int(max(offset, chunkStart) - chunkStart)
            let to = Int(min(end, chunkStart + UInt64(bytes.count)) - chunkStart)
            guard from <= to, to <= bytes.count else { throw CrateError.transportFailed }
            result.append(bytes[bytes.startIndex + from ..< bytes.startIndex + to])
        }
        guard result.count == Int(end - offset) else { throw CrateError.transportFailed }
        // A sequential read that reached the end finished the file. Nothing
        // is ahead of it, and the last chunk would otherwise stay in memory
        // until the server closes this reader after 60 s idle. For files
        // under one chunk that is the whole file, so a folder of photos pasted
        // at LAN speed held about a minute of its own throughput. A reader
        // that jumped to the end (a thumbnail) keeps what it has: the copy
        // usually comes straight back.
        if sequential, end == size {
            for index in Array(chunks.keys) { drop(index) }
        }
        return result
    }

    /// Stops everything in flight. Reads after this fail.
    public func close() {
        closed = true
        for task in chunks.values { task.cancel() }
        for task in detached { task.cancel() }
        chunks.removeAll()
        detached.removeAll()
    }

    /// How many chunks are held or on their way, for the tests that pin the
    /// memory bound.
    var chunksHeldForTests: Int { chunks.count }

    /// Drops chunks the reader no longer needs.
    ///
    /// A dropped chunk is cancelled, unless a read is still waiting on it:
    /// cancelling underneath that read would fail a copy that was working. That
    /// one finishes for its read and is then let go, and ``close()`` cancels it
    /// if the reader closes first.
    ///
    /// A sequential reader keeps its window and nothing behind it. A read that
    /// jumped keeps what was queued, because a copy very likely comes straight
    /// back to it, but the table never grows past the window plus what the
    /// current read spans (at least four) either way: the chunks farthest from
    /// the current read go first.
    private func evict(keeping current: ClosedRange<Int>, sequential: Bool) {
        if sequential {
            for index in chunks.keys where index < current.lowerBound
                || index > current.upperBound + window {
                drop(index)
            }
        }
        let cap = window + max(4, current.count)
        guard chunks.count > cap else { return }
        let distance = { (index: Int) -> Int in
            index < current.lowerBound ? current.lowerBound - index
                : max(0, index - current.upperBound)
        }
        let spare = chunks.keys.filter { !current.contains($0) }
            .sorted { distance($0) > distance($1) }
        for index in spare.prefix(chunks.count - cap) {
            drop(index)
        }
    }

    private func drop(_ index: Int) {
        guard let task = chunks.removeValue(forKey: index) else { return }
        if pins[index, default: 0] > 0 {
            detached.append(task)
        } else {
            task.cancel()
        }
    }

    private func startChunk(_ index: Int) {
        guard chunks[index] == nil, index >= 0, index < chunkCount else { return }
        let offset = UInt64(index) * UInt64(chunkSize)
        let length = Int(min(UInt64(chunkSize), size - offset))
        let transfer = transfer
        let id = transferID
        chunks[index] = Task {
            try await transfer.fetch(id: id, offset: offset, length: length)
        }
    }
}
