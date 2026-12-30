import Foundation
import os

/// A log file for the drive extension, because the unified log cannot be read
/// back for it.
///
/// `os.Logger` lines from an extension did not come back from `log show` at any
/// predicate tried when the File Provider version of this ran, and the one
/// participant whose behaviour was in question was the one that could not be
/// observed. So it also writes a file, inside its own sandbox container, where
/// anybody can read it:
///
/// ```text
/// ~/Library/Containers/com.rootbloader.serval.CrateFS/Data/tmp/crate-drive.log
/// ```
///
/// Truncated whenever it passes a megabyte, so it cannot grow without bound on
/// a machine nobody is watching.
enum ExtensionLog {
    private static let unified = Logger(subsystem: "com.rootbloader.serval.CrateFS",
                                        category: "drive")
    private static let queue = DispatchQueue(label: "com.rootbloader.serval.CrateFS.log")
    private static let limit = 1 << 20
    /// Touched only on `queue`.
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static var url: URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crate-drive.log")
    }

    /// Waits for every line so far to reach the file.
    static func flush() { queue.sync {} }

    static func say(_ message: String) {
        unified.info("\(message, privacy: .public)")
        queue.async {
            guard let line = "\(formatter.string(from: Date())) \(message)\n"
                .data(using: .utf8) else { return }
            let path = url
            let manager = FileManager.default
            if let size = (try? manager.attributesOfItem(atPath: path.path)[.size]) as? Int,
               size > limit {
                try? manager.removeItem(at: path)
            }
            guard manager.fileExists(atPath: path.path) else {
                try? line.write(to: path)
                return
            }
            guard let handle = try? FileHandle(forWritingTo: path) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        }
    }
}
