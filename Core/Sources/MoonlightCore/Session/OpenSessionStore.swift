import Foundation

/// The hosts holding a desktop session this Mac started, kept on disk so the
/// next Serval process can rejoin one instead of replacing it.
///
/// The controller remembers the same thing in memory for its own reconnects,
/// and that dies with the process. A crash or a force quit mid-stream would
/// leave the next launch unable to tell its own session from another device's,
/// and it stops one it doesn't know, losing whatever the desktop had open. A
/// host is written here when a launch or resume succeeds and removed when the
/// session is ended on purpose.
///
/// No key is kept: every connection makes its own; see ``ConnectionKeys``.
///
/// Reads and writes go to the file every call rather than through a cached
/// set. Calls happen a handful of times per stream, two instances (an old
/// controller finishing while a new one starts) stay coherent for free, and
/// there is no load-before-mutate ordering to get wrong.
public actor OpenSessionStore {

    private let directory: URL
    private let fileURL: URL

    /// - Parameter directory: Where `open-sessions.json` lives. Pass nil for
    ///   the default Application Support location.
    public init(directory: URL? = nil) {
        let resolved = directory
            ?? URL.applicationSupportDirectory.appending(path: "Serval", directoryHint: .isDirectory)
        self.directory = resolved
        self.fileURL = resolved.appending(path: "open-sessions.json")
        // Through 1.13.1 this list was a file of session keys. Nothing reads
        // it now, and a key that is still on disk can decrypt a capture.
        try? FileManager.default.removeItem(at: resolved.appending(path: "session-keys.json"))
    }

    /// Whether this Mac started the session `hostID` is holding.
    public func contains(_ hostID: UUID) -> Bool {
        load().contains(hostID)
    }

    /// Records that `hostID` is holding a session this Mac started.
    public func remember(_ hostID: UUID) {
        var hosts = load()
        guard hosts.insert(hostID).inserted else { return }
        save(hosts)
    }

    /// Erases `hostID`'s entry. Forgetting a host that has none is a no-op and
    /// does not rewrite the file.
    public func forget(_ hostID: UUID) {
        var hosts = load()
        guard hosts.remove(hostID) != nil else { return }
        save(hosts)
    }

    /// The whole file, or empty when it is missing or unreadable. Unreadable
    /// is logged and then treated as empty on purpose: the fallback on every
    /// path is a fresh launch, and the next `remember` rewrites the file
    /// whole, so corruption heals instead of wedging startup.
    private func load() -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            return try JSONDecoder().decode(Set<UUID>.self, from: Data(contentsOf: fileURL))
        } catch {
            ServalLog.failure(.openSessionStoreFailed,
                              "could not read \(fileURL.lastPathComponent): \(error)")
            return []
        }
    }

    private func save(_ hosts: Set<UUID>) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Atomic, so two stores over one directory can't interleave.
            try JSONEncoder().encode(hosts).write(to: fileURL, options: .atomic)
        } catch {
            // A failed save must not touch the stream that triggered it. The
            // cost lands later and smaller: a session left by an unexpected
            // exit is replaced instead of rejoined.
            ServalLog.failure(.openSessionStoreFailed,
                              "could not save \(fileURL.lastPathComponent): \(error)")
        }
    }
}
