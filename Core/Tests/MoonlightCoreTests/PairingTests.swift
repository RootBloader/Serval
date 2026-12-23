import CommonCrypto
import Crypto
import Foundation
import MoonlightCore
import Synchronization
import Testing
import X509

// MARK: - Independent crypto for the synthetic host
//
// Deliberately not routed through PairingCrypto. A transcript test is only
// worth something if the far end computes its half with its own code; the
// fixed vectors further down pin PairingCrypto's own output against literals
// derived once, out of band.

private enum HostCrypto {
    static func digest(_ data: Data, sha256: Bool) -> Data {
        sha256 ? Data(SHA256.hash(data: data)) : Data(Insecure.SHA1.hash(data: data))
    }

    static func aes(_ operation: Int, _ input: Data, key: Data) -> Data {
        var output = Data(count: input.count)
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            k.baseAddress, k.count, nil,
                            inp.baseAddress, inp.count,
                            out.baseAddress, out.count, &written)
                }
            }
        }
        precondition(status == kCCSuccess && written == input.count, "synthetic host AES failed")
        return output
    }

    static func encrypt(_ data: Data, key: Data) -> Data { aes(kCCEncrypt, data, key: key) }
    static func decrypt(_ data: Data, key: Data) -> Data { aes(kCCDecrypt, data, key: key) }

    static func padded(_ data: Data) -> Data {
        let remainder = data.count % 16
        return remainder == 0 ? data : data + Data(count: 16 - remainder)
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func unhex(_ string: String) -> Data {
        var bytes = Data()
        var index = string.startIndex
        while index < string.endIndex,
              let next = string.index(index, offsetBy: 2, limitedBy: string.endIndex) {
            guard let byte = UInt8(string[index..<next], radix: 16) else { return Data() }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func der(fromPEM pem: String) -> Data {
        let body = pem
            .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
            .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
        return Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data()
    }
}

// MARK: - URLProtocol stub

/// Answers requests in process. Handlers are keyed on the request's host so
/// tests running in parallel never see each other's traffic.
private final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        handlers.withLock { $0[host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }) else {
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
}

/// Takes a request and never answers it, the way a host holds `getservercert`
/// open until somebody types the PIN into its web UI. Counts the loader calls
/// so a test can see the request start and, after a cancel, stop.
private final class HangingURLProtocol: URLProtocol {
    struct Log: Sendable {
        var started = 0
        var stopped = 0
    }

    private static let hosts = Mutex<[String: Log]>([:])

    static func register(host: String) { hosts.withLock { $0[host] = Log() } }
    static func unregister(host: String) { hosts.withLock { $0[host] = nil } }
    static func log(for host: String) -> Log { hosts.withLock { $0[host] ?? Log() } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return hosts.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host else { return }
        Self.hosts.withLock { $0[host]?.started += 1 }
    }

    override func stopLoading() {
        guard let host = request.url?.host else { return }
        Self.hosts.withLock { $0[host]?.stopped += 1 }
    }
}

// MARK: - Synthetic host

/// Where the host should misbehave. Step names are the wire names.
private struct HostFaults: Sendable {
    var notPairedAt: String? = nil
    var rejectAt: String? = nil
    var corruptServerSignature = false
    var garbagePlainCert = false
    var truncateChallengeResponse = false
}

/// A GameStream host, in process. Mirrors Sunshine's `/pair` handler: same
/// field names, same byte layouts, same order, computed independently of the
/// code under test.
private final class SyntheticHost: Sendable {
    struct State: Sendable {
        var key = Data()
        var serverSecret = Data()
        var serverChallenge = Data()
        var clientCertDER = Data()
        var clientResponseHash = Data()
        /// Every step the host was asked for, in order, by wire name.
        var steps: [String] = []
        /// Set once the client's step 4 proof checks out.
        var completed = false
    }

    let identity: ClientIdentity
    let certificateSignature: Data
    let pin: String
    let sha256: Bool
    let faults: HostFaults
    let state = Mutex(State())

    var digestLength: Int { sha256 ? 32 : 20 }

    init(pin: String, sha256: Bool, faults: HostFaults = HostFaults()) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("serval-pairing-host", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        self.identity = try ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))
        self.certificateSignature =
            Data(try Certificate(derEncoded: Array(identity.certificateDER)).signature.rawRepresentation)
        self.pin = pin
        self.sha256 = sha256
        self.faults = faults
    }

    func respond(to request: URLRequest) -> (Int, Data) {
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return (200, Self.xml(status: 400, fields: [:]))
        }
        func arg(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let phrase = arg("phrase")

        let step: String
        // Rollback is its own endpoint, the way both host families implement
        // it, not a phrase on /pair.
        if url.path == "/unpair" {
            step = "unpair"
        } else if phrase == "getservercert" {
            step = "getservercert"
        } else if arg("clientchallenge") != nil {
            step = "clientchallenge"
        } else if arg("serverchallengeresp") != nil {
            step = "serverchallengeresp"
        } else if arg("clientpairingsecret") != nil {
            step = "clientpairingsecret"
        } else if phrase == "pairchallenge" {
            step = "pairchallenge"
        } else {
            step = "unknown"
        }
        state.withLock { $0.steps.append(step) }

        if step != "unpair" {
            if faults.rejectAt == step {
                return (200, Self.xml(status: 503, message: "Host busy", fields: [:]))
            }
            if faults.notPairedAt == step {
                return (200, Self.xml(status: 200, fields: ["paired": "0"]))
            }
        }

        switch step {
        case "getservercert":
            return getServerCert(salt: arg("salt") ?? "", clientCertHex: arg("clientcert") ?? "")
        case "clientchallenge":
            return clientChallenge(arg("clientchallenge") ?? "")
        case "serverchallengeresp":
            return serverChallengeResponse(arg("serverchallengeresp") ?? "")
        case "clientpairingsecret":
            return clientPairingSecret(arg("clientpairingsecret") ?? "")
        case "pairchallenge":
            // Real hosts gate this one on the TLS client certificate. The
            // stub never sees a TLS handshake, so it stands in for that by
            // requiring step 4 to have checked out.
            let ok = state.withLock { $0.completed }
            return (200, Self.xml(status: 200, fields: ["paired": ok ? "1" : "0"]))
        case "unpair":
            return (200, Self.xml(status: 200, fields: [:]))
        default:
            return (200, Self.xml(status: 404, message: "Unknown phrase", fields: [:]))
        }
    }

    /// Step 1: derive the shared key from salt and PIN, hand back our cert.
    private func getServerCert(salt: String, clientCertHex: String) -> (Int, Data) {
        let salted = HostCrypto.unhex(salt) + Data(pin.utf8)
        let key = Data(HostCrypto.digest(salted, sha256: sha256).prefix(16))
        let clientPEM = String(decoding: HostCrypto.unhex(clientCertHex), as: UTF8.self)
        state.withLock {
            $0.key = key
            $0.clientCertDER = HostCrypto.der(fromPEM: clientPEM)
        }
        let plainCert = faults.garbagePlainCert
            ? Data("-----BEGIN CERTIFICATE-----\nbm90IGEgY2VydA==\n-----END CERTIFICATE-----\n".utf8)
            : Data(identity.certificatePEM.utf8)
        return (200, Self.xml(status: 200, fields: [
            "paired": "1",
            "plaincert": HostCrypto.hex(plainCert)
        ]))
    }

    /// Step 2: answer their challenge, pose ours.
    /// Plaintext is `hash(clientChallenge || ourCertSignature || ourSecret)`
    /// followed by our 16-byte challenge, zero-filled to whole blocks.
    private func clientChallenge(_ hex: String) -> (Int, Data) {
        let key = state.withLock { $0.key }
        let clientChallenge = HostCrypto.decrypt(HostCrypto.unhex(hex), key: key)
        let serverSecret = HostCrypto.random(16)
        let serverChallenge = HostCrypto.random(16)
        let response = HostCrypto.digest(clientChallenge + certificateSignature + serverSecret,
                                         sha256: sha256)
        state.withLock {
            $0.serverSecret = serverSecret
            $0.serverChallenge = serverChallenge
        }
        var blob = HostCrypto.padded(response + serverChallenge)
        if faults.truncateChallengeResponse {
            blob = Data(blob.prefix(16))
        }
        return (200, Self.xml(status: 200, fields: [
            "paired": "1",
            "challengeresponse": HostCrypto.hex(HostCrypto.encrypt(blob, key: key))
        ]))
    }

    /// Step 3: bank their response hash, sign our secret so they can check us.
    private func serverChallengeResponse(_ hex: String) -> (Int, Data) {
        let (key, serverSecret) = state.withLock { ($0.key, $0.serverSecret) }
        let plain = HostCrypto.decrypt(HostCrypto.unhex(hex), key: key)
        state.withLock { $0.clientResponseHash = Data(plain.prefix(digestLength)) }
        var signature = (try? identity.sign(serverSecret)) ?? Data()
        if faults.corruptServerSignature, !signature.isEmpty {
            signature[signature.startIndex] ^= 0x01
        }
        return (200, Self.xml(status: 200, fields: [
            "paired": "1",
            "pairingsecret": HostCrypto.hex(serverSecret + signature)
        ]))
    }

    /// Step 4: they knew the PIN and they hold their key, or they do not.
    private func clientPairingSecret(_ hex: String) -> (Int, Data) {
        let blob = HostCrypto.unhex(hex)
        guard blob.count > 16 else { return (200, Self.xml(status: 200, fields: ["paired": "0"])) }
        let clientSecret = Data(blob.prefix(16))
        let signature = Data(blob.dropFirst(16))
        let (certDER, serverChallenge, expectedHash) = state.withLock {
            ($0.clientCertDER, $0.serverChallenge, $0.clientResponseHash)
        }
        guard let clientCert = try? Certificate(derEncoded: Array(certDER)) else {
            return (200, Self.xml(status: 200, fields: ["paired": "0"]))
        }
        let clientCertSignature = Data(clientCert.signature.rawRepresentation)
        let signatureOK = clientCert.publicKey.isValidSignature(
            signature, for: clientSecret, signatureAlgorithm: .sha256WithRSAEncryption)
        let hashOK = HostCrypto.digest(serverChallenge + clientCertSignature + clientSecret,
                                       sha256: sha256) == expectedHash
        guard signatureOK, hashOK else {
            return (200, Self.xml(status: 200, fields: ["paired": "0"]))
        }
        state.withLock { $0.completed = true }
        return (200, Self.xml(status: 200, fields: ["paired": "1"]))
    }

    static func xml(status: Int, message: String? = nil, fields: [String: String]) -> Data {
        var root = #"<?xml version="1.0" encoding="utf-8"?><root status_code="\#(status)""#
        if let message {
            root += #" status_message="\#(message)""#
        }
        root += ">"
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            root += "<\(name)>\(value)</\(name)>"
        }
        return Data((root + "</root>").utf8)
    }
}

// MARK: - Harness

private struct PairingFixture {
    let host: SyntheticHost
    let session: PairingSession
    let clientIdentity: ClientIdentity
    let hostname: String
}

/// Mints a client identity, stands up a synthetic host, and wires a
/// `PairingSession` to it through a stubbed `URLSession`. The stub host name
/// is unique per fixture so parallel tests do not collide.
private func withFixture<T>(pin: String,
                            sha256: Bool = true,
                            faults: HostFaults = HostFaults(),
                            _ body: (PairingFixture) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("serval-pairing-client", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let clientIdentity = try await ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))

    let host = try SyntheticHost(pin: pin, sha256: sha256, faults: faults)
    let hostname = "stub-\(UUID().uuidString.lowercased())"
    StubURLProtocol.register(host: hostname) { request in host.respond(to: request) }
    defer { StubURLProtocol.unregister(host: hostname) }

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    let session = PairingSession(address: HostAddress(host: hostname),
                                 identity: clientIdentity,
                                 credentials: nil,
                                 hashAlgorithm: sha256 ? .sha256 : .sha1,
                                 urlSession: URLSession(configuration: configuration))
    return try await body(PairingFixture(host: host, session: session,
                                         clientIdentity: clientIdentity, hostname: hostname))
}

// MARK: - Primitives

@Suite struct PairingCryptoTests {

    /// Every expectation below is a literal produced once by a scratch
    /// program over CryptoKit and CommonCrypto and pasted in. Nothing here
    /// recomputes an expectation with the code under test; inputs are decoded
    /// by the test's own hex reader.
    static let salt = HostCrypto.unhex("0102030405060708090a0b0c0d0e0f10")

    // MARK: Key derivation

    @Test func sha256KeyDerivationMatchesVector() {
        let key = Data(PairingCrypto.derivedKey(salt: Self.salt, pin: "0142", using: .sha256))
        #expect(HostCrypto.hex(key) == "345b7e32a66a85908b4825b4bbf72c1f")
        #expect(key.count == 16)
    }

    @Test func sha1KeyDerivationMatchesVector() {
        let key = Data(PairingCrypto.derivedKey(salt: Self.salt, pin: "0142", using: .sha1))
        #expect(HostCrypto.hex(key) == "ca57811e82ebf5cca93fac6d2921463e")
        #expect(key.count == 16)
    }

    @Test func keyDerivationMovesWithThePIN() {
        let sha256Key = Data(PairingCrypto.derivedKey(salt: Self.salt, pin: "9999", using: .sha256))
        let sha1Key = Data(PairingCrypto.derivedKey(salt: Self.salt, pin: "9999", using: .sha1))
        #expect(HostCrypto.hex(sha256Key) == "1497a87ab019801d843e7a75578a99a4")
        #expect(HostCrypto.hex(sha1Key) == "ba0fe357f50e8a461c75de0378483032")
    }

    @Test func pinContributesItsASCIIDigitsNotItsValue() {
        // "0142" and "142" are the same number and different keys, which is
        // why the generator zero-pads.
        #expect(PairingCrypto.derivedKey(salt: Self.salt, pin: "0142", using: .sha256)
                != PairingCrypto.derivedKey(salt: Self.salt, pin: "142", using: .sha256))
    }

    @Test func saltAndPINGoInThatOrder() {
        // salt || pin, not pin || salt. Swapping them changes the key.
        let swapped = PairingCrypto.hash(Data("0142".utf8) + Self.salt, using: .sha256).prefix(16)
        #expect(Data(swapped) != Data(PairingCrypto.derivedKey(salt: Self.salt, pin: "0142", using: .sha256)))
    }

    @Test func fullDigestsMatchVectors() {
        let salted = Self.salt + Data("0142".utf8)
        #expect(HostCrypto.hex(PairingCrypto.hash(salted, using: .sha1))
                == "ca57811e82ebf5cca93fac6d2921463ec2dacb4c")
        #expect(HostCrypto.hex(PairingCrypto.hash(salted, using: .sha256))
                == "345b7e32a66a85908b4825b4bbf72c1fca8da5be3c86a8ecc4a69c3c9074a528")
    }

    @Test func handshakeHashMaterialConcatenatesInOrder() {
        // challenge || certificate signature || secret: the layout both the
        // step 2 check and the step 3 response hash over.
        let material = HostCrypto.unhex("aabbccddeeff00112233445566778899")
            + HostCrypto.unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0")
            + HostCrypto.unhex("ffeeddccbbaa99887766554433221100")
        #expect(HostCrypto.hex(PairingCrypto.hash(material, using: .sha1))
                == "864f6b6481bbd673e18de29ae86195df8069b11c")
        #expect(HostCrypto.hex(PairingCrypto.hash(material, using: .sha256))
                == "79596412ac2b2be5f3ccdea10a81e9b7dd6eb971a057ace7ed7c0bad25250487")
    }

    // MARK: AES-128-ECB

    @Test func aesMatchesFIPS197KnownAnswer() throws {
        // FIPS-197 Appendix C.1, the published AES-128 vector.
        let key = HostCrypto.unhex("000102030405060708090a0b0c0d0e0f")
        let plaintext = HostCrypto.unhex("00112233445566778899aabbccddeeff")
        let ciphertext = try PairingCrypto.encrypt(plaintext, key: key)
        #expect(HostCrypto.hex(ciphertext) == "69c4e0d86a7b0430d8cdb78070b4c55a")
        #expect(try PairingCrypto.decrypt(ciphertext, key: key) == plaintext)
    }

    @Test func aesMultiBlockMatchesVector() throws {
        // Three blocks under the derived key from the vector above: the shape
        // step 2's reply arrives in.
        let key = HostCrypto.unhex("345b7e32a66a85908b4825b4bbf72c1f")
        let plaintext = HostCrypto.unhex("48656c6c6f2c2047616d6553747265616d21"
                                         + String(repeating: "0", count: 60))
        #expect(plaintext.count == 48)
        let ciphertext = try PairingCrypto.encrypt(plaintext, key: key)
        #expect(HostCrypto.hex(ciphertext)
                == "de67ced50d6bb2df5755ee7a89fcba55e3bb31ea81db999de046bd854b4859e1"
                + "9f603dd244e7054d74bba0018f2d7e3a")
        #expect(try PairingCrypto.decrypt(ciphertext, key: key) == plaintext)
    }

    @Test func aesRoundTripsEveryBlockCount() throws {
        let key = Data(PairingCrypto.randomBytes(count: 16))
        for blocks in 1...4 {
            let plaintext = Data(PairingCrypto.randomBytes(count: blocks * 16))
            let ciphertext = try PairingCrypto.encrypt(plaintext, key: key)
            #expect(ciphertext.count == plaintext.count)
            #expect(try PairingCrypto.decrypt(ciphertext, key: key) == plaintext)
        }
    }

    @Test func aesRejectsPartialBlocks() {
        let key = Data(PairingCrypto.randomBytes(count: 16))
        do {
            _ = try PairingCrypto.encrypt(Data(count: 17), key: key)
            Issue.record("encrypt accepted a 17-byte input")
        } catch PairingError.invalidBlockLength(let count) {
            #expect(count == 17)
        } catch {
            Issue.record("expected invalidBlockLength, got \(error)")
        }
    }

    @Test func aesRejectsWrongSizedKeys() {
        do {
            _ = try PairingCrypto.encrypt(Data(count: 16), key: Data(count: 24))
            Issue.record("encrypt accepted a 24-byte key")
        } catch PairingError.invalidKeyLength(let count) {
            #expect(count == 24)
        } catch {
            Issue.record("expected invalidKeyLength, got \(error)")
        }
    }

    @Test func zeroPaddingFillsToWholeBlocks() {
        #expect(PairingCrypto.zeroPaddedToBlock(Data(count: 20)).count == 32)
        #expect(PairingCrypto.zeroPaddedToBlock(Data(count: 32)).count == 32)
        #expect(PairingCrypto.zeroPaddedToBlock(Data(count: 16)).count == 16)
        let padded = PairingCrypto.zeroPaddedToBlock(Data([0xFF, 0xEE]))
        #expect(Array(padded) == [0xFF, 0xEE] + Array(repeating: 0, count: 14))
    }

    // MARK: Hex

    @Test func hexRoundTripsAndAcceptsEitherCase() {
        let data = Data(PairingCrypto.randomBytes(count: 64))
        let hex = PairingCrypto.hexEncode(data)
        #expect(hex == hex.lowercased())
        #expect(PairingCrypto.hexDecode(hex) == data)
        #expect(PairingCrypto.hexDecode(hex.uppercased()) == data)
        #expect(PairingCrypto.hexDecode("abc") == nil)
        #expect(PairingCrypto.hexDecode("zz") == nil)
    }

    // MARK: PIN

    @Test func generatedPINsAreAlwaysFourDigits() {
        var seen = Set<String>()
        for _ in 0..<500 {
            let pin = PairingCrypto.generatePIN()
            #expect(pin.count == 4)
            let allDigits = pin.allSatisfy(\.isNumber)
            #expect(allDigits)
            let value = Int(pin)
            #expect(value != nil && value! >= 0 && value! <= 9999)
            seen.insert(pin)
        }
        #expect(seen.count > 100, "500 draws collapsing to \(seen.count) values is not random")
    }

    // MARK: Digest selection

    @Test(arguments: [
        ("7.1.431.0", PairingHashAlgorithm.sha256),
        ("7.0.0.0", PairingHashAlgorithm.sha256),
        ("12.4.1.0", PairingHashAlgorithm.sha256),
        ("6.4.100.2", PairingHashAlgorithm.sha1),
        ("3.20.4.14", PairingHashAlgorithm.sha1),
        ("", PairingHashAlgorithm.sha1),
        ("garbage", PairingHashAlgorithm.sha1)
    ]) func algorithmFollowsAppVersionMajor(_ appVersion: String,
                                            _ expected: PairingHashAlgorithm) {
        #expect(PairingHashAlgorithm(appVersion: appVersion) == expected)
    }

    @Test func algorithmReadsFromServerInfo() {
        let info = ServerInfo(state: nil, appVersion: "7.1.431.0", gfeVersion: nil,
                              pairStatus: 0, serverCodecModeSupport: 0)
        #expect(PairingHashAlgorithm(serverInfo: info) == .sha256)
        #expect(PairingHashAlgorithm.sha256.digestLength == 32)
        #expect(PairingHashAlgorithm.sha1.digestLength == 20)
    }
}

// MARK: - Full handshake

@Suite struct PairingSessionTests {

    @Test func sha256HandshakeCompletesAndReturnsTheHostCertificate() async throws {
        try await withFixture(pin: "0142", sha256: true) { fixture in
            let der = try await fixture.session.pair(pin: "0142")

            // What comes back is the exact DER of the certificate the host
            // sent as PEM, which is what gets pinned for TLS.
            #expect(der == fixture.host.identity.certificateDER)
            let parsed = try Certificate(derEncoded: Array(der))
            #expect(parsed.subject.description.contains("NVIDIA GameStream Client"))

            let state = fixture.host.state.withLock { $0 }
            #expect(state.completed)
            #expect(state.steps == ["getservercert", "clientchallenge", "serverchallengeresp",
                                    "clientpairingsecret", "pairchallenge"])
            // The host received this client's real certificate in step 1.
            #expect(state.clientCertDER == fixture.clientIdentity.certificateDER)
        }
    }

    @Test func sha1HandshakeCompletes() async throws {
        try await withFixture(pin: "8931", sha256: false) { fixture in
            let der = try await fixture.session.pair(pin: "8931")
            #expect(der == fixture.host.identity.certificateDER)
            let state = fixture.host.state.withLock { $0 }
            #expect(state.completed)
            #expect(state.steps.count == 5)
        }
    }

    @Test func requestsCarryTheMoonlightParametersAndTheRightPorts() async throws {
        try await withFixture(pin: "0142") { fixture in
            let host = fixture.host
            let seen = Mutex<[URL]>([])
            StubURLProtocol.register(host: fixture.hostname) { request in
                if let url = request.url { seen.withLock { $0.append(url) } }
                return host.respond(to: request)
            }

            _ = try await fixture.session.pair(pin: "0142")

            let urls = seen.withLock { $0 }
            #expect(urls.count == 5)
            for url in urls {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                var values: [String: String] = [:]
                for item in items { values[item.name] = item.value }
                #expect(url.path == "/pair")
                #expect(values["devicename"] == "roth")
                #expect(values["updateState"] == "1")
                #expect(values["uniqueid"] != nil)
                #expect(values["uuid"] != nil)
            }
            #expect(urls.allSatisfy { $0.scheme == "https" && $0.port == 9411 })
        }
    }

    @Test func wrongPINSurfacesTheDistinctCase() async throws {
        try await withFixture(pin: "0142") { fixture in
            do {
                _ = try await fixture.session.pair(pin: "9999")
                Issue.record("pairing succeeded with the wrong PIN")
            } catch PairingError.incorrectPIN {
                // expected
            } catch {
                Issue.record("expected incorrectPIN, got \(error)")
            }
            let state = fixture.host.state.withLock { $0 }
            #expect(!state.completed)
            // Stopped before handing over our secret, and rolled the host back.
            #expect(!state.steps.contains("clientpairingsecret"))
            #expect(state.steps.last == "unpair")
        }
    }

    @Test func wrongPINOnTheSHA1BranchAlsoSurfacesIncorrectPIN() async throws {
        try await withFixture(pin: "0142", sha256: false) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "1111")
                Issue.record("pairing succeeded with the wrong PIN")
            } catch PairingError.incorrectPIN {
                // expected
            } catch {
                Issue.record("expected incorrectPIN, got \(error)")
            }
        }
    }

    @Test func flippedSignatureBitIsRejected() async throws {
        try await withFixture(pin: "0142", faults: HostFaults(corruptServerSignature: true)) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "0142")
                Issue.record("pairing accepted a corrupted server signature")
            } catch PairingError.invalidServerSignature {
                // expected
            } catch {
                Issue.record("expected invalidServerSignature, got \(error)")
            }
            let steps = fixture.host.state.withLock { $0.steps }
            #expect(steps.last == "unpair")
        }
    }

    @Test func unparseablePlainCertIsRejected() async throws {
        try await withFixture(pin: "0142", faults: HostFaults(garbagePlainCert: true)) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "0142")
                Issue.record("pairing accepted a plaincert that is not a certificate")
            } catch PairingError.invalidServerCertificate {
                // expected
            } catch {
                Issue.record("expected invalidServerCertificate, got \(error)")
            }
        }
    }

    @Test func shortChallengeResponseIsMalformed() async throws {
        try await withFixture(pin: "0142", faults: HostFaults(truncateChallengeResponse: true)) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "0142")
                Issue.record("pairing accepted a truncated challengeresponse")
            } catch PairingError.malformedResponse(let step, let field) {
                #expect(step == .clientChallenge)
                #expect(field == "challengeresponse")
            } catch {
                Issue.record("expected malformedResponse, got \(error)")
            }
        }
    }

    @Test(arguments: [
        ("getservercert", PairingStep.getServerCert),
        ("clientchallenge", PairingStep.clientChallenge),
        ("serverchallengeresp", PairingStep.serverChallengeResponse),
        ("clientpairingsecret", PairingStep.clientPairingSecret),
        ("pairchallenge", PairingStep.pairChallenge)
    ]) func pairedZeroAtAnyStepStopsTheHandshake(_ wireName: String,
                                                 _ expected: PairingStep) async throws {
        try await withFixture(pin: "0142", faults: HostFaults(notPairedAt: wireName)) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "0142")
                Issue.record("pairing ignored paired=0 at \(wireName)")
            } catch PairingError.notPaired(let step) {
                #expect(step == expected)
            } catch {
                Issue.record("expected notPaired(\(expected)), got \(error)")
            }
            let steps = fixture.host.state.withLock { $0.steps }
            #expect(steps.last == "unpair")
        }
    }

    @Test func nonSuccessStatusReportsTheStepAndCode() async throws {
        try await withFixture(pin: "0142", faults: HostFaults(rejectAt: "clientchallenge")) { fixture in
            do {
                _ = try await fixture.session.pair(pin: "0142")
                Issue.record("pairing ignored a non-200 status_code")
            } catch PairingError.hostRejected(let step, let code, let message) {
                #expect(step == .clientChallenge)
                #expect(code == 503)
                #expect(message == "Host busy")
            } catch {
                Issue.record("expected hostRejected, got \(error)")
            }
            let steps = fixture.host.state.withLock { $0.steps }
            #expect(steps.last == "unpair")
        }
    }

    @Test func unreachableHostSkipsTheRollbackRequest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("serval-pairing-client", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try await ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))
        // No Caracal listener is running on loopback, so the fixed port fails immediately.
        let session = PairingSession(address: HostAddress(host: "127.0.0.1"),
                                     identity: identity, credentials: nil, hashAlgorithm: .sha256)
        do {
            _ = try await session.pair(pin: "0142")
            Issue.record("pairing succeeded against a closed port")
        } catch NvHTTPError.unreachable {
            // expected, and reported as the transport error rather than
            // buried under a rollback failure
        } catch {
            Issue.record("expected unreachable, got \(error)")
        }
    }

    /// Cancelling the Task that runs a pairing has to reach the transport.
    /// `getservercert` carries the 600 s PIN timeout, so a cancel that stops at
    /// the UI leaves the connection open, and the host's pending pair session
    /// with it, for ten minutes, and a retry after the cancel looks broken.
    @Test func cancellingAPairingTearsDownTheHeldRequest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("serval-pairing-client", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try await ClientIdentity.loadOrCreate(store: FileIdentityStore(directory: directory))

        let hostname = "hang-\(UUID().uuidString.lowercased())"
        HangingURLProtocol.register(host: hostname)
        defer { HangingURLProtocol.unregister(host: hostname) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingURLProtocol.self]
        let session = PairingSession(address: HostAddress(host: hostname),
                                     identity: identity, credentials: nil, hashAlgorithm: .sha256,
                                     urlSession: URLSession(configuration: configuration))

        let task = Task { try await session.pair(pin: "0142") }
        guard await settles({ HangingURLProtocol.log(for: hostname).started == 1 }) else {
            task.cancel()
            Issue.record("the pairing request never reached the transport")
            return
        }

        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled pairing returned a certificate")
        } catch {
            // Expected. Which error it is depends on how far the request got;
            // what matters is that it ended now rather than in ten minutes.
        }
        #expect(await settles({ HangingURLProtocol.log(for: hostname).stopped == 1 }),
                "cancelling left the request loading")
    }
}

/// Polls `condition` until it holds or two seconds pass. The URL loading
/// system reports through its own queue, so the counters a cancel moves are
/// not readable in the same instant the cancel returns.
private func settles(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
