import CommonCrypto
import Crypto
import Foundation

/// Digest the pairing handshake hashes with.
///
/// GameStream changed this at generation 7: GFE 3.x (appversion 7.x) and
/// Sunshine, which reports the same appversion, hash with SHA-256; earlier GFE
/// generations hash with SHA-1. The two branches differ in the derived key
/// (truncation source), in how wide the server's response field is inside the
/// decrypted challenge blob, and in how much zero padding the response needs
/// before it fills whole AES blocks.
public enum PairingHashAlgorithm: String, Sendable, Hashable, CaseIterable {
    case sha1
    case sha256

    /// Digest width in bytes. The handshake slices fixed-width fields out of
    /// decrypted blobs by this length, so it is protocol, not detail.
    public var digestLength: Int {
        switch self {
        case .sha1: 20
        case .sha256: 32
        }
    }

    /// Picks the digest from a host's `/serverinfo`.
    public init(serverInfo: ServerInfo) {
        self.init(appVersion: serverInfo.appVersion)
    }

    /// Picks the digest from a GameStream `appversion` string: major >= 7
    /// means SHA-256. An unparseable version reads as pre-7 and takes the
    /// SHA-1 branch, which is what moonlight does.
    public init(appVersion: String) {
        let major = appVersion.split(separator: ".").first.flatMap { Int($0) } ?? 0
        self = major >= 7 ? .sha256 : .sha1
    }
}

/// The primitives the pairing handshake is built from: the PIN-to-key
/// derivation, raw AES-128-ECB, and the hex codec the `/pair` query and
/// response fields use. Static and free of session state so the vectors are
/// testable on their own.
public enum PairingCrypto {
    /// AES block width. Every ciphertext the handshake moves is a whole
    /// number of these.
    public static let blockSize = 16

    /// AES-128: the derived key is the first 16 bytes of the salted-PIN hash,
    /// whichever digest produced it.
    public static let keyLength = 16

    /// Width of the random salt, the two challenges, and the two secrets.
    /// All four are 16 bytes in the protocol.
    public static let nonceLength = 16

    // MARK: - Hashing and key derivation

    public static func hash(_ data: Data, using algorithm: PairingHashAlgorithm) -> Data {
        switch algorithm {
        case .sha1: Data(Insecure.SHA1.hash(data: data))
        case .sha256: Data(SHA256.hash(data: data))
        }
    }

    /// The handshake's AES key: `hash(salt || PIN)` truncated to 16 bytes.
    ///
    /// The PIN contributes its ASCII digits, not its numeric value, and the
    /// salt goes first. Both sides derive the same key only when the user
    /// types the same four digits into the host that this client generated,
    /// which is the entire authentication story of moonlight pairing.
    public static func derivedKey(salt: Data, pin: String,
                                  using algorithm: PairingHashAlgorithm) -> Data {
        hash(salt + Data(pin.utf8), using: algorithm).prefix(keyLength)
    }

    // MARK: - AES-128-ECB

    /// AES-128-ECB, no padding. Input must already be a whole number of
    /// blocks; use ``zeroPaddedToBlock(_:)`` where the protocol pads.
    ///
    /// ECB is the wrong mode for anything general, and it is not a choice: the
    /// host encrypts and decrypts the challenge blobs block by block with a
    /// bare `AES_encrypt`, so anything else fails to interoperate.
    public static func encrypt(_ plaintext: Data, key: Data) throws -> Data {
        try crypt(CCOperation(kCCEncrypt), plaintext, key: key)
    }

    /// AES-128-ECB decryption, the inverse of ``encrypt(_:key:)``.
    public static func decrypt(_ ciphertext: Data, key: Data) throws -> Data {
        try crypt(CCOperation(kCCDecrypt), ciphertext, key: key)
    }

    /// Zero-fills `data` up to the next whole AES block, returning it
    /// unchanged when it already fits. The handshake pads this way rather
    /// than with PKCS#7 because the host reads fixed offsets out of the
    /// plaintext and ignores the tail.
    public static func zeroPaddedToBlock(_ data: Data) -> Data {
        let remainder = data.count % blockSize
        guard remainder != 0 else { return data }
        return data + Data(count: blockSize - remainder)
    }

    private static func crypt(_ operation: CCOperation, _ input: Data, key: Data) throws -> Data {
        guard key.count == keyLength else {
            throw PairingError.invalidKeyLength(key.count)
        }
        guard !input.isEmpty, input.count % blockSize == 0 else {
            throw PairingError.invalidBlockLength(input.count)
        }
        var output = Data(count: input.count)
        var written = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            input.withUnsafeBytes { inputBytes in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            keyBytes.baseAddress, keyBytes.count,
                            nil,
                            inputBytes.baseAddress, inputBytes.count,
                            outputBytes.baseAddress, outputBytes.count,
                            &written)
                }
            }
        }
        guard status == kCCSuccess, written == input.count else {
            throw PairingError.cryptoFailure(status: status)
        }
        return output
    }

    // MARK: - Randomness

    /// Cryptographically random bytes, from the system generator behind
    /// `SystemRandomNumberGenerator`.
    public static func randomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// A fresh pairing PIN: four decimal digits, zero-padded, "0000" through
    /// "9999". The user reads this off our UI and types it into the host, so
    /// it stays four characters even when the number is small.
    public static func generatePIN() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(format: "%04u", UInt32.random(in: 0..<10_000, using: &generator))
    }

    // MARK: - Hex

    /// Lowercase hex, the form moonlight sends. Hosts parse either case.
    public static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes hex of either case; nil on an odd length or a non-hex digit.
    /// Sunshine answers in uppercase, measured off a real host and pinned by
    /// `SunshineTranscriptTests`. Accepting one case would fail every step that
    /// carries a payload.
    public static func hexDecode(_ hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else {
                return nil
            }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
