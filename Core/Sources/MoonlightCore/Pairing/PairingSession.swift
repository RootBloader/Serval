import Crypto
import Foundation
import X509

/// One run of the Moonlight pairing handshake against one host.
///
/// Pairing is five `/pair` round trips. All five go over TLS on port 9411 and
/// carry a challenge/response exchange keyed on a PIN the user reads off this
/// client and types into the host; the fifth proves the
/// client certificate the host just recorded is the one this client will
/// present from now on. The outcome is the host's certificate, DER-encoded,
/// which the caller pins on its ``HostRecord`` so every later HTTPS request
/// trusts that exact certificate and nothing else.
///
/// ### Wire layout, step by step
///
/// Names in `code` are the query parameter or response element the host sees.
/// `H` is SHA-256 or SHA-1 per ``PairingHashAlgorithm``, `L` its digest
/// length (32 or 20). `E`/`D` are AES-128-ECB under
/// `key = H(salt || pinASCII)[0..<16]`. `certSig(c)` is the signature
/// BIT STRING out of certificate `c`, 256 bytes for the RSA-2048 keys both
/// ends use. All hex on the wire is lowercase from us, either case from the
/// host.
///
/// 1. `phrase=getservercert`, `salt=`16 random bytes,
///    `clientcert=`hex of the client certificate PEM, plus
///    `devicename=roth&updateState=1`.
///    Reply: `paired=1`, `plaincert=`hex of the host certificate PEM.
///
/// 2. `clientchallenge=`hex of `E(clientChallenge)` where `clientChallenge`
///    is 16 random bytes: exactly one AES block.
///    Reply: `challengeresponse=`hex of `E(serverResponse || serverChallenge)`,
///    where `serverResponse = H(clientChallenge || certSig(serverCert) ||
///    serverSecret)` is `L` bytes and `serverChallenge` is 16. The host
///    zero-fills to a whole block, so the blob is 48 bytes on both branches
///    (`32 + 16`, and `20 + 16` rounded up); only the first `L + 16` matter.
///
/// 3. `serverchallengeresp=`hex of `E(H(serverChallenge ||
///    certSig(clientCert) || clientSecret)` zero-filled to 32 bytes`)`, with
///    `clientSecret` 16 fresh random bytes. 32 bytes covers both digests, so
///    the ciphertext is two blocks either way.
///    Reply: `pairingsecret=`hex of `serverSecret` (16 bytes) followed by the
///    host's RSA PKCS#1 v1.5 SHA-256 signature over those same 16 bytes.
///    This reply is where the handshake is actually decided: the signature
///    proves the host holds the key for the certificate from step 1, and
///    recomputing `serverResponse` now that `serverSecret` is known proves
///    both ends derived the same AES key, which proves the PIN matched.
///
/// 4. `clientpairingsecret=`hex of `clientSecret || sign(clientSecret)`,
///    the mirror of step 3's reply, signed by the client key.
///    Reply: `paired=1` once the host has checked it against the hash from
///    step 3.
///
/// 5. `phrase=pairchallenge` over HTTPS on the TLS port, presenting the client
///    identity and trusting only the certificate from step 1. Nothing is
///    exchanged; the round trip itself binds the pairing to the TLS identity,
///    and a host that answers `paired=1` here has committed the record.
///
/// Every reply is checked for `status_code` 200 and `paired == 1`, and any
/// failure sends `phrase=unpair` before throwing so a half-written record
/// does not sit on the host.
///
/// The digest and secret comparisons here are ordinary `==`, not constant
/// time. Moonlight does the same: an attacker who can time this exchange
/// already has to beat a fresh random 16-byte challenge per attempt and a
/// PIN that dies with the session, and the host, not this client, is the
/// party that rate-limits attempts.
public struct PairingSession: Sendable {
    /// Device name every Moonlight client reports. GFE shows it in its
    /// paired-device list; nothing keys on it, and moonlight-qt hardcodes
    /// this same value.
    static let deviceName = "roth"

    /// Parameters every step carries alongside its own.
    static let baseQuery = [
        URLQueryItem(name: "devicename", value: deviceName),
        URLQueryItem(name: "updateState", value: "1")
    ]

    /// The host being paired with.
    public let address: HostAddress

    /// Digest the exchange hashes with, from the host's `/serverinfo`.
    public let hashAlgorithm: PairingHashAlgorithm

    private let identity: ClientIdentity
    private let credentials: (any TLSCredentialProviding)?
    private let urlSession: URLSession?
    private let recorder: (any NvHTTPRecording)?

    /// - Parameters:
    ///   - address: Host to pair with. Every step uses TLS on port 9411.
    ///   - identity: This client's certificate and key. Its certificate is
    ///     what the host records as "this client".
    ///   - credentials: Supplies the same identity as a `SecIdentity` for the
    ///     TLS handshake in step 5. Required against a real host; only tests
    ///     driving a stubbed `urlSession` can pass nil.
    ///   - hashAlgorithm: `PairingHashAlgorithm(serverInfo:)` off the
    ///     `/serverinfo` fetched before pairing.
    ///   - urlSession: Injected transport, for tests.
    ///   - recorder: Captures the raw exchange, to turn a real
    ///     pairing into test fixtures, and to read the failing step when one
    ///     does not complete.
    public init(address: HostAddress,
                identity: ClientIdentity,
                credentials: (any TLSCredentialProviding)?,
                hashAlgorithm: PairingHashAlgorithm,
                urlSession: URLSession? = nil,
                recorder: (any NvHTTPRecording)? = nil) {
        self.address = address
        self.identity = identity
        self.credentials = credentials
        self.hashAlgorithm = hashAlgorithm
        self.urlSession = urlSession
        self.recorder = recorder
    }

    /// Runs the handshake and returns the host certificate, DER-encoded, for
    /// the caller to pin.
    ///
    /// - Parameter pin: The four digits shown to the user, from
    ///   ``PairingCrypto/generatePIN()``. The user has to have typed them into
    ///   the host's prompt before step 2 completes; the host blocks its reply
    ///   until they do, so this call stays outstanding for as long as the
    ///   user takes.
    /// - Throws: ``PairingError``. ``PairingError/incorrectPIN`` is the one
    ///   worth retrying; the rest mean the host or the network is the problem.
    public func pair(pin: String) async throws -> Data {
        let plain = NvHTTPClient(address: address, credentials: nil,
                                 pinnedServerCertDER: nil, urlSession: urlSession,
                                 recorder: recorder)
        do {
            return try await handshake(pin: pin, plain: plain)
        } catch {
            // Unwind the host's half-written record. Skipped when the host
            // was never reachable: there is nothing to unwind, and a second
            // doomed request would double the wait the user sits through.
            if !isUnreachable(error) {
                await unpair(on: plain)
            }
            throw error
        }
    }

    // MARK: - The exchange

    private func handshake(pin: String, plain: NvHTTPClient) async throws -> Data {
        let salt = PairingCrypto.randomBytes(count: PairingCrypto.nonceLength)
        let key = PairingCrypto.derivedKey(salt: salt, pin: pin, using: hashAlgorithm)
        let clientCertSignature = try clientCertificateSignature()

        // Step 1: hand over our certificate and the salt, take theirs.
        // The host does not answer this one until the user has typed the PIN
        // into its web UI, so it gets the long timeout.
        let certFields = try await send(.getServerCert, on: plain, secure: true, query: [
            URLQueryItem(name: "phrase", value: "getservercert"),
            URLQueryItem(name: "salt", value: PairingCrypto.hexEncode(salt)),
            URLQueryItem(name: "clientcert",
                         value: PairingCrypto.hexEncode(Data(identity.certificatePEM.utf8)))
        ], timeout: NvHTTPClient.pinEntryTimeout)
        let serverCertificatePEM = try Self.field("plaincert", in: certFields, step: .getServerCert)
        let serverCertificate = try Self.decodeServerCertificate(pem: serverCertificatePEM)
        let serverCertSignature = Data(serverCertificate.parsed.signature.rawRepresentation)

        // Step 2: one encrypted block out, the host's response blob back.
        let clientChallenge = PairingCrypto.randomBytes(count: PairingCrypto.nonceLength)
        let encryptedChallenge = try PairingCrypto.encrypt(clientChallenge, key: key)
        let challengeFields = try await send(.clientChallenge, on: plain, secure: true, query: [
            URLQueryItem(name: "clientchallenge", value: PairingCrypto.hexEncode(encryptedChallenge))
        ])
        let responseBlob = try PairingCrypto.decrypt(
            Self.hexField("challengeresponse", in: challengeFields, step: .clientChallenge),
            key: key
        )
        let digestLength = hashAlgorithm.digestLength
        guard responseBlob.count >= digestLength + PairingCrypto.nonceLength else {
            throw PairingError.malformedResponse(step: .clientChallenge, field: "challengeresponse")
        }
        // [0 ..< L] server's response hash, [L ..< L+16] server's challenge,
        // anything past that is the host's zero fill.
        let serverResponse = Data(responseBlob.prefix(digestLength))
        let serverChallenge = Data(responseBlob.dropFirst(digestLength).prefix(PairingCrypto.nonceLength))

        // Step 3: answer their challenge, and collect the material that
        // decides whether the PIN was right.
        let clientSecret = PairingCrypto.randomBytes(count: PairingCrypto.nonceLength)
        let clientResponse = PairingCrypto.hash(serverChallenge + clientCertSignature + clientSecret,
                                                using: hashAlgorithm)
        let encryptedResponse = try PairingCrypto.encrypt(PairingCrypto.zeroPaddedToBlock(clientResponse),
                                                          key: key)
        let secretFields = try await send(.serverChallengeResponse, on: plain, secure: true, query: [
            URLQueryItem(name: "serverchallengeresp", value: PairingCrypto.hexEncode(encryptedResponse))
        ])
        let pairingSecret = try Self.hexField("pairingsecret", in: secretFields,
                                              step: .serverChallengeResponse)
        guard pairingSecret.count > PairingCrypto.nonceLength else {
            throw PairingError.malformedResponse(step: .serverChallengeResponse, field: "pairingsecret")
        }
        // 16-byte secret, then the signature over it. moonlight slices a fixed
        // 256 bytes for the signature; taking the remainder is the same thing
        // for RSA-2048 and still right if a host ever ships a wider key.
        let serverSecret = Data(pairingSecret.prefix(PairingCrypto.nonceLength))
        let serverSignature = Data(pairingSecret.dropFirst(PairingCrypto.nonceLength))

        // Is the host holding the key for the certificate it sent in step 1?
        guard serverCertificate.parsed.publicKey.isValidSignature(
            serverSignature, for: serverSecret, signatureAlgorithm: .sha256WithRSAEncryption
        ) else {
            throw PairingError.invalidServerSignature
        }

        // Did both ends derive the same AES key? Only a matching PIN does
        // that, so a mismatch here is a mistyped PIN and nothing else: with a
        // wrong key the step 2 blob decrypted to noise, and this is the check
        // that notices.
        let expectedResponse = PairingCrypto.hash(clientChallenge + serverCertSignature + serverSecret,
                                                  using: hashAlgorithm)
        guard expectedResponse == serverResponse else {
            throw PairingError.incorrectPIN
        }

        // Step 4: our half of the same proof.
        let clientPairingSecret = clientSecret + (try identity.sign(clientSecret))
        _ = try await send(.clientPairingSecret, on: plain, secure: true, query: [
            URLQueryItem(name: "clientpairingsecret", value: PairingCrypto.hexEncode(clientPairingSecret))
        ])

        // Step 5: same exchange over TLS, pinning what step 1 handed us.
        let secureClient = NvHTTPClient(address: address, credentials: credentials,
                                        pinnedServerCertDER: serverCertificate.der,
                                        urlSession: urlSession, recorder: recorder)
        _ = try await send(.pairChallenge, on: secureClient, secure: true, query: [
            URLQueryItem(name: "phrase", value: "pairchallenge")
        ])

        return serverCertificate.der
    }

    // MARK: - Transport

    /// Sends one step and enforces the two invariants every reply has:
    /// `status_code` 200 and `paired` 1.
    private func send(_ step: PairingStep, on client: NvHTTPClient, secure: Bool,
                      query: [URLQueryItem],
                      timeout: TimeInterval = NvHTTPClient.defaultTimeout) async throws -> [String: String] {
        let response = try await client.pair(queryItems: Self.baseQuery + query, secure: secure,
                                             timeout: timeout)
        guard response.statusCode == 200 else {
            throw PairingError.hostRejected(step: step, statusCode: response.statusCode,
                                            message: response.statusMessage)
        }
        guard response.fields["paired"] == "1" else {
            throw PairingError.notPaired(step: step)
        }
        return response.fields
    }

    /// Best-effort rollback. Its own failure is not worth reporting: the
    /// error that got us here is the one the user needs to see.
    ///
    /// This has to be the `/unpair` endpoint rather than a `phrase=unpair` on
    /// `/pair`. Sunshine's pair handler knows only the `getservercert` and
    /// `pairchallenge` phrases; anything else falls through to a 404 without
    /// clearing the session it has already opened, and that stale session then
    /// fails the next attempt as an out-of-order `getservercert`. A user who
    /// mistypes a PIN would need three tries to recover from a two-try bug.
    private func unpair(on client: NvHTTPClient) async {
        _ = try? await client.unpair()
    }

    private func isUnreachable(_ error: any Error) -> Bool {
        if case NvHTTPError.unreachable = error { return true }
        return false
    }

    // MARK: - Field decoding

    private static func field(_ name: String, in fields: [String: String],
                              step: PairingStep) throws -> String {
        guard let value = fields[name], !value.isEmpty else {
            throw PairingError.malformedResponse(step: step, field: name)
        }
        return value
    }

    private static func hexField(_ name: String, in fields: [String: String],
                                 step: PairingStep) throws -> Data {
        guard let value = fields[name], let decoded = PairingCrypto.hexDecode(value), !decoded.isEmpty else {
            throw PairingError.malformedResponse(step: step, field: name)
        }
        return decoded
    }

    /// The client certificate's own signature, one of the three inputs to the
    /// step 3 hash. Parsing can only fail if the stored identity was
    /// corrupted after it was minted.
    private func clientCertificateSignature() throws -> Data {
        guard let parsed = try? Certificate(derEncoded: Array(identity.certificateDER)) else {
            throw PairingError.invalidClientCertificate
        }
        return Data(parsed.signature.rawRepresentation)
    }

    /// Turns the hex `plaincert` field into the host certificate.
    ///
    /// The DER is taken straight out of the PEM's base64 rather than by
    /// re-encoding the parsed certificate: what gets pinned has to be the
    /// exact bytes TLS will present later, and a re-serialization is only
    /// probably identical. Hosts sometimes hex a trailing NUL along with the
    /// PEM text, which `ignoreUnknownCharacters` drops with the newlines.
    static func decodeServerCertificate(pem hex: String) throws -> (der: Data, parsed: Certificate) {
        guard let pemData = PairingCrypto.hexDecode(hex),
              let pem = String(data: pemData, encoding: .utf8) ?? String(data: pemData, encoding: .isoLatin1),
              let begin = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----"),
              begin.upperBound <= end.lowerBound,
              let der = Data(base64Encoded: String(pem[begin.upperBound..<end.lowerBound]),
                             options: .ignoreUnknownCharacters),
              !der.isEmpty,
              let parsed = try? Certificate(derEncoded: Array(der)) else {
            throw PairingError.invalidServerCertificate
        }
        return (der, parsed)
    }
}
