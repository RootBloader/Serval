import Foundation
import MoonlightCore

/// Debug builds record each pairing request as one JSON object in the app log.
/// The exchange includes certificate and challenge data, so the transcript
/// stays out of the unified log. The app clears its log at launch.
final class PairingTranscript: NvHTTPRecording {
    func record(request: URL, status: Int?, body: Data?, failure: String?) {
        // Response bodies are XML, and plaincert is multi-kilobyte hex, so one
        // JSON object per line keeps the record both complete and greppable.
        var entry: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "url": request.absoluteString
        ]
        entry["status"] = status
        entry["failure"] = failure
        if let body {
            entry["body"] = String(data: body, encoding: .utf8)
                ?? body.base64EncodedString()
        }

        guard let line = try? JSONSerialization.data(withJSONObject: entry),
              let json = String(data: line, encoding: .utf8) else {
            return
        }
        ServalLog.event(.pairingTranscript, json)
    }
}
