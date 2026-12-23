import Foundation

/// The key the host's current desktop session was launched with, kept on disk
/// so the next Serval process can rejoin that session instead of replacing it.
///
/// A session is encrypted end to end with the `rikey` its `/launch` carried,
/// and `/resume` only works for a client that still has that key; see
/// `StreamController.begin()`. The controller keeps the key in memory for its
/// own reconnects, and that copy dies with the process. A crash or a force
/// quit mid-stream therefore left the host holding a session nothing could
/// rejoin, and the next launch had to stop it and start a new one, losing
/// whatever the desktop had open. This file is the difference: one entry per
/// host, written when a launch or resume succeeds, removed when the session is
/// ended on purpose, so a relaunched Serval can pick the stream back up.
///
/// The file lives beside `hosts.json` rather than in the Keychain. The key is
/// worth little on its own: every `/launch`, `/resume`, and `/cancel` is
/// authenticated with the paired client certificate, whose private key is in
/// the Keychain, so this file cannot get anyone into the session. What it
/// could do is decrypt a packet capture of the session it names, which is why
/// it is written owner-only and erased the moment its session is closed.
/// The Keychain would also survive CI, where `KeychainIdentityStore` is
/// untestable; a key that changes with every stream earns its tests.
///
/// Reads and writes go to the file every call rather than through a cached
/// array. Calls happen a handful of times per stream, two instances (an old
/// controller finishing while a new one starts) stay coherent for free, and
/// there is no load-before-mutate ordering to get wrong.
public actor SessionKeyStore {

    private let directory: URL
    private let fileURL: URL

    /// - Parameter directory: Where `session-keys.json` lives. Pass nil for
    ///   the default Application Support location.
    public init(directory: URL? = nil) {
        let resolved = directory
            ?? URL.applicationSupportDirectory.appending(path: "Serval", directoryHint: .isDirectory)
        self.directory = resolved
        self.fileURL = resolved.appending(path: "session-keys.json")
    }

    /// One host's live-session key, in the two parts `RemoteInputKey` carries.
    private struct Entry: Codable {
        var key: Data
        var keyID: Int32
    }

    /// The key the host's session was started with, or nil when no launch
    /// wrote one down or a deliberate end erased it.
    public func key(for hostID: UUID) -> RemoteInputKey? {
        guard let entry = load()[hostID.uuidString] else { return nil }
        return RemoteInputKey(key: entry.key, keyID: entry.keyID)
    }

    /// Records the key `hostID`'s session was just started with, replacing
    /// whatever an earlier session left.
    public func remember(_ key: RemoteInputKey, for hostID: UUID) {
        var entries = load()
        entries[hostID.uuidString] = Entry(key: key.key, keyID: key.keyID)
        save(entries)
    }

    /// Erases `hostID`'s entry. Forgetting a host that has none is a no-op and
    /// does not rewrite the file.
    public func forget(for hostID: UUID) {
        var entries = load()
        guard entries.removeValue(forKey: hostID.uuidString) != nil else { return }
        save(entries)
    }

    /// The whole file, or empty when it is missing or unreadable. Unreadable
    /// is logged and then treated as empty on purpose: the fallback on every
    /// path is a fresh launch, and the next `remember` rewrites the file
    /// whole, so corruption heals instead of wedging startup.
    private func load() -> [String: Entry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode([String: Entry].self, from: data)
        } catch {
            ServalLog.failure(.sessionKeyStoreFailed,
                              "could not read \(fileURL.lastPathComponent): \(error)")
            return [:]
        }
    }

    private func save(_ entries: [String: Entry]) {
        // Unique temp name and a rename, same as HostStore: two stores
        // over one directory must not interleave half-written bytes.
        let tempURL = directory.appending(path: ".session-keys.json.\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(entries)
            try data.write(to: tempURL)
            // Owner-only before the file becomes visible under its real name.
            // hosts.json does not bother; this file holds key material.
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: tempURL.path)
            guard rename(tempURL.path, fileURL.path) == 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                throw POSIXError(code)
            }
        } catch {
            // Key material must not linger in a temp file after a failed save.
            try? FileManager.default.removeItem(at: tempURL)
            // A failed save must not touch the stream that triggered it. The
            // cost lands later and smaller: an unexpected exit will not be
            // resumable, which is the state every stream was in before this
            // file existed.
            ServalLog.failure(.sessionKeyStoreFailed,
                              "could not save \(fileURL.lastPathComponent): \(error)")
        }
    }
}
