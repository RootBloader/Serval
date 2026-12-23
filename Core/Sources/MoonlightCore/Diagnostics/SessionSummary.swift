import Foundation

/// What the latest stream attempt came to, durable across launches.
///
/// The `SES-003` log line answers this only for attempts that streamed long
/// enough to collect two samples, only within the current launch (the app log
/// is truncated at startup), and only after the log queue has flushed. This
/// record exists so "what happened last time" has an answer that includes a
/// failed connect, a sub-two-second session, and the launch before this one —
/// which are exactly the attempts somebody asks a diagnostics readout about.
public struct SessionSummary: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// The session streamed and the ending was not a failure: the user
        /// left, the host closed it, or this Mac slept.
        case completed
        /// The attempt broke: a start that was refused, a stage that failed,
        /// or a connection that dropped.
        case failed
    }

    public var outcome: Outcome
    public var hostName: String
    /// When the attempt opened, wall clock, before any request went out.
    public var startedAt: Date
    public var endedAt: Date
    /// Seconds actually spent streaming; 0 for an attempt that never
    /// connected.
    public var streamedSeconds: Double
    /// The diagnostic code the ending was logged under, like "SES-040".
    public var endingCode: String?
    public var endingTitle: String?
    public var endingMessage: String?
    /// The `SES-003` measurement line, when the attempt streamed long enough
    /// to have one. Nil for failed connects and very short sessions.
    public var statsLine: String?

    public init(outcome: Outcome,
                hostName: String,
                startedAt: Date,
                endedAt: Date,
                streamedSeconds: Double,
                endingCode: String? = nil,
                endingTitle: String? = nil,
                endingMessage: String? = nil,
                statsLine: String? = nil) {
        self.outcome = outcome
        self.hostName = hostName
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.streamedSeconds = streamedSeconds
        self.endingCode = endingCode
        self.endingTitle = endingTitle
        self.endingMessage = endingMessage
        self.statsLine = statsLine
    }
}

/// JSON persistence for the latest attempt, beside `hosts.json`.
///
/// Synchronous like `InputBindingStore` and for the same reason: one small
/// document, a main-actor caller, written once per attempt. Synchronous is
/// also the point of the file — a Shortcut that stops a stream and reads the
/// summary in its next step must find the record already on disk when the
/// stop returns, with no async log queue between the write and the reader.
public struct SessionSummaryStore: Sendable {
    private let directory: URL
    private let fileURL: URL

    /// - Parameter directory: Where `session-summary.json` lives. Pass nil for
    ///   the default Application Support location.
    public init(directory: URL? = nil) {
        let resolved = directory
            ?? URL.applicationSupportDirectory.appending(path: "Serval", directoryHint: .isDirectory)
        self.directory = resolved
        self.fileURL = resolved.appending(path: "session-summary.json")
    }

    /// The latest attempt, or nil when none has been recorded. Unreadable is
    /// logged and then treated as absent on purpose: the next save rewrites
    /// the file whole, so corruption heals instead of wedging the readout.
    public func load() -> SessionSummary? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(SessionSummary.self, from: data)
        } catch {
            ServalLog.failure(.sessionSummaryStoreFailed,
                              "could not read \(fileURL.lastPathComponent): \(error)")
            return nil
        }
    }

    /// Replaces the record. A failed save is logged and swallowed: it must
    /// not touch the teardown that triggered it, and the cost is only that
    /// the last attempt goes unanswered, which is where every attempt was
    /// before this file existed.
    public func save(_ summary: SessionSummary) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(summary).write(to: fileURL, options: .atomic)
        } catch {
            ServalLog.failure(.sessionSummaryStoreFailed,
                              "could not save \(fileURL.lastPathComponent): \(error)")
        }
    }
}
