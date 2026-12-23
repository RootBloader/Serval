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
//  - CIPHER_FLAG_PAD_TO_BLOCK_SIZE pads the input buffer *in place*, and only
//    up to the next block boundary (no extra block when already aligned).

private let ALGORITHM_AES_CBC: Int32 = 1
private let ALGORITHM_AES_GCM: Int32 = 2

private let CIPHER_FLAG_RESET_IV: Int32 = 0x01
private let CIPHER_FLAG_FINISH: Int32 = 0x02
private let CIPHER_FLAG_PAD_TO_BLOCK_SIZE: Int32 = 0x04

private let aesBlockSize = 16

private final class CryptoContext {
    var cryptor: CCCryptorRef?
    var operation = CCOperation(kCCEncrypt)
    var key = [UInt8]()

    deinit {
        if let cryptor {
            CCCryptorRelease(cryptor)
        }
    }
}

@_cdecl("PltCreateCryptoContext")
public func PltCreateCryptoContext() -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer(Unmanaged.passRetained(CryptoContext()).toOpaque())
}

@_cdecl("PltDestroyCryptoContext")
public func PltDestroyCryptoContext(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<CryptoContext>.fromOpaque(context).release()
}

@_cdecl("PltGenerateRandomData")
public func PltGenerateRandomData(_ data: UnsafeMutableRawPointer?, _ length: Int32) {
    guard let data, length > 0 else { return }
    arc4random_buf(data, Int(length))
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
            // Matches addPkcs7PaddingInPlace(): rounds up to the block boundary,
            // adding nothing when the input is already aligned.
            let paddedLength = (effectiveLength + aesBlockSize - 1) / aesBlockSize * aesBlockSize
            let paddingByte = UInt8(aesBlockSize - (effectiveLength % aesBlockSize))
            if paddedLength > effectiveLength {
                (inputData + effectiveLength).initialize(repeating: paddingByte, count: paddedLength - effectiveLength)
            }
            effectiveLength = paddedLength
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
            let sealedBox = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(bytes: iv, count: Int(ivLength))),
                                                  ciphertext: Data(bytes: inputData, count: Int(inputDataLength)),
                                                  tag: Data(bytes: tag, count: Int(tagLength)))
            let plaintext = try AES.GCM.open(sealedBox,
                                             using: SymmetricKey(data: Data(bytes: key, count: Int(keyLength))))
            plaintext.copyBytes(to: outputData, count: plaintext.count)
            outputDataLength.pointee = Int32(plaintext.count)
            return true
        } catch {
            return false
        }

    case ALGORITHM_AES_CBC:
        guard tag == nil, tagLength == 0, let inputData else { return false }
        let box = Unmanaged<CryptoContext>.fromOpaque(context).takeUnretainedValue()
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
