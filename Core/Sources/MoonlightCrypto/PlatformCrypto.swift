import CommonCrypto
import CryptoKit
import Foundation

// Native replacement for moonlight-common-c's PlatformCrypto.c OpenSSL backend.
// The C core is compiled without that file and links against these @_cdecl
// definitions instead: AES-GCM through CryptoKit, streaming AES-CBC through
// CommonCrypto, randomness through arc4random_buf.
//
// Semantics mirrored from the OpenSSL implementation:
//  - Keys are always AES-128.
//  - GCM calls are one-shot; the IV may change from message to message.
//  - CBC contexts stream: cipher state chains across calls until
//    CIPHER_FLAG_RESET_IV, and CIPHER_FLAG_FINISH ends a padded message.
//  - CIPHER_FLAG_PAD_TO_BLOCK_SIZE pads the input buffer *in place*. PKCS#7
//    always adds padding, so an aligned input grows by a whole block.
//  - GCM decryption refuses a sequence number it has already accepted, unless
//    CIPHER_FLAG_NO_REPLAY_CHECK is set. Only a message that authenticates is
//    recorded, so a forged one can't block the real one.
//
// The C prototypes are in PlatformCrypto.h. Nothing checks these signatures
// against them, so a changed parameter there compiles, links and misreads its
// arguments. PlatformCryptoTests calls through the C header to catch that.

private let ALGORITHM_AES_CBC: Int32 = 1
private let ALGORITHM_AES_GCM: Int32 = 2

private let CIPHER_FLAG_RESET_IV: Int32 = 0x01
private let CIPHER_FLAG_FINISH: Int32 = 0x02
private let CIPHER_FLAG_PAD_TO_BLOCK_SIZE: Int32 = 0x04
private let CIPHER_FLAG_NO_REPLAY_CHECK: Int32 = 0x08

private let aesBlockSize = 16

/// Which of the last 512 sequence numbers have been accepted, as in
/// PlatformCrypto.c. Bit `n` of the bitmap is `newest - n`.
private struct ReplayWindow {
    static let size: UInt32 = 512

    private var newest: UInt32?
    private var seen: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        = (0, 0, 0, 0, 0, 0, 0, 0)

    /// Sequence numbers wrap, so one is newer when it's less than half the
    /// range ahead.
    private static func isNewer(_ sequence: UInt32, than newest: UInt32) -> Bool {
        let ahead = sequence &- newest
        return ahead > 0 && ahead < 0x8000_0000
    }

    func isReplay(_ sequence: UInt32) -> Bool {
        guard let newest, !Self.isNewer(sequence, than: newest) else { return false }
        let age = newest &- sequence
        guard age < Self.size else { return true }
        return withUnsafeBytes(of: seen) { bytes in
            bytes.bindMemory(to: UInt64.self)[Int(age / 64)] & (1 << UInt64(age % 64)) != 0
        }
    }

    mutating func record(_ sequence: UInt32) {
        guard let newest else {
            self.newest = sequence
            seen.0 = 1
            return
        }
        if Self.isNewer(sequence, than: newest) {
            slide(by: sequence &- newest)
            self.newest = sequence
        } else {
            mark(age: newest &- sequence)
        }
    }

    private mutating func mark(age: UInt32) {
        guard age < Self.size else { return }
        withUnsafeMutableBytes(of: &seen) { bytes in
            bytes.bindMemory(to: UInt64.self)[Int(age / 64)] |= 1 << UInt64(age % 64)
        }
    }

    private mutating func slide(by distance: UInt32) {
        withUnsafeMutableBytes(of: &seen) { bytes in
            let words = bytes.bindMemory(to: UInt64.self)
            let wordShift = Int(min(distance, Self.size) / 64)
            let bitShift = UInt64(distance % 64)
            for index in words.indices.reversed() {
                let source = index - wordShift
                var word = source >= 0 ? words[source] << bitShift : 0
                if bitShift > 0, source >= 1 {
                    word |= words[source - 1] >> (64 - bitShift)
                }
                words[index] = word
            }
        }
        mark(age: 0)
    }
}

private final class CryptoContext {
    var cryptor: CCCryptorRef?
    var operation = CCOperation(kCCEncrypt)
    var key = [UInt8]()
    var replayWindows: [ReplayWindow]

    init(replayWindowCount: Int) {
        replayWindows = Array(repeating: ReplayWindow(), count: replayWindowCount)
    }

    deinit {
        if let cryptor {
            CCCryptorRelease(cryptor)
        }
    }
}

@_cdecl("PltCreateCryptoContext")
public func PltCreateCryptoContext(_ replayWindowCount: UInt8) -> UnsafeMutableRawPointer? {
    let context = CryptoContext(replayWindowCount: Int(replayWindowCount))
    return UnsafeMutableRawPointer(Unmanaged.passRetained(context).toOpaque())
}

@_cdecl("PltDestroyCryptoContext")
public func PltDestroyCryptoContext(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<CryptoContext>.fromOpaque(context).release()
}

@_cdecl("PltGenerateRandomData")
public func PltGenerateRandomData(_ data: UnsafeMutablePointer<UInt8>?, _ length: Int32) -> Bool {
    if length == 0 { return true }
    guard let data, length > 0 else { return false }
    arc4random_buf(data, Int(length))
    return true
}

@_cdecl("PltEncryptMessage")
public func PltEncryptMessage(_ context: UnsafeMutableRawPointer?, _ algorithm: Int32, _ flags: Int32,
                              _ key: UnsafeMutablePointer<UInt8>?, _ keyLength: Int32,
                              _ iv: UnsafeMutablePointer<UInt8>?, _ ivLength: Int32,
                              _ tag: UnsafeMutablePointer<UInt8>?, _ tagLength: Int32,
                              _ inputData: UnsafeMutablePointer<UInt8>?, _ inputDataLength: Int32,
                              _ outputData: UnsafeMutablePointer<UInt8>?, _ outputDataLength: UnsafeMutablePointer<Int32>?) -> Bool {
    guard let context, let key, let iv, let outputData, let outputDataLength,
          keyLength == kCCKeySizeAES128 else {
        return false
    }

    switch algorithm {
    case ALGORITHM_AES_GCM:
        guard let tag, tagLength == aesBlockSize, let inputData else { return false }
        do {
            let sealed = try AES.GCM.seal(Data(bytes: inputData, count: Int(inputDataLength)),
                                          using: SymmetricKey(data: Data(bytes: key, count: Int(keyLength))),
                                          nonce: AES.GCM.Nonce(data: Data(bytes: iv, count: Int(ivLength))))
            sealed.ciphertext.copyBytes(to: outputData, count: sealed.ciphertext.count)
            sealed.tag.copyBytes(to: tag, count: Int(tagLength))
            outputDataLength.pointee = Int32(sealed.ciphertext.count)
            return true
        } catch {
            return false
        }

    case ALGORITHM_AES_CBC:
        guard tag == nil, tagLength == 0, let inputData else { return false }

        var effectiveLength = Int(inputDataLength)
        if (flags & CIPHER_FLAG_PAD_TO_BLOCK_SIZE) != 0 {
            // Matches addPkcs7PaddingInPlace(). The caller's buffer has room for
            // ROUND_TO_PKCS7_PADDED_LEN() bytes.
            let padding = aesBlockSize - effectiveLength % aesBlockSize
            (inputData + effectiveLength).initialize(repeating: UInt8(padding), count: padding)
            effectiveLength += padding
        }

        let box = Unmanaged<CryptoContext>.fromOpaque(context).takeUnretainedValue()
        return cbcCrypt(box, CCOperation(kCCEncrypt), flags,
                        key: key, keyLength: keyLength, iv: iv,
                        input: inputData, inputLength: effectiveLength,
                        output: outputData, outputLength: outputDataLength)

    default:
        return false
    }
}

@_cdecl("PltDecryptMessage")
public func PltDecryptMessage(_ context: UnsafeMutableRawPointer?, _ algorithm: Int32, _ flags: Int32,
                              _ replayWindowIndex: UInt8, _ sequenceNumber: UInt32,
                              _ key: UnsafeMutablePointer<UInt8>?, _ keyLength: Int32,
                              _ iv: UnsafeMutablePointer<UInt8>?, _ ivLength: Int32,
                              _ tag: UnsafeMutablePointer<UInt8>?, _ tagLength: Int32,
                              _ inputData: UnsafeMutablePointer<UInt8>?, _ inputDataLength: Int32,
                              _ outputData: UnsafeMutablePointer<UInt8>?, _ outputDataLength: UnsafeMutablePointer<Int32>?) -> Bool {
    guard let context, let key, let iv, let outputData, let outputDataLength,
          keyLength == kCCKeySizeAES128 else {
        return false
    }
    let box = Unmanaged<CryptoContext>.fromOpaque(context).takeUnretainedValue()

    switch algorithm {
    case ALGORITHM_AES_GCM:
        guard let tag, tagLength == aesBlockSize, let inputData else { return false }
        let window = (flags & CIPHER_FLAG_NO_REPLAY_CHECK) == 0 ? Int(replayWindowIndex) : nil
        if let window {
            guard box.replayWindows.indices.contains(window),
                  !box.replayWindows[window].isReplay(sequenceNumber) else { return false }
        }
        do {
            let sealedBox = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(bytes: iv, count: Int(ivLength))),
                                                  ciphertext: Data(bytes: inputData, count: Int(inputDataLength)),
                                                  tag: Data(bytes: tag, count: Int(tagLength)))
            let plaintext = try AES.GCM.open(sealedBox,
                                             using: SymmetricKey(data: Data(bytes: key, count: Int(keyLength))))
            plaintext.copyBytes(to: outputData, count: plaintext.count)
            outputDataLength.pointee = Int32(plaintext.count)
            if let window {
                box.replayWindows[window].record(sequenceNumber)
            }
            return true
        } catch {
            return false
        }

    case ALGORITHM_AES_CBC:
        guard tag == nil, tagLength == 0, let inputData else { return false }
        return cbcCrypt(box, CCOperation(kCCDecrypt), flags,
                        key: key, keyLength: keyLength, iv: iv,
                        input: inputData, inputLength: Int(inputDataLength),
                        output: outputData, outputLength: outputDataLength)

    default:
        return false
    }
}

private func cbcCrypt(_ box: CryptoContext, _ operation: CCOperation, _ flags: Int32,
                      key: UnsafeMutablePointer<UInt8>, keyLength: Int32,
                      iv: UnsafeMutablePointer<UInt8>,
                      input: UnsafeMutablePointer<UInt8>, inputLength: Int,
                      output: UnsafeMutablePointer<UInt8>, outputLength: UnsafeMutablePointer<Int32>) -> Bool {
    if box.cryptor == nil {
        box.operation = operation
        box.key = Array(UnsafeBufferPointer(start: key, count: Int(keyLength)))
    } else if box.operation != operation {
        // Changing direction on a live context is unsupported, as upstream documents.
        return false
    }

    if box.cryptor == nil || (flags & CIPHER_FLAG_RESET_IV) != 0 {
        // Recreating is the reliable way to reset chaining state, including after
        // a prior CCCryptorFinal. PKCS#7 padding stays enabled to match OpenSSL's
        // EVP default: harmless mid-stream, applied/stripped only at Final.
        if let cryptor = box.cryptor {
            CCCryptorRelease(cryptor)
            box.cryptor = nil
        }
        var cryptor: CCCryptorRef?
        guard CCCryptorCreate(box.operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                              box.key, box.key.count, iv, &cryptor) == CCCryptorStatus(kCCSuccess),
              let cryptor else {
            return false
        }
        box.cryptor = cryptor
    }

    guard let cryptor = box.cryptor else { return false }

    var written = 0
    var total = 0
    guard CCCryptorUpdate(cryptor, input, inputLength,
                          output, CCCryptorGetOutputLength(cryptor, inputLength, false),
                          &written) == CCCryptorStatus(kCCSuccess) else {
        return false
    }
    total = written

    if (flags & CIPHER_FLAG_FINISH) != 0 {
        guard CCCryptorFinal(cryptor, output + total,
                             CCCryptorGetOutputLength(cryptor, 0, true),
                             &written) == CCCryptorStatus(kCCSuccess) else {
            return false
        }
        total += written
        // A finished cryptor cannot stream further; the next call must reset the IV,
        // which rebuilds it.
        CCCryptorRelease(cryptor)
        box.cryptor = nil
    }

    outputLength.pointee = Int32(total)
    return true
}
