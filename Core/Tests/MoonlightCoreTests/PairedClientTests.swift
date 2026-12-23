import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// The paired-device routes Caracal serves on the paired channel: the list,
/// unpair and rename.
@Suite struct PairedClientTests {

    // MARK: - Decoding

    @Test func listDecodesEveryEntryWithAUuid() throws {
        let clients = try PairedClient.decodeList(Data("""
            {"clients":[
              {"name":"Example MacBook","uuid":"A1","fingerprint":"ab12","paired_at":1790000000,"enabled":true},
              {"name":"Jumpstart 0123abcd","uuid":"B2","fingerprint":"cd34","paired_at":null,"enabled":false},
              {"name":"No handle","fingerprint":"ef56"}
            ],"pairing_in_progress":false}
            """.utf8))

        #expect(clients.map(\.uuid) == ["A1", "B2"])
        #expect(clients[0].pairedAt == Date(timeIntervalSince1970: 1_790_000_000))
        #expect(clients[1].pairedAt == nil)
        #expect(clients[1].enabled == false)
        #expect(clients[1].name == "Jumpstart 0123abcd")
    }

    @Test func aReplyWithNoListIsMalformed() {
        #expect(throws: NvHTTPError.self) {
            try PairedClient.decodeList(Data(#"{"status":true}"#.utf8))
        }
    }

    @Test func ownEntryMatchesTheFingerprintInEitherCase() {
        let entry = PairedClient(name: "Mac", uuid: "A1", fingerprint: "ab12cd",
                                 pairedAt: nil, enabled: true)
        #expect(entry.isClient(withFingerprint: "AB12CD"))
        #expect(!entry.isClient(withFingerprint: "ab12ce"))
        #expect(!entry.isClient(withFingerprint: ""))
    }

    // MARK: - Unpair

    @Test func unpairByFingerprintPostsThatEntrysUuid() async throws {
        let posted = Mutex<[String: String]?>(nil)
        let client = Self.stubbed(host: "10.0.10.1") { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/pairing/clients"):
                return (200, Self.list)
            case ("POST", "/pairing/unpair"):
                let body = try? JSONSerialization.jsonObject(with: Self.drainBody(request))
                posted.withLock { $0 = body as? [String: String] }
                return (200, Data(#"{"status":true,"uuid":"B2"}"#.utf8))
            default:
                return (404, Data())
            }
        }

        let removed = try await client.unpairClient(withFingerprint: "CD34")

        #expect(removed)
        #expect(posted.withLock { $0 } == ["uuid": "B2"])
    }

    @Test func unpairByFingerprintLeavesTheHostAloneWhenNotListed() async throws {
        let posts = Mutex(0)
        let client = Self.stubbed(host: "10.0.10.2") { request in
            if request.httpMethod == "POST" { posts.withLock { $0 += 1 } }
            return (200, Self.list)
        }

        let removed = try await client.unpairClient(withFingerprint: "ffff")

        #expect(!removed)
        #expect(posts.withLock { $0 } == 0)
    }

    // MARK: - Rename

    @Test func renamePostsTheUuidAndName() async throws {
        let posted = Mutex<[String: String]?>(nil)
        let client = Self.stubbed(host: "10.0.10.3") { request in
            let body = try? JSONSerialization.jsonObject(with: Self.drainBody(request))
            posted.withLock { $0 = body as? [String: String] }
            return (200, Data(#"{"status":true,"uuid":"A1","name":"Studio Mac"}"#.utf8))
        }

        try await client.renameClient(uuid: "A1", name: "Studio Mac")

        #expect(posted.withLock { $0 } == ["uuid": "A1", "name": "Studio Mac"])
    }

    @Test func aRefusedRenameCarriesTheHostsReason() async throws {
        let client = Self.stubbed(host: "10.0.10.4") { _ in
            (400, Data(#"{"status":false,"error":"A device name can be at most 64 characters"}"#.utf8))
        }

        await #expect(throws: PairedClientError.refused("A device name can be at most 64 characters")) {
            try await client.renameClient(uuid: "A1", name: String(repeating: "x", count: 65))
        }
    }

    // MARK: - Helpers

    private static let list = Data("""
        {"clients":[
          {"name":"Mac","uuid":"A1","fingerprint":"ab12","paired_at":1790000000,"enabled":true},
          {"name":"Jumpstart cd34abcd","uuid":"B2","fingerprint":"cd34","paired_at":1790000100,"enabled":true}
        ],"pairing_in_progress":false}
        """.utf8)

    private static func stubbed(host: String,
                                handler: @escaping EndpointStub.Handler) -> NvHTTPClient {
        EndpointStub.register(host: host, handler: handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndpointStub.self]
        return NvHTTPClient(address: HostAddress(host: host),
                            credentials: nil,
                            pinnedServerCertDER: nil,
                            urlSession: URLSession(configuration: configuration))
    }

    /// URLProtocol hands a POST body over as a stream, not as `httpBody`.
    private static func drainBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
