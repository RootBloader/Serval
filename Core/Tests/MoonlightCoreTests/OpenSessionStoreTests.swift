import Foundation
import MoonlightCore
import Testing

@Suite struct OpenSessionStoreTests {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "OpenSessionStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The case the store exists for: the process that started the session is
    /// gone, and a second instance reads the file cold.
    @Test func aHostSurvivesIntoASecondInstance() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = UUID()

        await OpenSessionStore(directory: directory).remember(host)

        let reopened = OpenSessionStore(directory: directory)
        #expect(await reopened.contains(host))
        #expect(await !reopened.contains(UUID()))
    }

    @Test func forgetErasesOnlyThatHost() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = UUID()
        let dropped = UUID()
        let store = OpenSessionStore(directory: directory)
        await store.remember(kept)
        await store.remember(dropped)

        await store.forget(dropped)

        #expect(await !store.contains(dropped))
        #expect(await store.contains(kept))
    }

    @Test func forgettingAnUnknownHostWritesNothing() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OpenSessionStore(directory: directory)

        await store.forget(UUID())

        let fileURL = directory.appending(path: "open-sessions.json")
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// Corruption reads as empty and the next remember heals the file, so a
    /// truncated write can never wedge a launch.
    @Test func unreadableFileReadsAsEmptyAndHeals() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "open-sessions.json")
        try Data("not json {".utf8).write(to: fileURL)
        let host = UUID()
        let store = OpenSessionStore(directory: directory)

        #expect(await !store.contains(host))
        await store.remember(host)
        #expect(await store.contains(host))
    }

    /// Serval 1.13.1 and older kept each session's key in this file.
    @Test func theOldKeyFileIsRemoved() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appending(path: "session-keys.json")
        try Data("{}".utf8).write(to: old)

        _ = OpenSessionStore(directory: directory)

        #expect(!FileManager.default.fileExists(atPath: old.path))
    }
}
