import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// `/launch` and `/resume` carry the stream key in the query string, and
/// URLSession puts the whole URL in the errors it throws. Those errors are
/// logged, so they mustn't hold it.
@Suite struct StreamKeyPrivacyTests {
    static let key = "5EC2E7C0FFEE5EC2E7C0FFEE5EC2E7C0"
    static let keyID = "1928374655"

    static let launchQuery = [
        URLQueryItem(name: "mode", value: "1920x1080x60"),
        URLQueryItem(name: "rikey", value: key),
        URLQueryItem(name: "rikeyid", value: keyID)
    ]

    @Test(arguments: ["launch", "resume"])
    func aRefusedConnectionKeepsTheKeyOutOfTheError(route: String) async throws {
        // Nothing listens on port 1, so URLSession's own error comes back.
        let client = NvHTTPClient(address: HostAddress(host: "127.0.0.1", httpPort: 1),
                                  credentials: nil, pinnedServerCertDER: nil)
        let error = try await failure(of: route, on: client)

        expectNoKey(in: error)
        guard case NvHTTPError.unreachable(let underlying) = error else {
            Issue.record("expected unreachable, got \(type(of: error))")
            return
        }
        // The app reads the code and the sentence off this error.
        let urlError = try #require(underlying as? URLError)
        #expect(urlError.code == .cannotConnectToHost)
        #expect(!urlError.localizedDescription.isEmpty)
        #expect(urlError.localizedDescription != URLError(.cannotConnectToHost).localizedDescription)
    }

    /// A recorder is given the request separately. Its failure text is the
    /// error's description, which follows the same rule.
    @Test func aRecordedFailureHasNoRequestURLInIt() async throws {
        let recorder = FailureRecorder()
        let client = NvHTTPClient(address: HostAddress(host: "127.0.0.1", httpPort: 1),
                                  credentials: nil, pinnedServerCertDER: nil, recorder: recorder)
        _ = try await failure(of: "launch", on: client)

        let recorded = recorder.failures.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded.allSatisfy { !$0.contains(Self.key) && !$0.contains(Self.keyID) })
    }

    private final class FailureRecorder: NvHTTPRecording {
        let failures = Mutex<[String]>([])
        func record(request: URL, status: Int?, body: Data?, failure: String?) {
            if let failure { failures.withLock { $0.append(failure) } }
        }
    }

    private func failure(of route: String, on client: NvHTTPClient) async throws -> any Error {
        do {
            _ = route == "launch"
                ? try await client.launch(queryItems: Self.launchQuery)
                : try await client.resume(queryItems: Self.launchQuery)
        } catch {
            return error
        }
        throw Failure.requestSucceeded
    }

    private enum Failure: Error { case requestSucceeded }

    /// Every way the app or a debugger turns an error into text.
    private func expectNoKey(in error: any Error) {
        var texts = [String(describing: error), String(reflecting: error), "\(error)",
                     error.localizedDescription, "\((error as NSError).userInfo)"]
        if case NvHTTPError.unreachable(let underlying) = error {
            texts += [String(describing: underlying), String(reflecting: underlying),
                      underlying.localizedDescription, "\((underlying as NSError).userInfo)"]
        }
        for text in texts {
            #expect(!text.contains(Self.key))
            #expect(!text.contains(Self.keyID))
            #expect(!text.contains("rikey"))
        }
    }
}
