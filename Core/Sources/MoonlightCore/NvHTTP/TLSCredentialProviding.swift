import Security

/// Supplies the client certificate identity minted at pairing time.
/// `NvHTTPClient` presents it when a host asks for a client certificate during
/// the TLS handshake; ``KeychainIdentityStore`` provides the implementation.
public protocol TLSCredentialProviding: Sendable {
    func clientIdentity() throws -> SecIdentity
}
