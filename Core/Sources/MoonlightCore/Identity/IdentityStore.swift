import Foundation

/// A client identity as persisted between launches: the certificate and its
/// private key, both DER-encoded.
public struct StoredIdentity: Sendable, Equatable {
    /// X.509 certificate, DER.
    public var certificateDER: Data
    /// RSA private key, PKCS#1 DER — the format both `_RSA` in swift-crypto
    /// and `SecKeyCreateWithData` accept without conversion.
    public var privateKeyDER: Data

    public init(certificateDER: Data, privateKeyDER: Data) {
        self.certificateDER = certificateDER
        self.privateKeyDER = privateKeyDER
    }
}

/// Where the client identity lives between launches. The app uses
/// ``KeychainIdentityStore`` (URLSession client-certificate auth needs a
/// `SecIdentity`, which only exists for Keychain-resident items); tests use
/// ``FileIdentityStore``.
public protocol IdentityStore: Sendable {
    /// The previously saved identity, or nil if none exists yet.
    func load() throws -> StoredIdentity?
    /// Persists the identity, replacing any previous one.
    func save(_ identity: StoredIdentity) throws
}
