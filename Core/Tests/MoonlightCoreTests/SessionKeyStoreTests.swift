import Foundation
import MoonlightCore
import Testing

@Suite struct SessionKeyStoreTests {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "SessionKeyStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The case the store exists for: the process that remembered the key is
    /// gone, and a second instance reads the file cold.
    @Test func keySurvivesIntoASecondInstance() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = UUID()
        let key = RemoteInputKey.random()

        await SessionKeyStore(directory: directory).remember(key, for: host)

        let reopened = SessionKeyStore(directory: directory)
        #expect(await reopened.key(for: host) == key)
    }

    @Test func rememberReplacesTheEarlierKeyForTheSameHost() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = UUID()
        let store = SessionKeyStore(directory: directory)

        await store.remember(.random(), for: host)
        let second = RemoteInputKey.random()
        await store.remember(second, for: host)

        #expect(await store.key(for: host) == second)
    }

    @Test func forgetErasesOnlyThatHost() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = UUID()
        let dropped = UUID()
        let keptKey = RemoteInputKey.random()
        let store = SessionKeyStore(directory: directory)
        await store.remember(keptKey, for: kept)
        await store.remember(.random(), for: dropped)

        await store.forget(for: dropped)

        #expect(await store.key(for: dropped) == nil)
        #expect(await store.key(for: kept) == keptKey)
    }

    @Test func forgettingAnUnknownHostWritesNothing() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionKeyStore(directory: directory)

        await store.forget(for: UUID())

        let fileURL = directory.appending(path: "session-keys.json")
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// Corruption reads as empty and the next remember heals the file, so a
    /// truncated write can never wedge a launch.
    @Test func unreadableFileReadsAsEmptyAndHeals() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "session-keys.json")
        try Data("not json {".utf8).write(to: fileURL)
        let host = UUID()
        let key = RemoteInputKey.random()
        let store = SessionKeyStore(directory: directory)

        #expect(await store.key(for: host) == nil)
        await store.remember(key, for: host)
        #expect(await store.key(for: host) == key)
    }

    /// The file holds key material, so it is created owner-only.
    @Test func fileIsWrittenOwnerOnly() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionKeyStore(directory: directory)

        await store.remember(.random(), for: UUID())

        let fileURL = directory.appending(path: "session-keys.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)
    }
}
