import Crypto
import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// Pins the jumpstart.txt contract against what Caracal's scanner parses: the
/// exact five-line serialization, the signature over the first four lines, and
/// the strict fail-closed parse. The live end-to-end, a real USB stick into a
/// real Caracal host, is a manual test, not this file's.
@Suite struct JumpstartTests {

    // MARK: - Serialization

    @Test func serializationIsDeterministicAndMatchesTheContract() throws {
        let identity = try freshIdentity()
        let nonce = Data((0..<32).map { UInt8($0) })
        let date = Date(timeIntervalSince1970: 1_753_305_600)

        let file = try JumpstartFile.make(nonce: nonce, identity: identity, date: date)
        let again = try JumpstartFile.make(nonce: nonce, identity: identity, date: date)
        #expect(file.serialized == again.serialized, "PKCS#1 v1.5 has no randomness; same inputs, same bytes")

        let text = String(decoding: file.serialized, as: UTF8.self)
        #expect(!text.contains("\r"), "LF endings only")
        #expect(text == text.lowercased(), "all hex lowercase")

        let lines = text.components(separatedBy: "\n")
        #expect(lines.count == 6)
        #expect(lines[5] == "", "the file ends in a newline")
        #expect(lines[0] == "caracal-jumpstart-v1")
        #expect(lines[1] == "nonce=" + PairingCrypto.hexEncode(nonce))
        let fingerprint = PairingCrypto.hexEncode(Data(SHA256.hash(data: identity.certificateDER)))
        #expect(lines[2] == "fingerprint=" + fingerprint)
        #expect(lines[3] == "timestamp=1753305600")
        #expect(lines[4].hasPrefix("signature="))
        #expect(lines[4].count == "signature=".count + 512, "RSA-2048, hex: 512 characters")
    }

    @Test func aSubSecondDateStillSerializesWholeSeconds() throws {
        let identity = try freshIdentity()
        let file = try JumpstartFile.make(nonce: Data(count: 32), identity: identity,
                                          date: Date(timeIntervalSince1970: 1_753_305_600.9))
        #expect(file.timestampText == "1753305600")
    }

    @Test func aWrongLengthNonceIsRefused() throws {
        let identity = try freshIdentity()
        #expect(throws: JumpstartFile.BuildError.wrongNonceLength(16)) {
            try JumpstartFile.make(nonce: Data(count: 16), identity: identity)
        }
        #expect(throws: JumpstartFile.BuildError.wrongNonceLength(0)) {
            try JumpstartFile.make(nonce: Data(), identity: identity)
        }
    }

    // MARK: - Signature

    @Test func signatureVerifiesAgainstTheIdentityAndNoOther() throws {
        let identity = try freshIdentity()
        let file = try JumpstartFile.make(nonce: Data(repeating: 0x5a, count: 32), identity: identity)

        #expect(file.verifies(against: identity))
        #expect(!file.verifies(against: try freshIdentity()),
                "a different key must not verify: the signature is what ties the file to the client that will connect")
    }

    @Test func tamperingAnySignedFieldBreaksTheSignature() throws {
        let identity = try freshIdentity()
        let file = try JumpstartFile.make(nonce: Data(repeating: 0x00, count: 32), identity: identity,
                                          date: Date(timeIntervalSince1970: 1_753_305_600))
        let text = String(decoding: file.serialized, as: UTF8.self)

        // A different nonce under the same signature: the copied-drive attack.
        let flippedNonce = text.replacingOccurrences(
            of: "nonce=" + file.nonceHex,
            with: "nonce=" + String(repeating: "ff", count: 32))
        let nonceTampered = try #require(JumpstartFile.parse(Data(flippedNonce.utf8)))
        #expect(!nonceTampered.verifies(against: identity))

        // A nudged timestamp: the stated expiry cannot be stretched.
        let nudged = text.replacingOccurrences(of: "timestamp=1753305600",
                                               with: "timestamp=1753305601")
        let timeTampered = try #require(JumpstartFile.parse(Data(nudged.utf8)))
        #expect(!timeTampered.verifies(against: identity))

        // The untampered bytes still verify, so the two failures above are
        // the tampering and not the harness.
        let parsed = try #require(JumpstartFile.parse(file.serialized))
        #expect(parsed.verifies(against: identity))
    }

    // MARK: - Parse

    @Test func parseRoundTripsItsOwnOutput() throws {
        let identity = try freshIdentity()
        let file = try JumpstartFile.make(nonce: Data(repeating: 0xab, count: 32), identity: identity)

        #expect(JumpstartFile.parse(file.serialized) == file)
        // The host takes CRLF too, and an absent final newline.
        let text = String(decoding: file.serialized, as: UTF8.self)
        #expect(JumpstartFile.parse(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)) == file)
        #expect(JumpstartFile.parse(file.serialized.dropLast()) == file)
    }

    @Test func parseFailsClosedOnEveryDeviation() throws {
        let identity = try freshIdentity()
        let file = try JumpstartFile.make(nonce: Data(repeating: 0xab, count: 32), identity: identity)
        let text = String(decoding: file.serialized, as: UTF8.self)
        var lines = text.components(separatedBy: "\n")
        lines.removeLast()

        func reject(_ mutated: [String], _ why: Comment) {
            #expect(JumpstartFile.parse(Data((mutated.joined(separator: "\n") + "\n").utf8)) == nil, why)
        }

        reject(Array(lines[1...]), "missing magic line")
        reject(["wrong-magic"] + lines[1...], "wrong magic")
        reject(lines + ["extra"], "extra trailing line")
        reject(Array(lines[..<4]), "missing signature line")
        reject([lines[0], lines[2], lines[1], lines[3], lines[4]], "reordered fields")

        var uppercased = lines
        uppercased[1] = "nonce=" + file.nonceHex.uppercased()
        reject(uppercased, "uppercase hex fails closed")

        var shortNonce = lines
        shortNonce[1] = "nonce=" + String(file.nonceHex.dropLast(2))
        reject(shortNonce, "31-byte nonce")

        var overflow = lines
        overflow[3] = "timestamp=99999999999999999999999999"
        reject(overflow, "timestamp past UInt64")

        var signed = lines
        signed[3] = "timestamp=-5"
        reject(signed, "negative timestamp")

        var shortSignature = lines
        shortSignature[4] = "signature=" + String(file.signatureHex.dropLast(2))
        reject(shortSignature, "truncated signature")

        #expect(JumpstartFile.parse(Data([0xff, 0xfe, 0x00, 0x41])) == nil, "not UTF-8 text")
    }

    // MARK: - The nonce reply

    @Test func nonceReplyDecodesTheHostAnswer() throws {
        let identity = try freshIdentity()
        let nonceHex = String(repeating: "ab", count: 32)
        let certHex = PairingCrypto.hexEncode(Data(identity.certificatePEM.utf8))
        let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <root status_code="200"><nonce>\(nonceHex)</nonce><plaincert>\(certHex)</plaincert></root>
            """

        let reply = try JumpstartNonceReply.decode(Data(xml.utf8))
        #expect(reply.nonce == Data(repeating: 0xab, count: 32))
        #expect(reply.serverCertDER == identity.certificateDER,
                "the pinned DER must be the exact bytes TLS will present, straight out of the PEM")
    }

    @Test func nonceReplyRefusesShortNoncesAndReportsHostErrors() throws {
        let identity = try freshIdentity()
        let certHex = PairingCrypto.hexEncode(Data(identity.certificatePEM.utf8))

        let short = """
            <root status_code="200"><nonce>abab</nonce><plaincert>\(certHex)</plaincert></root>
            """
        expectMalformed(Data(short.utf8), "a nonce under 32 bytes")

        let missingCert = """
            <root status_code="200"><nonce>\(String(repeating: "ab", count: 32))</nonce></root>
            """
        expectMalformed(Data(missingCert.utf8), "a reply with no plaincert")

        // A full pending-nonce store answers 503; the code and message have
        // to surface, not read as a parse failure.
        let full = """
            <root status_code="503" status_message="Too many pending jumpstart requests, try again later"></root>
            """
        do {
            _ = try JumpstartNonceReply.decode(Data(full.utf8))
            Issue.record("expected a throw")
        } catch let error as NvHTTPError {
            guard case .serverError(let code, let message) = error else {
                Issue.record("expected serverError, got \(error)")
                return
            }
            #expect(code == 503)
            #expect(message == "Too many pending jumpstart requests, try again later")
        }
    }

    @Test func jumpstartRequestUsesTheTLSAPIWithTheHexCertificate() async throws {
        let identity = try freshIdentity()
        let urls = Mutex<[URL]>([])
        let timeouts = Mutex<[TimeInterval]>([])
        let nonceHex = String(repeating: "cd", count: 32)
        let certHex = PairingCrypto.hexEncode(Data(identity.certificatePEM.utf8))
        EndpointStub.register(host: "10.0.0.9") { request in
            urls.withLock { $0.append(request.url!) }
            timeouts.withLock { $0.append(request.timeoutInterval) }
            return (200, Data("""
                <root status_code="200"><nonce>\(nonceHex)</nonce><plaincert>\(certHex)</plaincert></root>
                """.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndpointStub.self]
        let client = NvHTTPClient(address: HostAddress(host: "10.0.0.9"),
                                  credentials: nil, pinnedServerCertDER: nil,
                                  urlSession: URLSession(configuration: configuration))

        let reply = try await client.jumpstartNonce(clientCertificatePEM: identity.certificatePEM,
                                                    timeout: 3)
        #expect(reply.nonce == Data(repeating: 0xcd, count: 32))
        #expect(timeouts.withLock { $0 } == [3])

        let url = try #require(urls.withLock { $0.first })
        #expect(url.scheme == "https")
        #expect(url.path == "/jumpstart")
        #expect(url.port == 9411)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items?.first { $0.name == "clientcert" }?.value == certHex)
    }

    // MARK: - Volume matching

    @Test func mountMatchingPicksTheLongestPrefixAndNoFalseOnes() {
        let mounts = [
            JumpstartVolume.Mount(point: "/", filesystemType: "apfs"),
            JumpstartVolume.Mount(point: "/Volumes/STICK", filesystemType: "exfat"),
        ]
        #expect(JumpstartVolume.bestMatch(forPath: "/Volumes/STICK", in: mounts)?.filesystemType == "exfat")
        #expect(JumpstartVolume.bestMatch(forPath: "/Volumes/STICK/sub", in: mounts)?.filesystemType == "exfat")
        #expect(JumpstartVolume.bestMatch(forPath: "/Volumes/STICKY", in: mounts)?.filesystemType == "apfs",
                "a sibling volume sharing a name prefix is not inside the mount")
        #expect(JumpstartVolume.bestMatch(forPath: "/Users/example", in: mounts)?.point == "/")
        #expect(JumpstartVolume.bestMatch(forPath: "/anything", in: []) == nil)
    }

    @Test func theRealMountTableAnswersForRoot() {
        #expect(JumpstartVolume.mountTable().contains { $0.point == "/" })
        #expect(JumpstartVolume.mount(forPath: "/") != nil)
    }

    // MARK: - Status replies

    @Test func statusDecodesEveryStateTheHostSends() throws {
        #expect(try JumpstartStatusReply.decode(statusXML("none")).state == .none)
        #expect(try JumpstartStatusReply.decode(statusXML("waiting")).state == .waiting)
        #expect(try JumpstartStatusReply.decode(statusXML("paired")).state == .paired)
    }

    /// The reason tokens are the host's, spelled in `jumpstart_reason_slug`
    /// (nvhttp.cpp). They are a wire contract: once shipped a token never
    /// changes spelling, because older clients match on it.
    @Test func statusDecodesEachRefusalReason() throws {
        #expect(try JumpstartStatusReply.decode(statusXML("rejected", reason: "bad-signature")).state
                == .rejected(.badSignature))
        #expect(try JumpstartStatusReply.decode(statusXML("rejected", reason: "stale-nonce")).state
                == .rejected(.staleNonce))
        #expect(try JumpstartStatusReply.decode(statusXML("rejected", reason: "no-live-nonce")).state
                == .rejected(.noLiveNonce))
    }

    /// A newer host may refuse for a reason this build has no wording for, and
    /// a rejection with an unreadable reason is still a rejection: it must end
    /// the wait rather than throw and leave the poll spinning.
    @Test func statusTreatsAnUnknownReasonAsARefusalAnyway() throws {
        #expect(try JumpstartStatusReply.decode(statusXML("rejected", reason: "invented-later")).state
                == .rejected(.unspecified))
        #expect(try JumpstartStatusReply.decode(statusXML("rejected")).state == .rejected(.unspecified))
    }

    @Test func statusRefusesAStateOutsideTheContract() {
        expectMalformedStatus(statusXML("sideways"), "a state outside the contract")
        expectMalformedStatus(Data("<root status_code=\"200\"></root>".utf8), "no state element at all")
    }

    // MARK: - Helpers

    private func statusXML(_ state: String, reason: String? = nil) -> Data {
        let reasonElement = reason.map { "<reason>\($0)</reason>" } ?? ""
        return Data("<root status_code=\"200\"><state>\(state)</state>\(reasonElement)</root>".utf8)
    }

    private func expectMalformedStatus(_ data: Data, _ why: Comment) {
        do {
            _ = try JumpstartStatusReply.decode(data)
            Issue.record("expected a throw: \(why)")
        } catch NvHTTPError.malformedResponse {
            // The refusal this test wants.
        } catch {
            Issue.record("expected malformedResponse for \(why), got \(error)")
        }
    }

    private func expectMalformed(_ data: Data, _ why: Comment) {
        do {
            _ = try JumpstartNonceReply.decode(data)
            Issue.record("expected a throw: \(why)")
        } catch NvHTTPError.malformedResponse {
            // The refusal this test wants.
        } catch {
            Issue.record("expected malformedResponse for \(why), got \(error)")
        }
    }

    private func freshIdentity() throws -> ClientIdentity {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))
    }
}
