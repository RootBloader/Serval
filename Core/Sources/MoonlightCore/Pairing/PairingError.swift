import Foundation

/// The five `/pair` round trips, in order. Carried in errors so a failure
/// names the step it happened on; the raw value is the wire phrase or
/// parameter that identifies the step to the host.
public enum PairingStep: String, Sendable, Hashable, CaseIterable {
    case getServerCert = "getservercert"
    case clientChallenge = "clientchallenge"
    case serverChallengeResponse = "serverchallengeresp"
    case clientPairingSecret = "clientpairingsecret"
    case pairChallenge = "pairchallenge"
}

/// Why a pairing attempt stopped.
///
/// ``incorrectPIN`` is the one a user can act on and the one the UI must
/// separate from the rest: a mistyped PIN is not a protocol error, it is the
/// only outcome the protocol has for a failed authentication.
public enum PairingError: Error, Sendable {
    /// The host answered a step with a non-200 `status_code`.
    case hostRejected(step: PairingStep, statusCode: Int, message: String?)

    /// The host answered 200 but did not report `paired` as `1`. Usually
    /// another client is already mid-pairing, or the user let the host's PIN
    /// prompt time out.
    case notPaired(step: PairingStep)

    /// A field the step needs was missing from the reply, or was not the hex
    /// or the length the protocol defines.
    case malformedResponse(step: PairingStep, field: String)

    /// The host's `plaincert` was not a certificate this client can parse.
    case invalidServerCertificate

    /// This client's own certificate did not parse. Only reachable if the
    /// stored identity was corrupted after it was minted.
    case invalidClientCertificate

    /// The PIN this session used and the PIN typed into the host disagree.
    /// The wrong AES key turns the server's challenge response into noise,
    /// and the hash check over it is what catches that.
    case incorrectPIN

    /// The host's signature over its pairing secret did not verify against
    /// the public key in the certificate it sent. Something is between this
    /// client and the host.
    case invalidServerSignature

    /// A block-cipher input was not a whole number of AES blocks.
    case invalidBlockLength(Int)

    /// An AES key was not 16 bytes.
    case invalidKeyLength(Int)

    /// CommonCrypto refused the operation; carries its `CCCryptorStatus`.
    case cryptoFailure(status: Int32)
}
