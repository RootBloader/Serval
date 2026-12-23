import Foundation
import os

/// A plain-text log file, written off the threads that produce it.
///
/// Two live at once: ``shared`` is the app-lifetime main log, and each stream
/// opens its own for the core's chronological account. Both work the same way,
/// and both stay off the hot path: every producer, including the C core's
/// real-time log threads, pays one `Date()` and one `async` enqueue and returns;
/// the formatting, the collapse decision, and the disk write happen later, on a
/// serial queue. A stream must never wait on its own logging. `@unchecked
/// Sendable` is sound because nothing outside `queue` reads or writes the
/// mutable members.
public final class DiagnosticsLog: @unchecked Sendable {
    /// The app-lifetime main log.
    public static let shared = DiagnosticsLog()

    /// The running stream's chronological log, when one is open. The core writes
    /// its own lines from its own threads, so the reference is guarded.
    private static let activeStreamLock = OSAllocatedUnfairLock<DiagnosticsLog?>(initialState: nil)

    /// Points the core's own lines at the running stream's log. Set when a
    /// stream opens its log, cleared when it closes, so `[CORE]` lines land in
    /// the stream that produced them rather than in the app-level main log.
    public static func setActiveStream(_ log: DiagnosticsLog?) {
        activeStreamLock.withLock { $0 = log }
    }

    /// Writes to the active stream's log, or the main log if no stream is
    /// running. The core calls this from its own threads; the lock guards only
    /// the reference read, not the write.
    public static func writeToActiveStream(_ message: String) {
        let target = activeStreamLock.withLock { $0 } ?? shared
        target.write(message)
    }

    private let queue = DispatchQueue(label: "com.rootbloader.serval.diagnostics-log", qos: .utility)
    /// Touched only on `queue`.
    private var handle: FileHandle?
    /// Touched only on `queue`. `DateFormatter` is not `Sendable`; confinement
    /// to the serial queue is what makes sharing this one instance safe.
    private let formatter: DateFormatter

    // Consecutive-identical collapse, touched only on `queue`. The core logs the
    // same line many times in a row while it waits for an IDR frame after loss,
    // which would flood the file; the first occurrence is written at once so
    // normal lines never lag, the repeats are counted, and a single "repeated N
    // more times" note lands when a different line arrives.
    private var lastMessage: String?
    private var suppressed = 0
    private var lastStamp = Date.distantPast

    public init() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.formatter = formatter
    }

    /// Opens the log fresh, discarding any previous file at this path. Safe to
    /// call again; a second call reopens and truncates. Returns false when the
    /// file can't be created, so the caller can route lines elsewhere instead
    /// of writing to nothing.
    @discardableResult
    public func start(at url: URL) -> Bool {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let opened = try? FileHandle(forWritingTo: url) else { return false }
        queue.async {
            self.lastMessage = nil
            self.suppressed = 0
            try? self.handle?.close()
            self.handle = opened
        }
        return true
    }

    /// Appends one line. The caller pays a timestamp read and an enqueue;
    /// formatting, the collapse decision, and the disk write run on the queue. A
    /// no-op until ``start(at:)`` has opened the file.
    public func write(_ message: String) {
        let stamp = Date()
        queue.async {
            guard self.handle != nil else { return }
            if message == self.lastMessage {
                self.suppressed += 1
                self.lastStamp = stamp
                return
            }
            self.flushSuppressed()
            self.append(self.formatter.string(from: stamp) + " " + message)
            self.lastMessage = message
            self.lastStamp = stamp
        }
    }

    public func stop() {
        queue.async {
            self.flushSuppressed()
            self.lastMessage = nil
            try? self.handle?.close()
            self.handle = nil
        }
    }

    /// Writes the count for a finished run of identical lines. On `queue` only.
    private func flushSuppressed() {
        guard suppressed > 0 else { return }
        append(formatter.string(from: lastStamp) + " (previous line repeated \(suppressed) more times)")
        suppressed = 0
    }

    /// Appends one already-formatted line. On `queue` only.
    private func append(_ line: String) {
        guard let handle else { return }
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }
}
