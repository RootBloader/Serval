import CryptoKit
import Foundation

/// The wire, behind a seam. ``NvHTTPClient`` is the one implementation; the
/// tests supply their own.
public protocol CrateTransporting: Sendable {
    func offer(name: String, size: UInt64) async throws -> CrateOffer
    /// Declares a folder: every entry in one request, parents before children.
    func offerSet(name: String,
                  entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer
    func put(id: String, offset: UInt64, bytes: Data) async throws
    func get(id: String, offset: UInt64, length: Int) async throws -> Data
    func commit(id: String, sha256: String) async throws -> String
    /// Long-polls for a declared file the host now needs. Nil means "nothing
    /// yet, ask again".
    func pull() async throws -> String?
}

extension NvHTTPClient: CrateTransporting {
    public func offer(name: String, size: UInt64) async throws -> CrateOffer {
        try await crateOffer(name: name, size: size)
    }

    public func offerSet(name: String,
                         entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer {
        try await crateOfferSet(name: name, entries: entries)
    }

    public func put(id: String, offset: UInt64, bytes: Data) async throws {
        try await cratePut(id: id, offset: offset, bytes: bytes)
    }

    public func get(id: String, offset: UInt64, length: Int) async throws -> Data {
        try await crateGet(id: id, offset: offset, length: length)
    }

    public func commit(id: String, sha256: String) async throws -> String {
        try await crateCommit(id: id, sha256: sha256)
    }

    public func pull() async throws -> String? {
        try await cratePull()
    }
}

/// Moves one file, in either direction, as a set of concurrent byte ranges.
///
/// ### What it is not
///
/// It is not a queue, a scheduler, or a session. One instance moves one file
/// and reports progress while it does. The coordinator above decides what to
/// move and what to say about it.
///
/// ### Threads
///
/// Everything here is `async` on the cooperative pool. Nothing runs on a video,
/// audio, input, cursor, capture, or encoder thread, and nothing here shares a
/// lock with one — a transfer holds no lock a frame could want, which is the
/// reason this is a plain actor over `URLSession` rather than anything closer
/// to the stream.
///
/// ### Progress
///
/// Reported as bytes moved, not as a percentage, so the caller decides how to
/// present it. Called on every completed range, which at 8 MB a range is a
/// handful of times a second for a large file and never more often than that.
public actor CrateTransfer {
    /// How the caller learns a transfer moved.
    public typealias ProgressHandler = @Sendable (_ moved: UInt64, _ total: UInt64) -> Void

    private let transport: any CrateTransporting
    private let rangeSize: Int
    private let concurrency: Int
    /// Bytes a second this engine will not go above, or nil for no ceiling.
    private let ceilingBytesPerSecond: Double?
    /// The earliest instant the next range may leave. See ``chargeForRange(_:)``.
    private var nextRangeAt: ContinuousClock.Instant?
    /// Ranges ``fetch(id:offset:length:)`` has on the wire right now, and the
    /// fetches queued for a slot. See ``acquireFetchSlot()``.
    private var fetchesInFlight = 0
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameter rateMbps: A ceiling in megabits a second, or zero for none.
    ///   It governs both directions, because both run through ``moveRanges``
    ///   and a person who wants their transfers to leave the network alone
    ///   means it whichever way the bytes are going.
    public init(transport: any CrateTransporting,
                rangeSize: Int = CrateProtocol.maxRangeBytes,
                concurrency: Int = CrateProtocol.concurrentRanges,
                rateMbps: Int = 0) {
        self.transport = transport
        self.rangeSize = max(1, min(rangeSize, CrateProtocol.maxRangeBytes))
        self.concurrency = max(1, concurrency)
        self.ceilingBytesPerSecond = rateMbps > 0 ? Double(rateMbps) * 125_000 : nil
    }

    // MARK: - This Mac to Windows

    /// Tells the host a copied file exists, and sends nothing.
    ///
    /// This is the whole cost of a Mac-to-Windows copy: one small request, so a
    /// 2 GB copy that is never pasted on Windows never crosses the network.
    ///
    /// The host publishes a promise for what is declared here. Bytes move only
    /// when ``awaitPullRequest()`` hears that something on that side has
    /// actually read it.
    public func declare(_ file: CrateHeldFile) async throws -> CrateOffer {
        try await transport.offer(name: file.name, size: file.byteCount)
    }

    /// Tells the host a copied **folder** exists, and sends nothing.
    ///
    /// One request for the whole tree, because a set is accepted whole or refused
    /// whole: a folder arriving with files missing that nobody can name is worse
    /// than one that never arrived, and one request per entry could only ever
    /// fail half way.
    ///
    /// The answer carries the host's sanitised path for each entry and one
    /// transfer id per file, in the order declared — which is the order Explorer
    /// will fetch by index.
    public func declare(_ selection: CrateHeldSelection) async throws -> CrateOffer {
        try await transport.offerSet(name: selection.name,
                                     entries: selection.declaration())
    }

    /// Sends a file the host has already been told about and now wants.
    ///
    /// The hash is computed **after** the ranges, deliberately. Hashing first
    /// would mean reading the whole file before a single byte left the Mac. Nothing on the Windows side can tell that apart from a stalled
    /// transfer: the stream serving Explorer gives up after 45 seconds without
    /// progress, and a large file could spend that long being hashed with the
    /// progress bar still at zero. Hashing afterwards costs the same read and
    /// spends it where it cannot be mistaken for a hang.
    ///
    /// It gives up nothing. The descriptor is held open from the moment of the
    /// copy, so the bytes being hashed are the bytes that were sent — the file
    /// cannot be swapped underneath, only modified in place, and a modification
    /// fails the commit either way.
    public func send(declared id: String, from file: CrateHeldFile,
                     progress: ProgressHandler? = nil) async throws -> String {
        let total = file.byteCount

        if total > 0 {
            try await moveRanges(total: total, progress: progress) { [transport] offset, length in
                let bytes = try Self.read(file.descriptor, at: offset, length: length)
                guard bytes.count == length else { throw CrateError.transportFailed }
                try await transport.put(id: id, offset: offset, bytes: bytes)
            }
        }
        // Off the actor. This reads the whole file again, which is seconds for a
        // multi-gigabyte one, and on the actor it held every other call to this
        // engine still: the drive's reads for a paste going the other way
        // (`fetch`) queued behind it with their fetch slots.
        let descriptor = file.descriptor
        let digest = try await Task.detached(priority: .utility) {
            try Self.sha256(ofDescriptor: descriptor, length: total)
        }.value
        try Task.checkCancellation()
        return try await Self.commitSurvivingDrops(id: id) { [transport] in
            try await transport.commit(id: id, sha256: digest)
        }
    }

    /// Waits for the host to say which declared file it now needs.
    ///
    /// A long poll, because the host is a server and cannot ask. Nil means the
    /// poll came back empty and the caller should ask again.
    public func awaitPullRequest() async throws -> String? {
        try await transport.pull()
    }

    // MARK: - Windows to this Mac

    /// One range of a file the host is offering, retried and paced like every
    /// other range.
    ///
    /// This is the whole receive path now. Finder reads a pasted file through
    /// the Crate drive, piece by piece, and each piece it asks for becomes one
    /// of these; ``CrateReadAhead`` keeps a few in flight ahead of it. There is
    /// no whole-file receive and no whole-file hash any more. The hash was
    /// checked after the last byte landed, so Finder sat at 100% while the host
    /// and this Mac each read the entire file again, and a copy that was
    /// finished looked stuck. The bytes cross a pinned TLS connection, and a
    /// range that comes back the wrong length is refused and asked for again.
    ///
    /// At most ``CrateProtocol/concurrentRanges`` of these are on the wire at
    /// once per engine, whoever asks. Finder can read several files at the
    /// same time and each keeps its own window open, and the host serves every
    /// range from a small worker pool that the pull poll also uses.
    public func fetch(id: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        await acquireFetchSlot()
        defer { releaseFetchSlot() }
        try Task.checkCancellation()
        try await chargeForRange(length)
        return try await Self.moveOneRange(offset: offset, length: length) { [transport] offset, length in
            let bytes = try await transport.get(id: id, offset: offset, length: length)
            // A short range is a transport problem, and retrying it is the fix.
            guard bytes.count == length else { throw CrateError.transportFailed }
            return bytes
        }
    }

    /// Waits for one of the engine's fetch slots.
    ///
    /// Not cancellable while it waits, deliberately: a slot handed to a task
    /// that has already gone would be lost for good. A cancelled fetch still
    /// takes its turn, then gives the slot straight back at the cancellation
    /// check that follows.
    private func acquireFetchSlot() async {
        if fetchesInFlight < concurrency {
            fetchesInFlight += 1
            return
        }
        await withCheckedContinuation { fetchWaiters.append($0) }
    }

    /// Passes the slot to the next waiter, or frees it.
    private func releaseFetchSlot() {
        if fetchWaiters.isEmpty {
            fetchesInFlight -= 1
        } else {
            fetchWaiters.removeFirst().resume()
        }
    }

    // MARK: - The range engine

    /// Runs `move` over every range of `total`, `concurrency` at a time.
    ///
    /// A task group with a bounded window rather than one task per range: a
    /// 4 GB file is five hundred ranges, and five hundred simultaneous requests
    /// would be a denial of service against a host with one event thread.
    private func moveRanges(total: UInt64, progress: ProgressHandler?,
                            _ move: @escaping @Sendable (UInt64, Int) async throws -> Void) async throws {
        var offsets: [UInt64] = []
        var cursor: UInt64 = 0
        while cursor < total {
            offsets.append(cursor)
            cursor += UInt64(rangeSize)
        }

        var moved: UInt64 = 0
        var next = 0
        try await withThrowingTaskGroup(of: Int.self) { group in
            // Two synchronous halves rather than one `async` helper, and that
            // is a language constraint rather than a taste: an `async` local
            // function is `@concurrent`, so it cannot hold the task group or
            // `offsets`, both of which belong to this actor.
            func lengthOfNext() -> Int? {
                guard next < offsets.count else { return nil }
                return Int(min(UInt64(rangeSize), total - offsets[next]))
            }
            func dispatch(_ length: Int) {
                let offset = offsets[next]
                next += 1
                group.addTask {
                    try await Self.moveOneRange(offset: offset, length: length, move)
                    return length
                }
            }
            // The rate gate goes between the two, before the range is handed
            // out and not inside the child task. This is the one place a range
            // is dispatched, so the accounting is serial for free and the
            // ceiling holds across the whole concurrent window rather than
            // once per task. Written out at both call sites for the same
            // reason as above: wrapping the pair in an `async` helper would
            // make it `@concurrent` and put the group out of reach.
            for _ in 0 ..< min(concurrency, offsets.count) {
                guard let length = lengthOfNext() else { break }
                try await chargeForRange(length)
                dispatch(length)
            }
            while let length = try await group.next() {
                moved += UInt64(length)
                progress?(moved, total)
                // Cancellation is checked between ranges rather than inside
                // one: a range that is already on the wire is cheaper to finish
                // than to abandon.
                try Task.checkCancellation()
                guard let pending = lengthOfNext() else { continue }
                try await chargeForRange(pending)
                dispatch(pending)
            }
        }
    }

    /// Waits until a range of `length` bytes is allowed to leave, and books it.
    ///
    /// A leaky bucket kept as one instant rather than a token count. The two are
    /// the same arithmetic, and an instant cannot drift: every range moves the
    /// mark forward by exactly the time its bytes are worth, so a transfer that
    /// stalls does not bank credit it can spend in a burst afterwards, and one
    /// that runs flat out lands exactly on the ceiling.
    ///
    /// Booked before the sleep, so several ranges queueing here take separate
    /// slots instead of all reading the same mark and leaving together.
    ///
    /// Nothing latency-sensitive waits on this. It runs on the cooperative pool
    /// inside a transfer that is already a background copy, and the sleep is
    /// cancellable, so Finder's Cancel still lands between ranges.
    private func chargeForRange(_ length: Int) async throws {
        guard let ceiling = ceilingBytesPerSecond, length > 0 else { return }
        let now = ContinuousClock.now
        // `max` and not the stored mark alone: an idle engine starts from now,
        // not from whenever the last transfer happened to finish.
        let slot = max(now, nextRangeAt ?? now)
        nextRangeAt = slot.advanced(by: .seconds(Double(length) / ceiling))
        guard slot > now else { return }
        try await Task.sleep(until: slot, clock: .continuous)
    }

    /// Whether the gate has ever charged for anything. Nil means no ceiling was
    /// set, or nothing has moved yet.
    ///
    /// Exists so a test can assert "an unlimited transfer waited for nothing"
    /// without timing it, which measures the machine rather than the code.
    var pacingMarkForTests: ContinuousClock.Instant? { nextRangeAt }

    // MARK: - Surviving one dropped connection

    /// How many times a single range is attempted before the transfer gives up.
    ///
    /// Four, with backoff. The first retry is the one that matters: a
    /// connection the pool believed was alive fails instantly, and asking
    /// again gets a fresh one.
    private static let rangeAttempts = 4
    private static let rangeRetryDelays: [Duration] = [
        .milliseconds(120), .milliseconds(400), .seconds(1)
    ]

    /// Runs one range, retrying it rather than failing the whole transfer.
    ///
    /// ### Why this exists
    ///
    /// A 981 MB file is 118 requests. In testing, one of them
    /// failed with `URLError -1005`, the connection lost, at range 38 — and
    /// the entire transfer died with it, because a task group cancels its
    /// siblings when a child throws. The host had logged nothing: a pooled
    /// connection simply went away.
    ///
    /// That is not a bug to hunt so much as a property of networks, and it
    /// explains the shape of the failures exactly. One request nearly always
    /// works; thirty-two usually do; a hundred and eighteen usually do not,
    /// because the chance that *none* of them hits a transient drop falls off
    /// with every range added. Retrying is what makes a transfer's success
    /// independent of its length.
    ///
    /// ### Why retrying is safe
    ///
    /// A range is idempotent by construction. It names its own offset on the
    /// wire and lands through `pread`/`pwrite` at that offset, so sending one
    /// twice writes the same bytes to the same place. This is the second
    /// dividend from positional I/O; the first was not corrupting files.
    ///
    /// Authorisation and session failures are not retried. They mean this
    /// client does not own the stream or nothing is streaming, and asking
    /// again cannot change either.
    private static func moveOneRange<Result: Sendable>(
        offset: UInt64, length: Int,
        _ move: @Sendable (UInt64, Int) async throws -> Result
    ) async throws -> Result {
        var attempt = 0
        while true {
            do {
                let result = try await move(offset, length)
                if attempt > 0 {
                    ServalLog.event(.crate,
                                    "range offset=\(offset) recovered on attempt \(attempt + 1)")
                }
                return result
            } catch let error as CrateError where error.isWorthRetrying {
                attempt += 1
                guard attempt < rangeAttempts else {
                    ServalLog.failure(.crate,
                                      "range offset=\(offset) gave up after \(attempt) attempts")
                    throw error
                }
                try await Task.sleep(for: rangeRetryDelays[min(attempt - 1,
                                                               rangeRetryDelays.count - 1)])
            }
        }
    }

    /// Commits, retrying a dropped connection the way a range does.
    ///
    /// The commit is a POST, and URLSession retries no POST on its own, while
    /// the PUT ranges before it get ``moveOneRange(offset:length:_:)``. So a
    /// file whose every byte had arrived failed at its last request whenever
    /// that request drew a pooled connection the host had just closed.
    /// Measured: six files of a 3,651-entry paste lost only their commit to
    /// `URLError -1005`, the host logged none of them, and each one failed the
    /// paste in Explorer.
    ///
    /// Repeating it is safe. The host hashes the staged file again and
    /// compares, so a commit that landed and lost only its answer is confirmed
    /// the second time. A hash that disagrees is ``CrateError/corrupted``,
    /// which is not worth retrying and is not.
    private static func commitSurvivingDrops(
        id: String, _ commit: @Sendable () async throws -> String
    ) async throws -> String {
        var attempt = 0
        while true {
            do {
                let path = try await commit()
                if attempt > 0 {
                    ServalLog.event(.crate,
                                    "commit \(id) recovered on attempt \(attempt + 1)")
                }
                return path
            } catch let error as CrateError where error.isWorthRetrying {
                attempt += 1
                guard attempt < rangeAttempts else {
                    ServalLog.failure(.crate,
                                      "commit \(id) gave up after \(attempt) attempts")
                    throw error
                }
                try await Task.sleep(for: rangeRetryDelays[min(attempt - 1,
                                                               rangeRetryDelays.count - 1)])
            }
        }
    }

    // MARK: - Files

    /// Lowercase hex SHA-256, streamed rather than loaded.
    ///
    /// A 4 GB file must not become a 4 GB allocation to be hashed.
    public static func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Lowercase hex SHA-256 of exactly `length` bytes of an open file.
    ///
    /// Reads positionally, so it neither disturbs nor depends on the shared
    /// file offset — the ranges that just finished were written the same way,
    /// and a `seek` here would reintroduce precisely the race those avoid.
    ///
    /// Checking the length is the cheap half and it comes first: a transfer
    /// that ended short is caught without hashing anything.
    static func sha256(ofDescriptor descriptor: Int32, length: UInt64) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: UInt64 = 0
        while offset < length {
            let want = Int(min(UInt64(buffer.count), length - offset))
            let got: Int = try buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { throw CrateError.transportFailed }
                var read = pread(descriptor, base, want, off_t(offset))
                while read < 0, errno == EINTR {
                    read = pread(descriptor, base, want, off_t(offset))
                }
                if read < 0 { throw CrateError.transportFailed }
                return read
            }
            // Short of the declared length means the bytes are not all there,
            // whatever the ranges reported.
            guard got > 0 else { throw CrateError.corrupted }
            hasher.update(data: Data(buffer[0 ..< got]))
            offset += UInt64(got)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Positional I/O

    /// Reads are **positional**, and that is not a detail.
    ///
    /// `FileHandle.seek(toOffset:)` followed by a read is two operations
    /// against one shared file offset. Ranges here run four at a time on the
    /// same descriptor, so two of them interleave between the seek and the
    /// read and a range carries another range's bytes: every byte arrives, the
    /// length is right, and the contents are shuffled.
    ///
    /// `pread` takes the offset as an argument and never touches the shared
    /// one, so the concurrency is kept and the race is gone rather than
    /// serialised away.
    private static func read(_ descriptor: Int32, at offset: UInt64, length: Int) throws -> Data {
        var buffer = Data(count: length)
        let read: Int = try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw CrateError.transportFailed }
            var total = 0
            while total < length {
                let got = pread(descriptor, base.advanced(by: total),
                                length - total, off_t(offset) + off_t(total))
                if got < 0, errno == EINTR { continue }
                if got < 0 {
                    // errno, not a bare enum. A file that moved, a volume that
                    // went away and a sandbox refusal are three different
                    // problems that reached the overlay as one word.
                    ServalLog.failure(.crate,
                                      "read at offset=\(offset) failed: errno \(errno) \(String(cString: strerror(errno)))")
                    throw CrateError.transportFailed
                }
                if got == 0 { break }
                total += got
            }
            return total
        }
        return read == length ? buffer : buffer.prefix(read)
    }
}
