import Foundation
import MoonlightCore

/// Serval's end of the Crate drive's socket.
///
/// ### What it serves
///
/// Three requests from the drive extension, described in ``CrateDriveWire``:
/// the list of copies on offer, the bytes of one entry, and a connection to hold
/// open so the drive can tell when Serval has ended. The list is kept
/// here, in memory, and nowhere else. Bytes come from the PC through the
/// stream's ``CrateTransfer`` and a ``CrateReadAhead`` per file, so Finder's
/// copy reads ahead of itself without anything touching the disk.
///
/// ### Threads
///
/// None of it runs on the main thread or on any stream thread. Connections are
/// accepted on a thread of their own and answered on a concurrent queue; a read
/// hands off to the cooperative pool for its bytes and comes back to the queue
/// to write them. A slow paste can hold a queue thread in `write`, never a
/// frame.
///
/// ### Left behind by a force quit
///
/// Only the socket file, and ``start()`` removes it before binding. The drive's
/// open connection closes with the process, and the drive unmounts.
nonisolated final class CrateDriveServer: @unchecked Sendable {
    /// One copy on offer, with the transfer behind each of its entries.
    struct Offered: Sendable {
        let copy: CrateDriveWire.Copy
        /// Parallel to `copy.entries`: the host's transfer id, empty for a
        /// directory.
        let transfers: [String]
    }

    private let lock = NSLock()
    private var offered: [Offered] = []
    private var loggedReadCopies: Set<String> = []
    /// Random at every launch, never zero. The drive remembers the last
    /// generation it saw, and a Serval that relaunched and counted up from one
    /// again could land on the same number with different copies on offer:
    /// the drive would be told "unchanged" and keep showing the old ones.
    /// Zero is what a drive that has nothing asks with.
    private var generation = UInt64.random(in: 1 ... UInt64.max / 2)
    private var cachedManifest: (generation: UInt64, body: Data)?
    private var engine: CrateTransfer?
    private var readers: [String: (reader: CrateReadAhead, used: ContinuousClock.Instant)] = [:]
    private var listener: Int32 = -1
    private var socketPath: String?
    private var warnedAboutForeignDrive = false
    private var foreignDriveSeen = false
    /// The connection the mounted drive holds open, or -1. The drive's extension
    /// exits when it closes, and macOS then unmounts the drive.
    private var watcher: Int32 = -1

    private let queue = DispatchQueue(label: "com.rootbloader.serval.crate-drive",
                                      qos: .userInitiated, attributes: .concurrent)

    /// A read that has not produced its bytes by now is answered with an
    /// error, so Finder reports a failed copy instead of waiting on a range the
    /// transfer engine is still retrying. Longer than one range at the slowest
    /// ceiling the settings allow.
    private static let readDeadline: Duration = .seconds(90)
    /// A file nobody has read for this long has its read-ahead closed.
    private static let idleReader: Duration = .seconds(60)

    var isListening: Bool { lock.withLock { listener >= 0 } }

    /// Whether a drive from another build has asked for anything since the
    /// last time this was read. The next mount check remounts it.
    func takeForeignDriveSeen() -> Bool {
        lock.withLock {
            defer { foreignDriveSeen = false; warnedAboutForeignDrive = false }
            return foreignDriveSeen
        }
    }

    // MARK: - Lifetime

    /// Binds the socket and starts accepting. Removes whatever an earlier run
    /// left at the path first; that run cannot be using it, because only one
    /// Serval runs at a time and this is it.
    @discardableResult
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard listener < 0 else { return true }
        guard CrateDriveWire.appGroup != nil else {
            ServalLog.event(.crate,
                            "Crate drive unavailable: this build has no app group, which a "
                            + "build signed without a team cannot have")
            return false
        }
        guard let path = CrateDriveWire.socketPath else {
            ServalLog.failure(.crate,
                              "Crate drive unavailable: the app group container is missing or its "
                              + "path is too long for a socket")
            return false
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            ServalLog.failure(.crate, "Crate drive socket: errno \(errno)")
            return false
        }
        var address = CrateDriveWire.address(for: path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            ServalLog.failure(.crate,
                              "Crate drive socket could not listen at \(path): errno \(errno) "
                              + String(cString: strerror(errno)))
            close(fd)
            return false
        }
        listener = fd
        socketPath = path
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "Crate drive accept"
        thread.qualityOfService = .userInitiated
        thread.start()
        ServalLog.event(.crate, "Crate drive socket listening")
        return true
    }

    /// Stops listening, removes the socket file and lets the drive go. Called
    /// at quit.
    func stop() {
        let (fd, path) = lock.withLock { () -> (Int32, String?) in
            defer { listener = -1; socketPath = nil }
            return (listener, socketPath)
        }
        if fd >= 0 { close(fd) }
        if let path { unlink(path) }
        clear()
        releaseDrive()
    }

    /// Unmounts the drive by closing the connection it holds open. False if no
    /// drive holds one; a drive from Serval 1.13.2 or older never does.
    @discardableResult
    func releaseDrive() -> Bool {
        let fd = lock.withLock { () -> Int32 in
            defer { watcher = -1 }
            return watcher
        }
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let connection = accept(fd, nil, nil)
            if connection < 0 {
                switch errno {
                case EINTR, ECONNABORTED:
                    continue
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    // Out of descriptors or memory for the moment, which a big
                    // file copy or a busy stream can cause. Returning here
                    // ended the accept thread for good while `isListening`
                    // still said yes, and every later drive read hung.
                    usleep(100_000)
                    continue
                default:
                    return
                }
            }
            queue.async { [weak self] in
                guard let self else {
                    close(connection)
                    return
                }
                self.answer(connection)
            }
        }
    }

    // MARK: - What is on offer

    /// The engine for the stream that is running, or nil for none. Reads
    /// arriving with no engine fail, which is what a copy offered by a stream
    /// that has ended should do.
    func setEngine(_ crate: CrateTransfer?) {
        let closing = lock.withLock { () -> [CrateReadAhead] in
            // Transfer ids belong to the stream that was given them, and the
            // host numbers them again with each session. A copy left from an
            // earlier engine would ask this one for ids that are now other
            // files, or none. Same engine again (a re-arm) keeps its copies.
            if engine !== crate, !offered.isEmpty {
                generation += 1
                offered.removeAll()
                loggedReadCopies.removeAll()
            }
            engine = crate
            defer { readers.removeAll() }
            return readers.values.map(\.reader)
        }
        for reader in closing { Task { await reader.close() } }
    }

    /// Adds a copy, keeping the newest `keeping`, and any older one that is
    /// still being read.
    ///
    /// The one before stays because a paste already under way must survive
    /// somebody copying something else a second later. One being read stays
    /// whatever its age: a gigabyte paste takes long enough for two more copies
    /// to happen on the PC, and dropping it would fail the paste halfway.
    func publish(_ copy: Offered, keeping: Int) {
        let closing = lock.withLock { () -> [CrateReadAhead] in
            offered.append(copy)
            var gone: [Offered] = []
            if offered.count > keeping {
                let now = ContinuousClock.now
                let older = offered.prefix(offered.count - keeping)
                let newest = offered.suffix(keeping)
                let reading = older.filter { copy in
                    copy.transfers.contains { id in
                        guard let held = readers[id] else { return false }
                        return now - held.used < Self.idleReader
                    }
                }
                let readingFolders = Set(reading.map(\.copy.folder))
                gone = older.filter { !readingFolders.contains($0.copy.folder) }
                offered = reading + newest
            }
            generation += 1
            for dropped in gone {
                loggedReadCopies.remove(dropped.copy.folder)
            }
            let dead = Set(gone.flatMap(\.transfers))
            var closing: [CrateReadAhead] = []
            for id in dead where readers[id] != nil {
                closing.append(readers.removeValue(forKey: id)!.reader)
            }
            return closing
        }
        for reader in closing { Task { await reader.close() } }
    }

    /// Takes everything off offer. The drive shows an empty root the next time
    /// anything looks at it.
    func clear() {
        let closing = lock.withLock { () -> [CrateReadAhead] in
            if !offered.isEmpty { generation += 1 }
            offered.removeAll()
            loggedReadCopies.removeAll()
            defer { readers.removeAll() }
            return readers.values.map(\.reader)
        }
        for reader in closing { Task { await reader.close() } }
    }

    // MARK: - Answering the drive

    private func answer(_ fd: Int32) {
        CrateDriveWire.configure(fd, receiveTimeout: 10, sendTimeout: 30)
        guard let magic = CrateDriveWire.receiveInteger(fd, as: UInt32.self),
              let operation = CrateDriveWire.receiveInteger(fd, as: UInt8.self) else {
            close(fd)
            return
        }
        guard magic == CrateDriveWire.magic else {
            let first = lock.withLock { () -> Bool in
                foreignDriveSeen = true
                defer { warnedAboutForeignDrive = true }
                return !warnedAboutForeignDrive
            }
            if first {
                ServalLog.failure(.crate,
                                  "a Crate drive from another Serval build asked for files; "
                                  + "it gets nothing, and is remounted at the next copy or stream")
            }
            close(fd)
            return
        }
        switch operation {
        case CrateDriveWire.listOperation:
            answerList(fd)
            close(fd)
        case CrateDriveWire.readOperation:
            answerRead(fd)
        case CrateDriveWire.watchOperation:
            answerWatch(fd)
        default:
            close(fd)
        }
    }

    /// Keeps the connection. Answered before it's stored, so nothing writes to
    /// it once ``stop()`` can close it.
    private func answerWatch(_ fd: Int32) {
        guard CrateDriveWire.send(fd, Data([CrateDriveWire.ok])) else {
            close(fd)
            return
        }
        // Closed if Serval is already quitting. Otherwise this drive replaces
        // the last one, whose connection is over.
        let finished = lock.withLock { () -> Int32 in
            guard listener >= 0 else { return fd }
            defer { watcher = fd }
            return watcher
        }
        if finished >= 0 { close(finished) }
    }

    private func answerList(_ fd: Int32) {
        guard let known = CrateDriveWire.receiveInteger(fd, as: UInt64.self) else { return }
        let reply: Data = lock.withLock {
            if known == generation {
                return Data([CrateDriveWire.unchanged])
            }
            let body: Data
            if let cachedManifest, cachedManifest.generation == generation {
                body = cachedManifest.body
            } else {
                body = (try? JSONEncoder().encode(
                    CrateDriveWire.Manifest(copies: offered.map(\.copy)))) ?? Data()
                cachedManifest = (generation, body)
            }
            var reply = Data([CrateDriveWire.manifest])
            CrateDriveWire.append(generation, to: &reply)
            CrateDriveWire.append(UInt32(body.count), to: &reply)
            reply.append(body)
            return reply
        }
        _ = CrateDriveWire.send(fd, reply)
    }

    private func answerRead(_ fd: Int32) {
        guard let folderLength = CrateDriveWire.receiveInteger(fd, as: UInt16.self),
              let folderBytes = CrateDriveWire.receive(fd, count: Int(folderLength)),
              let folder = String(data: folderBytes, encoding: .utf8),
              let entry = CrateDriveWire.receiveInteger(fd, as: UInt32.self),
              let offset = CrateDriveWire.receiveInteger(fd, as: UInt64.self),
              let length = CrateDriveWire.receiveInteger(fd, as: UInt32.self) else {
            close(fd)
            return
        }
        let wanted = min(Int(length), CrateDriveWire.maxReadBytes)

        let lookup = lock.withLock { () -> Result<(CrateReadAhead, Int, Bool), POSIXError> in
            guard let copy = offered.first(where: { $0.copy.folder == folder }),
                  Int(entry) < copy.transfers.count,
                  !copy.transfers[Int(entry)].isEmpty else {
                return .failure(POSIXError(.ENOENT))
            }
            guard let engine else { return .failure(POSIXError(.EIO)) }
            let transfer = copy.transfers[Int(entry)]
            let described = copy.copy.entries[Int(entry)]
            let firstRead = loggedReadCopies.insert(folder).inserted
            let entryCount = copy.copy.entries.count
            let now = ContinuousClock.now
            // Read-aheads nobody has touched for a while go first, so a folder of
            // ten thousand files does not keep ten thousand of them.
            for (id, held) in readers where now - held.used > Self.idleReader {
                readers.removeValue(forKey: id)
                Task { await held.reader.close() }
            }
            if let held = readers[transfer] {
                readers[transfer] = (held.reader, now)
                return .success((held.reader, entryCount, firstRead))
            }
            let reader = CrateReadAhead(transfer: engine, transferID: transfer,
                                        size: described.size)
            readers[transfer] = (reader, now)
            return .success((reader, entryCount, firstRead))
        }

        let reader: CrateReadAhead
        let entryCount: Int
        let firstRead: Bool
        switch lookup {
        case .failure(let error):
            if error.code == .EIO {
                ServalLog.failure(.crate,
                                  "drive read in \(folder) refused: no stream is running")
            }
            respond(fd, .failure(error))
            return
        case .success(let found):
            (reader, entryCount, firstRead) = found
        }

        if firstRead {
            ServalLog.event(.crate, "paste reading \(folder) from the PC (\(entryCount) entr(ies))")
        }
        Self.withDeadline(Self.readDeadline) {
            try await reader.read(offset: offset, length: wanted)
        } done: { [weak self] result in
            guard let self else {
                close(fd)
                return
            }
            self.queue.async {
                switch result {
                case .success(let bytes):
                    self.respond(fd, .success(bytes))
                case .failure(let error):
                    ServalLog.failure(.crate,
                                      "drive read in \(folder) entry \(entry) at \(offset) failed: \(error)")
                    self.respond(fd, .failure(POSIXError(.EIO)))
                }
            }
        }
    }

    /// Writes one read answer and closes the connection.
    private func respond(_ fd: Int32, _ result: Result<Data, POSIXError>) {
        defer { close(fd) }
        switch result {
        case .success(let bytes):
            var header = Data([CrateDriveWire.ok])
            CrateDriveWire.append(UInt32(bytes.count), to: &header)
            guard CrateDriveWire.send(fd, header) else { return }
            _ = CrateDriveWire.send(fd, bytes)
        case .failure(let error):
            _ = CrateDriveWire.send(fd, Data([UInt8(clamping: error.code.rawValue)]))
        }
    }

    /// Runs `operation`, and reports whichever comes first: its result, or the
    /// deadline passing.
    ///
    /// Not a task group. A group waits for every child before it returns, and
    /// a read waiting on a range cannot be interrupted, so the deadline would
    /// only ever arrive after the thing it was meant to cut short. The
    /// operation keeps running after a timeout and its answer is dropped.
    private static func withDeadline(
        _ deadline: Duration,
        _ operation: @escaping @Sendable () async throws -> Data,
        done: @escaping @Sendable (Result<Data, Error>) -> Void
    ) {
        let once = Once()
        let timer = Task.detached {
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled else { return }
            if once.claim() { done(.failure(CrateError.transportFailed)) }
        }
        Task.detached(priority: .userInitiated) {
            // Claimed before the timer is cancelled, so a timer woken by its
            // own cancellation can never report a timeout for a read that won.
            do {
                let bytes = try await operation()
                if once.claim() { done(.success(bytes)) }
            } catch {
                if once.claim() { done(.failure(error)) }
            }
            timer.cancel()
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.withLock {
                defer { claimed = true }
                return !claimed
            }
        }
    }
}
