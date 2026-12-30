import Foundation
import Synchronization

/// The most each reply may hold. A reply that passes its limit is dropped
/// there, whatever length it claims.
enum ReplyLimit {
    /// XML and JSON answers with a fixed set of fields, and every error body.
    static let standard = 256 * 1024

    /// `GET /config`: the settings schema and whatever the config file holds.
    static let settings = 1024 * 1024

    /// A folder's entries, as `/crate/offer` and the clipboard poll send them.
    ///
    /// 1 KiB an entry covers the longest ordinary Windows path, 259 characters
    /// or 777 bytes of UTF-8, with 247 bytes left for the id, size and JSON.
    static func manifest(entries: Int) -> Int {
        standard + entries * 1024
    }

    /// The clipboard poll. A folder's manifest is the largest thing in it:
    /// Caracal's own pipe holds copied text to 2 MiB, and files and images
    /// arrive on other routes.
    static let clipboardEvent = manifest(entries: CrateProtocol.maxEntriesFromHost)
}

/// A reply went past its limit and was cut off there.
struct ReplyTooLarge: Error {
    let limit: Int
}

extension URLSession {
    /// `data(for:)` that stops reading once a successful reply passes `limit`.
    ///
    /// An error status is held to ``ReplyLimit/standard`` instead: a refused
    /// ten-byte range answers with a JSON reason longer than ten bytes.
    func reply(to request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let reader = ReplyReader(limit: limit)
        let task = dataTask(with: request)
        // Methods the reader doesn't implement, the TLS challenges and
        // redirects among them, still go to the session's own delegate.
        task.delegate = reader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.wait(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Collects one reply for ``Foundation/URLSession/reply(to:limit:)``.
private final class ReplyReader: NSObject, URLSessionDataDelegate, Sendable {
    typealias Reply = (Data, URLResponse)

    private struct State {
        var limit: Int
        var body = Data()
        var passedLimit = false
        var continuation: CheckedContinuation<Reply, any Error>?
        /// Held when the task ends first, as one cancelled before it starts can.
        var result: Result<Reply, any Error>?
    }

    private let state: Mutex<State>

    init(limit: Int) {
        state = Mutex(State(limit: limit))
    }

    func wait(_ continuation: CheckedContinuation<Reply, any Error>) {
        let finished = state.withLock { state -> Result<Reply, any Error>? in
            if state.result == nil { state.continuation = continuation }
            return state.result
        }
        if let finished { continuation.resume(with: finished) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let declared = response.expectedContentLength // -1 when not given
        let accepted = state.withLock { state in
            if !(200 ..< 300).contains(status) { state.limit = ReplyLimit.standard }
            state.passedLimit = declared > Int64(state.limit)
            if !state.passedLimit, declared > 0 { state.body.reserveCapacity(Int(declared)) }
            return !state.passedLimit
        }
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let accepted = state.withLock { state in
            guard !state.passedLimit, data.count <= state.limit - state.body.count else {
                state.passedLimit = true
                state.body = Data()
                return false
            }
            state.body.append(data)
            return true
        }
        if !accepted { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: (any Error)?) {
        let response = task.response
        let (waiting, result) = state.withLock { state in
            let result: Result<Reply, any Error> = if state.passedLimit {
                .failure(ReplyTooLarge(limit: state.limit))
            } else if let error {
                .failure(error)
            } else if let response {
                .success((state.body, response))
            } else {
                .failure(URLError(.badServerResponse))
            }
            state.result = result
            defer { state.continuation = nil }
            return (state.continuation, result)
        }
        waiting?.resume(with: result)
    }
}
