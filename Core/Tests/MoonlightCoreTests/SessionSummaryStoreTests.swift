import Foundation
import MoonlightCore
import Testing

@Suite struct SessionSummaryStoreTests {

    private func makeTempDirectory() throws -> URL {
        // `serval-summary-` so Scripts/test-core.sh sweeps what a killed run
        // leaves behind.
        let url = FileManager.default.temporaryDirectory
            .appending(path: "serval-summary-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Dates on whole seconds: the file stores ISO 8601 so it can be read by
    /// hand, and that drops sub-second precision on the way through.
    private func makeSummary(outcome: SessionSummary.Outcome = .completed) -> SessionSummary {
        SessionSummary(outcome: outcome,
                       hostName: "GAMING-PC",
                       startedAt: Date(timeIntervalSince1970: 1_753_000_000),
                       endedAt: Date(timeIntervalSince1970: 1_753_000_600),
                       streamedSeconds: 594,
                       endingCode: "SES-002",
                       endingTitle: "Stopped streaming",
                       endingMessage: "The desktop session was closed on GAMING-PC.",
                       statsLine: "SUMMARY target=GAMING-PC fps=119.6/120.1")
    }

    /// The case the store exists for: the process that wrote the record is
    /// gone, and the next launch reads the file cold.
    @Test func recordSurvivesIntoASecondInstance() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let summary = makeSummary()

        SessionSummaryStore(directory: directory).save(summary)

        #expect(SessionSummaryStore(directory: directory).load() == summary)
    }

    /// A failed connect has no stats line and carries the failure's code; every
    /// field it does have must come back.
    @Test func aFailedAttemptRoundTrips() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionSummaryStore(directory: directory)
        var summary = makeSummary(outcome: .failed)
        summary.streamedSeconds = 0
        summary.endingCode = "SES-040"
        summary.endingTitle = "Could not start Desktop"
        summary.statsLine = nil

        store.save(summary)

        #expect(store.load() == summary)
    }

    @Test func theLatestSaveWins() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionSummaryStore(directory: directory)
        store.save(makeSummary())
        let failed = makeSummary(outcome: .failed)

        store.save(failed)

        #expect(store.load() == failed)
    }

    @Test func loadingWithNoFileIsNil() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(SessionSummaryStore(directory: directory).load() == nil)
    }

    /// Corruption reads as absent and the next save heals the file, so a
    /// truncated write can never wedge the readout.
    @Test func unreadableFileReadsAsNilAndHeals() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "session-summary.json")
        try Data("not json {".utf8).write(to: fileURL)
        let store = SessionSummaryStore(directory: directory)
        let summary = makeSummary()

        #expect(store.load() == nil)
        store.save(summary)
        #expect(store.load() == summary)
    }
}
