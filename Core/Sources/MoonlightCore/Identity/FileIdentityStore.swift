import Foundation

/// Identity storage as two DER files in a directory. Cannot back a
/// `SecIdentity`, so the app proper never uses it; it exists so tests can
/// exercise ``ClientIdentity`` persistence without touching the Keychain.
public struct FileIdentityStore: IdentityStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var certificateURL: URL {
        directory.appendingPathComponent("client-certificate.der", isDirectory: false)
    }

    private var privateKeyURL: URL {
        directory.appendingPathComponent("client-private-key.der", isDirectory: false)
    }

    public func load() throws -> StoredIdentity? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: certificateURL.path),
              fileManager.fileExists(atPath: privateKeyURL.path) else {
            return nil
        }
        return StoredIdentity(
            certificateDER: try Data(contentsOf: certificateURL),
            privateKeyDER: try Data(contentsOf: privateKeyURL)
        )
    }

    public func save(_ identity: StoredIdentity) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try identity.certificateDER.write(to: certificateURL, options: .atomic)
        try identity.privateKeyDER.write(to: privateKeyURL, options: .atomic)
    }
}
