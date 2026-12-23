import Foundation
import Security
import Synchronization
import Testing
@testable import MoonlightCore

/// Covers the parts of the HTTP client that only run when a request actually
/// goes out: the endpoints themselves, URL construction, and the pinned-
/// certificate check. Decoding is covered separately in `NvHTTPTests`.
@Suite struct NvHTTPEndpointTests {

    // MARK: - Certificate pinning

    /// A self-signed host certificate never chains to a system root, so this
    /// byte comparison is the whole trust decision for every HTTPS call.
    @Test func pinnedCertificateMatchesOnlyItself() throws {
        let host = try identity()
        let impostor = try identity()

        let trust = try trust(for: host.certificateDER)
        #expect(NvHTTPPinning.trust(trust, matches: host.certificateDER))
        #expect(!NvHTTPPinning.trust(trust, matches: impostor.certificateDER))
    }

    @Test func pinnedCertificateRejectsATruncatedPin() throws {
        let host = try identity()
        let trust = try trust(for: host.certificateDER)

        #expect(!NvHTTPPinning.trust(trust, matches: Data()))
        #expect(!NvHTTPPinning.trust(trust, matches: host.certificateDER.dropLast()))
    }

    // MARK: - URL construction

    /// URLComponents returns nil for an unbracketed IPv6 host, and both
    /// sources of addresses hand them over unbracketed.
    @Test func ipv6LiteralsAreBracketedForTheURL() {
        #expect(NvHTTPClient.urlHost("fe80::1") == "[fe80::1]")
        #expect(NvHTTPClient.urlHost("2001:db8::5") == "[2001:db8::5]")
        #expect(NvHTTPClient.urlHost("[fe80::1]") == "[fe80::1]")
        #expect(NvHTTPClient.urlHost("192.168.1.43") == "192.168.1.43")
        #expect(NvHTTPClient.urlHost("gamepc.local") == "gamepc.local")
    }

    @Test func ipv6HostProducesAUsableRequestURL() async throws {
        let recorded = Mutex<[URL]>([])
        let client = stubbed(host: "[fe80::1]") { request in
            recorded.withLock { $0.append(request.url!) }
            return (200, Data(Self.serverInfo.utf8))
        }
        _ = try await client.serverInfo()

        let url = try #require(recorded.withLock { $0.first })
        #expect(url.absoluteString.hasPrefix("https://[fe80::1]:9411/serverinfo"))
    }

    @Test func serverInfoUsesACallerSuppliedTimeout() async throws {
        let recorded = Mutex<[TimeInterval]>([])
        let client = stubbed(host: "10.0.0.2") { request in
            recorded.withLock { $0.append(request.timeoutInterval) }
            return (200, Data(Self.serverInfo.utf8))
        }

        _ = try await client.serverInfo(timeout: 3)

        #expect(recorded.withLock { $0 } == [3])
    }

    // MARK: - Endpoints

    @Test func launchReturnsTheReplyFields() async throws {
        let queries = Mutex<[String]>([])
        let client = stubbed(host: "10.0.0.3") { request in
            queries.withLock { $0.append(request.url!.query ?? "") }
            return (200, Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <root status_code="200"><gamesession>1</gamesession><sessionUrl0>rtsp://10.0.0.3:48010</sessionUrl0></root>
                """.utf8))
        }

        let fields = try await client.launch(queryItems: [URLQueryItem(name: "mode", value: "1920x1080x60")])
        #expect(fields["gamesession"] == "1")
        #expect(fields["sessionUrl0"] == "rtsp://10.0.0.3:48010")
        #expect(queries.withLock { $0 }.first?.contains("mode=1920x1080x60") == true)
    }

    @Test func cancelAndResumeHitTheirOwnPaths() async throws {
        let paths = Mutex<[String]>([])
        let client = stubbed(host: "10.0.0.4") { request in
            paths.withLock { $0.append(request.url!.path) }
            return (200, Data(#"<root status_code="200"><cancel>1</cancel></root>"#.utf8))
        }

        _ = try await client.resume(queryItems: [])
        _ = try await client.cancel()
        _ = try await client.unpair()
        #expect(paths.withLock { $0 } == ["/resume", "/cancel", "/unpair"])
    }

    /// A host returning an HTML error page must be reported as the HTTP
    /// failure it is, not as a protocol parse error.
    @Test func errorStatusWithAJunkBodyReportsTheHTTPCode() async throws {
        let client = stubbed(host: "10.0.0.6") { _ in
            (503, Data("<html><body>Service Unavailable</body></html>".utf8))
        }

        await #expect(throws: NvHTTPError.self) { _ = try await client.serverInfo() }
        do {
            _ = try await client.serverInfo()
            Issue.record("expected a throw")
        } catch let error as NvHTTPError {
            guard case .serverError(let code, _) = error else {
                Issue.record("expected serverError, got \(error)")
                return
            }
            #expect(code == 503)
        }
    }

    // MARK: - Fixed request parameters

    /// Hosts identify clients by certificate, but GFE keys session state on
    /// uniqueid, and the uuid has to be fresh per request.
    @Test func everyRequestCarriesTheFixedUniqueIDAndAFreshUUID() async throws {
        let queries = Mutex<[[URLQueryItem]]>([])
        let client = stubbed(host: "10.0.0.7") { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            queries.withLock { $0.append(items ?? []) }
            return (200, Data(Self.serverInfo.utf8))
        }

        _ = try await client.serverInfo()
        _ = try await client.serverInfo()

        let sent = queries.withLock { $0 }
        let uniqueIDs = sent.map { items in items.first { $0.name == "uniqueid" }?.value }
        let uuids = sent.compactMap { items in items.first { $0.name == "uuid" }?.value }
        #expect(uniqueIDs == ["0123456789ABCDEF", "0123456789ABCDEF"])
        #expect(uuids.count == 2)
        #expect(uuids[0] != uuids[1])
        // moonlight's format: 32 lowercase hex characters, no dashes.
        #expect(uuids.allSatisfy { uuid in
            uuid.count == 32 && uuid.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        })
    }

    // MARK: - serverinfo edge shapes

    @Test func serverInfoRequiresTheCaracalProtocolMarker() async throws {
        let client = stubbed(host: "10.0.0.8") { _ in
            (200, Data("""
                <root status_code="200">
                  <appversion>7.1.431.0</appversion>
                  <CaracalProtocol>6</CaracalProtocol>
                </root>
                """.utf8))
        }
        #expect(try await client.serverInfo().caracalProtocolVersion == CaracalProtocol.version)

        let sunshine = stubbed(host: "10.0.0.9") { _ in
            (200, Data(#"<root status_code="200"><appversion>7.1.431.0</appversion></root>"#.utf8))
        }
        do {
            _ = try await sunshine.serverInfo()
            Issue.record("stock Sunshine serverinfo was accepted")
        } catch NvHTTPError.incompatibleHost {
            // Expected: the marker is the intentional compatibility boundary.
        } catch {
            Issue.record("expected incompatibleHost, got \(error)")
        }
    }

    /// A host can omit PairStatus before pairing and SessionActive while idle.
    /// Defaults have to be the safe reading, not an accidental "paired".
    @Test func serverInfoWithOnlyTheRequiredFieldDecodesToSafeDefaults() throws {
        let info = try ServerInfo.decode(Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <root status_code="200"><appversion>7.1.431.0</appversion></root>
            """.utf8))

        #expect(info.appVersion == "7.1.431.0")
        #expect(info.pairStatus == 0)
        #expect(!info.sessionActive)
        #expect(info.serverCodecModeSupport == 0)
        #expect(info.state == nil)
        #expect(info.gfeVersion == nil)
        #expect(info.uniqueID == nil)
    }

    @Test func serverInfoCarriesTheHostUniqueID() throws {
        let info = try ServerInfo.decode(Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <root status_code="200">
              <appversion>7.1.431.0</appversion>
              <uniqueid>0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31</uniqueid>
            </root>
            """.utf8))

        #expect(info.uniqueID == "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
    }

    @Test func nonNumericNumericFieldsDoNotDecodeAsMeaningfulValues() throws {
        let info = try ServerInfo.decode(Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <root status_code="200">
              <appversion>7.1.431.0</appversion>
              <PairStatus>yes</PairStatus>
            </root>
            """.utf8))

        #expect(info.pairStatus == 0)
    }

    // MARK: - Helpers

    static let serverInfo = #"""
        <?xml version="1.0" encoding="utf-8"?><root status_code="200"><appversion>7.1.431.0</appversion><CaracalProtocol>6</CaracalProtocol><SessionActive>0</SessionActive></root>
        """#

    /// A client whose traffic is answered in process. Pairing state is set so
    /// the paired-only endpoints pick the TLS port.
    private func stubbed(host: String,
                         handler: @escaping EndpointStub.Handler) -> NvHTTPClient {
        EndpointStub.register(host: host, handler: handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndpointStub.self]
        return NvHTTPClient(
            address: HostAddress(host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))),
            credentials: nil,
            pinnedServerCertDER: nil,
            urlSession: URLSession(configuration: configuration)
        )
    }

    private func identity() throws -> ClientIdentity {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))
    }

    private func trust(for certificateDER: Data) throws -> SecTrust {
        let certificate = try #require(SecCertificateCreateWithData(nil, certificateDER as CFData))
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
        #expect(status == errSecSuccess)
        return try #require(trust)
    }
}

/// In-process responder, keyed on request host so parallel suites do not see
/// each other's traffic.
final class EndpointStub: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func register(host: String, handler: @escaping Handler) {
        let key = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        handlers.withLock { $0[key] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[normalize(host)] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[Self.normalize(host)] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/xml"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URL.host strips the brackets from an IPv6 literal but keeps the zone
    /// id percent-escaped; normalize both ends to the bare address.
    private static func normalize(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}
