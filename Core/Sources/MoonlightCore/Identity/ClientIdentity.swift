import Crypto
import Foundation
import SwiftASN1
import X509
import _CryptoExtras

/// The identity a Moonlight client presents to hosts: a 2048-bit RSA key and
/// a self-signed certificate, minted once and reused for every pairing.
/// Sunshine and GameStream key the paired-client list on this certificate, so
/// losing it means re-pairing; ``loadOrCreate(store:)`` generates on first
/// launch and loads the same identity ever after.
public struct ClientIdentity: Sendable {
    /// The CN every Moonlight client uses. Hosts display it and some match
    /// on it; do not change.
    static let commonName = "NVIDIA GameStream Client"
    /// 20 years, in whole seconds so the 1-second resolution of X.509
    /// validity timestamps preserves the span exactly.
    static let validityInterval: TimeInterval = 20 * 365 * 24 * 60 * 60

    /// The certificate, DER. What TLS presents.
    public let certificateDER: Data
    // _RSA.Signing.PrivateKey is Sendable in swift-crypto, so the whole
    // struct is Sendable without any @unchecked.
    private let privateKey: _RSA.Signing.PrivateKey

    /// The certificate, PEM. What the pairing HTTP exchange sends.
    public var certificatePEM: String {
        "-----BEGIN CERTIFICATE-----\n"
            + certificateDER.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END CERTIFICATE-----\n"
    }

    /// Loads the stored identity, or mints and saves one on first run, off
    /// whatever actor calls it.
    ///
    /// First run generates an RSA-2048 key, issues a certificate, and writes
    /// both to the Keychain: 113ms in a release build, with a long tail from
    /// the prime search. The app target is MainActor by default, so the
    /// obvious call site would put all of that on the main thread. This
    /// overload is `nonisolated async`, which runs it on the cooperative pool
    /// instead. Prefer it everywhere the caller can await.
    public static func loadOrCreate(store: any IdentityStore) async throws -> ClientIdentity {
        try resolve(store: store)
    }

    /// Loads the stored identity, or mints and saves one on first run.
    public static func loadOrCreate(store: any IdentityStore) throws -> ClientIdentity {
        try resolve(store: store)
    }

    /// The work behind both entry points. It lives here rather than in the
    /// synchronous overload because inside the async one, `loadOrCreate`
    /// resolves back to the async overload.
    private static func resolve(store: any IdentityStore) throws -> ClientIdentity {
        if let stored = try store.load() {
            return try ClientIdentity(stored: stored)
        }
        let fresh = try generate()
        try store.save(StoredIdentity(certificateDER: fresh.certificateDER, privateKeyDER: fresh.privateKey.derRepresentation))
        return fresh
    }

    /// SHA-256 + RSA PKCS#1 v1.5, the signature the pairing challenge
    /// exchange requires. (PSS would be stronger; hosts don't speak it.)
    public func sign(_ data: Data) throws -> Data {
        try privateKey.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
    }

    /// Checks a signature made by ``sign(_:)``'s scheme against this
    /// identity's public key.
    public func verify(signature: Data, for data: Data) -> Bool {
        privateKey.publicKey.isValidSignature(
            _RSA.Signing.RSASignature(rawRepresentation: signature),
            for: SHA256.hash(data: data),
            padding: .insecurePKCS1v1_5
        )
    }

    private init(certificateDER: Data, privateKey: _RSA.Signing.PrivateKey) {
        self.certificateDER = certificateDER
        self.privateKey = privateKey
    }

    private init(stored: StoredIdentity) throws {
        self.certificateDER = stored.certificateDER
        self.privateKey = try _RSA.Signing.PrivateKey(derRepresentation: stored.privateKeyDER)
    }

    private static func generate() throws -> ClientIdentity {
        let privateKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let name = try DistinguishedName {
            CommonName(commonName)
        }
        // Whole seconds: X.509 timestamps carry no sub-second field, and a
        // truncated fraction would shift the round-tripped validity span.
        let notBefore = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

        // Random 16-byte serial. Forcing the top byte into 0x40...0x7F keeps
        // the DER INTEGER positive (high bit clear) and never zero.
        var serialBytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        serialBytes[0] = serialBytes[0] & 0x7F | 0x40

        let certificate = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(bytes: serialBytes),
            publicKey: Certificate.PublicKey(privateKey.publicKey),
            notValidBefore: notBefore,
            notValidAfter: notBefore.addingTimeInterval(validityInterval),
            issuer: name,
            subject: name,
            signatureAlgorithm: .sha256WithRSAEncryption,
            extensions: Certificate.Extensions(),
            issuerPrivateKey: Certificate.PrivateKey(privateKey)
        )
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return ClientIdentity(certificateDER: Data(serializer.serializedBytes), privateKey: privateKey)
    }
}
