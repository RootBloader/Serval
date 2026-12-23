import Crypto
import Foundation

/// The signed file jumpstart pairing writes to a removable drive.
/// The host half is Caracal.4, whose `src/jumpstart.h` documents the
/// format; this must match it byte for byte.
///
/// Five LF-terminated lines, all hex lowercase:
/// ```
/// caracal-jumpstart-v1
/// nonce=<64 hex>
/// fingerprint=<64 hex, SHA-256 over the client certificate DER>
/// timestamp=<unix seconds, decimal>
/// signature=<512 hex, RSA-2048 PKCS#1 v1.5 SHA-256 over the four lines above>
/// ```
///
/// Nothing in the file is a bearer secret. The nonce only means something to
/// the host that issued it and dies on first use, the fingerprint names a
/// public certificate, and the signature proves the writer holds the client
/// key that will connect later. A copied or stale drive stops verifying the
/// moment the host rotates or consumes the nonce; the timestamp is a stated
/// expiry, never the gate.
public struct JumpstartFile: Sendable, Equatable {
    /// The fixed name the host looks for at the root of an arriving volume.
    public static let fileName = "jumpstart.txt"
    static let magic = "caracal-jumpstart-v1"
    /// Size of the nonce the host issues, in bytes.
    public static let nonceLength = 32
    /// RSA-2048 signature, hex encoded: 256 bytes, 512 characters.
    static let signatureHexLength = 512

    public let nonceHex: String
    public let fingerprintHex: String
    /// The timestamp exactly as written. It is part of the signed payload,
    /// so reserializing must reproduce it byte for byte, not reformat it.
    public let timestampText: String
    public let signatureHex: String

    public enum BuildError: Error, Equatable {
        /// The nonce handed in was not ``nonceLength`` bytes.
        case wrongNonceLength(Int)
    }

    /// Builds and signs the file for this identity. Deterministic: the same
    /// nonce, identity, and date serialize to the same bytes, because PKCS#1
    /// v1.5 signing has no randomness in it.
    public static func make(nonce: Data, identity: ClientIdentity,
                            date: Date = Date()) throws -> JumpstartFile {
        guard nonce.count == nonceLength else {
            throw BuildError.wrongNonceLength(nonce.count)
        }
        let nonceHex = PairingCrypto.hexEncode(nonce)
        let fingerprintHex = PairingCrypto.hexEncode(Data(SHA256.hash(data: identity.certificateDER)))
        let timestampText = String(UInt64(max(0, date.timeIntervalSince1970.rounded(.down))))
        let payload = signedPayload(nonceHex: nonceHex, fingerprintHex: fingerprintHex,
                                    timestampText: timestampText)
        let signatureHex = PairingCrypto.hexEncode(try identity.sign(payload))
        return JumpstartFile(nonceHex: nonceHex, fingerprintHex: fingerprintHex,
                             timestampText: timestampText, signatureHex: signatureHex)
    }

    /// The bytes the signature covers: the first four lines, each terminated
    /// by a single LF, exactly as serialized.
    static func signedPayload(nonceHex: String, fingerprintHex: String,
                              timestampText: String) -> Data {
        Data("\(magic)\nnonce=\(nonceHex)\nfingerprint=\(fingerprintHex)\ntimestamp=\(timestampText)\n".utf8)
    }

    var signedPayload: Data {
        Self.signedPayload(nonceHex: nonceHex, fingerprintHex: fingerprintHex,
                           timestampText: timestampText)
    }

    /// The exact bytes to write to the drive.
    public var serialized: Data {
        signedPayload + Data("signature=\(signatureHex)\n".utf8)
    }

    /// Whether the signature verifies against this identity's public key,
    /// the check the host performs against the certificate it stored at
    /// nonce-request time. Here for the tests that pin the format.
    public func verifies(against identity: ClientIdentity) -> Bool {
        guard let signature = PairingCrypto.hexDecode(signatureHex) else { return false }
        return identity.verify(signature: signature, for: signedPayload)
    }

    /// Strict parse mirroring the host's: exactly five lines, LF or CRLF,
    /// final newline optional, exact field order and prefixes, lowercase hex
    /// of the exact lengths, and a timestamp that fits unsigned 64 bits.
    /// Anything else is nil. Serval only ever reads its own output, so this
    /// exists for the tests that pin the contract.
    public static func parse(_ data: Data) -> JumpstartFile? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        guard lines.count == 5 else { return nil }
        lines = lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard lines[0] == magic,
              let nonceHex = value(of: lines[1], prefix: "nonce="),
              nonceHex.count == nonceLength * 2, isLowercaseHex(nonceHex),
              let fingerprintHex = value(of: lines[2], prefix: "fingerprint="),
              fingerprintHex.count == 64, isLowercaseHex(fingerprintHex),
              let timestampText = value(of: lines[3], prefix: "timestamp="),
              !timestampText.isEmpty, isASCIIDecimal(timestampText),
              UInt64(timestampText) != nil,
              let signatureHex = value(of: lines[4], prefix: "signature="),
              signatureHex.count == signatureHexLength, isLowercaseHex(signatureHex) else {
            return nil
        }
        return JumpstartFile(nonceHex: nonceHex, fingerprintHex: fingerprintHex,
                             timestampText: timestampText, signatureHex: signatureHex)
    }

    private static func value(of line: String, prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        return String(line.dropFirst(prefix.count))
    }

    private static func isLowercaseHex(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy {
            ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
        }
    }

    private static func isASCIIDecimal(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }
}

/// What `GET /jumpstart` returns: the nonce the host now holds for this
/// client certificate, and the host certificate to pin the same way PIN
/// pairing's getservercert reply is pinned.
public struct JumpstartNonceReply: Sendable, Hashable {
    /// 32 random bytes, stored on the host against this client certificate's
    /// fingerprint for 120 minutes and destroyed on first use.
    public var nonce: Data
    /// DER of the certificate the host's TLS port presents.
    public var serverCertDER: Data

    static func decode(_ data: Data) throws -> JumpstartNonceReply {
        let root = try NvXMLElement.validatedResponseRoot(data)
        guard let nonceHex = root.child("nonce"),
              let nonce = PairingCrypto.hexDecode(nonceHex),
              nonce.count == JumpstartFile.nonceLength,
              let certHex = root.child("plaincert"),
              let server = try? PairingSession.decodeServerCertificate(pem: certHex) else {
            throw NvHTTPError.malformedResponse
        }
        return JumpstartNonceReply(nonce: nonce, serverCertDER: server.der)
    }
}

/// What `GET /jumpstart/status` returns: what the host did with the file this
/// client's certificate is named in, if anything yet.
///
/// The drive is carried to a machine nobody is watching, so without this a
/// refused file and a drive still in a pocket look identical from here: both
/// leave the client polling. The host reports only outcomes it can pin to a
/// certificate, so a file too malformed to parse stays a host-log event.
public struct JumpstartStatusReply: Sendable, Hashable {
    /// Why the host refused the file. Raw values are the host's tokens, which
    /// never change spelling once shipped; anything unrecognized, including a
    /// reason added by a newer host, decodes as ``unspecified``.
    public enum Reason: String, Sendable, Hashable {
        /// The nonce matched but the signature over the file did not verify.
        case badSignature = "bad-signature"
        /// A nonce is held for this certificate, but the file names a different one.
        case staleNonce = "stale-nonce"
        /// The host holds no nonce for this certificate; it expired or was already spent.
        case noLiveNonce = "no-live-nonce"
        /// Refused for a reason this build has no wording for.
        case unspecified = "refused"
    }

    public enum State: Sendable, Hashable {
        /// No nonce outstanding and no outcome recorded: never asked, or aged out.
        case none
        /// A nonce is live and no file has named it yet.
        case waiting
        /// A file verified and this certificate is paired.
        case paired
        /// A file named this certificate and the host refused it.
        case rejected(Reason)
    }

    public var state: State

    static func decode(_ data: Data) throws -> JumpstartStatusReply {
        let root = try NvXMLElement.validatedResponseRoot(data)
        guard let state = root.child("state") else {
            throw NvHTTPError.malformedResponse
        }
        switch state {
        case "none": return JumpstartStatusReply(state: .none)
        case "waiting": return JumpstartStatusReply(state: .waiting)
        case "paired": return JumpstartStatusReply(state: .paired)
        case "rejected":
            let reason = root.child("reason").flatMap(Reason.init(rawValue:)) ?? .unspecified
            return JumpstartStatusReply(state: .rejected(reason))
        default:
            throw NvHTTPError.malformedResponse
        }
    }
}
