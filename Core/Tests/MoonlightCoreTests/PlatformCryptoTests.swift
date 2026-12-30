import CMoonlight
import Foundation
import MoonlightCore
import Testing

private func hex(_ string: String) -> [UInt8] {
    var bytes = [UInt8]()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        bytes.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

@Suite struct PlatformCryptoTests {

    // AES-128-GCM known-answer test: McGrew & Viega GCM spec, test case 3
    // (96-bit IV, 64-byte plaintext, no AAD).
    @Test func gcmKnownAnswer() {
        var key = hex("feffe9928665731c6d6a8f9467308308")
        var iv = hex("cafebabefacedbaddecaf888")
        var plaintext = hex("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
                          + "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255")
        let expectedCiphertext = hex("42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e"
                                   + "21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091473f5985")
        let expectedTag = hex("4d5c2af327cd64a62cf35abd2ba6fab4")

        let ctx = PltCreateCryptoContext(0)
        defer { PltDestroyCryptoContext(ctx) }

        var ciphertext = [UInt8](repeating: 0, count: plaintext.count)
        var tag = [UInt8](repeating: 0, count: 16)
        var outLength: Int32 = 0
        let ok = PltEncryptMessage(ctx, ALGORITHM_AES_GCM, 0,
                                   &key, 16, &iv, Int32(iv.count),
                                   &tag, 16,
                                   &plaintext, Int32(plaintext.count),
                                   &ciphertext, &outLength)
        #expect(ok)
        #expect(Int(outLength) == expectedCiphertext.count)
        #expect(ciphertext == expectedCiphertext)
        #expect(tag == expectedTag)
    }

    // AES-128-GCM with a 128-bit IV, the size the control stream and input
    // stream use. Wycheproof aes_gcm_test.json tcId 75 and 76 (ivSize 128).
    // Round-trip alone can't prove this: it must match what OpenSSL-based
    // hosts compute for a non-96-bit IV.
    @Test func gcmSixteenByteIVKnownAnswer() {
        let vectors: [(key: String, iv: String, msg: String, ct: String, tag: String)] = [
            ("cfb4c26f126f6a0acb8e4e220f6c56cd", "1275115499ae722268515bf0c164b49c",
             "09dfd7f080275257cf97e76f966b1ad9",
             "a780bd01c80885156c88a973264c8ee5", "2adeffa682c8d8a81fada7d9fcdd2ee2"),
            ("0b11ef3a08c02970f74281c860691c75", "95c1dd8c0f1705ece68937901f7add7b",
             "f693d4edd825dbb0618d91113128880dbebb23e25d00ed1f077d870be9cc7536",
             "7e47e10fe3c6fbfa381770eaf5d48d1482e71e0c44dff1e30ca6f95d92052084", "d01444fa5d9c499629d174ff3927a1ac"),
        ]

        for vector in vectors {
            var key = hex(vector.key)
            var iv = hex(vector.iv)
            var message = hex(vector.msg)

            let ctx = PltCreateCryptoContext(0)
            defer { PltDestroyCryptoContext(ctx) }

            var ciphertext = [UInt8](repeating: 0, count: message.count)
            var tag = [UInt8](repeating: 0, count: 16)
            var outLength: Int32 = 0
            #expect(PltEncryptMessage(ctx, ALGORITHM_AES_GCM, 0,
                                      &key, 16, &iv, 16,
                                      &tag, 16,
                                      &message, Int32(message.count),
                                      &ciphertext, &outLength))
            #expect(ciphertext == hex(vector.ct))
            #expect(tag == hex(vector.tag))
        }
    }

    @Test func gcmRoundTripAndTagRejection() {
        var key = [UInt8](repeating: 0, count: 16)
        var iv = [UInt8](repeating: 0, count: 16) // control stream uses 16-byte IVs
        PltGenerateRandomData(&key, 16)
        PltGenerateRandomData(&iv, 16)
        var message = [UInt8]("serval control stream payload".utf8)

        let encryptCtx = PltCreateCryptoContext(0)
        let decryptCtx = PltCreateCryptoContext(0)
        defer {
            PltDestroyCryptoContext(encryptCtx)
            PltDestroyCryptoContext(decryptCtx)
        }

        var ciphertext = [UInt8](repeating: 0, count: message.count)
        var tag = [UInt8](repeating: 0, count: 16)
        var outLength: Int32 = 0
        #expect(PltEncryptMessage(encryptCtx, ALGORITHM_AES_GCM, 0,
                                  &key, 16, &iv, 16, &tag, 16,
                                  &message, Int32(message.count),
                                  &ciphertext, &outLength))

        var decrypted = [UInt8](repeating: 0, count: message.count)
        #expect(PltDecryptMessage(decryptCtx, ALGORITHM_AES_GCM, CIPHER_FLAG_NO_REPLAY_CHECK, 0, 0,
                                  &key, 16, &iv, 16, &tag, 16,
                                  &ciphertext, outLength,
                                  &decrypted, &outLength))
        #expect(decrypted == message)

        var corruptTag = tag
        corruptTag[0] ^= 0xFF
        #expect(!PltDecryptMessage(decryptCtx, ALGORITHM_AES_GCM, CIPHER_FLAG_NO_REPLAY_CHECK, 0, 0,
                                   &key, 16, &iv, 16, &corruptTag, 16,
                                   &ciphertext, outLength,
                                   &decrypted, &outLength))
    }

    // AES-128-CBC known-answer test: NIST SP 800-38A F.2.1, fed one block per
    // call with no IV reset. Verifies chaining state survives across calls the
    // way the pre-Gen7 input stream requires.
    @Test func cbcStreamingKnownAnswer() {
        var key = hex("2b7e151628aed2a6abf7158809cf4f3c")
        var iv = hex("000102030405060708090a0b0c0d0e0f")
        let plaintextBlocks = [
            "6bc1bee22e409f96e93d7e117393172a",
            "ae2d8a571e03ac9c9eb76fac45af8e51",
            "30c81c46a35ce411e5fbc1191a0a52ef",
            "f69f2445df4f9b17ad2b417be66c3710",
        ].map(hex)
        let expectedCiphertextBlocks = [
            "7649abac8119b246cee98e9b12e9197d",
            "5086cb9b507219ee95db113a917678b2",
            "73bed6b8e3c1743b7116e69e22229516",
            "3ff1caa1681fac09120eca307586e1a7",
        ].map(hex)

        let ctx = PltCreateCryptoContext(0)
        defer { PltDestroyCryptoContext(ctx) }

        for (plainBlock, expectedBlock) in zip(plaintextBlocks, expectedCiphertextBlocks) {
            var input = plainBlock
            var output = [UInt8](repeating: 0, count: 16)
            var outLength: Int32 = 0
            #expect(PltEncryptMessage(ctx, ALGORITHM_AES_CBC, 0,
                                      &key, 16, &iv, 16,
                                      nil, 0,
                                      &input, 16,
                                      &output, &outLength))
            #expect(outLength == 16)
            #expect(output == expectedBlock)
        }
    }

    // Audio-style decryption: per-packet CIPHER_FLAG_RESET_IV | CIPHER_FLAG_FINISH
    // on one long-lived context, PKCS#7 padding stripped by the finish.
    @Test func cbcPerPacketResetAndPadding() {
        var key = [UInt8](repeating: 0, count: 16)
        PltGenerateRandomData(&key, 16)

        let decryptCtx = PltCreateCryptoContext(0)
        defer { PltDestroyCryptoContext(decryptCtx) }

        for packetIndex in 0..<3 {
            var iv = [UInt8](repeating: 0, count: 16)
            PltGenerateRandomData(&iv, 16)
            let message = [UInt8]("audio packet #\(packetIndex), deliberately unaligned.".utf8)

            // Encrypt with a fresh context using in-place padding, as senders do.
            let paddedLength = (message.count / 16 + 1) * 16
            var padded = message + [UInt8](repeating: 0, count: paddedLength - message.count)
            var ciphertext = [UInt8](repeating: 0, count: paddedLength)
            var outLength: Int32 = 0

            let encryptCtx = PltCreateCryptoContext(0)
            #expect(PltEncryptMessage(encryptCtx, ALGORITHM_AES_CBC, CIPHER_FLAG_PAD_TO_BLOCK_SIZE,
                                      &key, 16, &iv, 16, nil, 0,
                                      &padded, Int32(message.count),
                                      &ciphertext, &outLength))
            PltDestroyCryptoContext(encryptCtx)
            #expect(Int(outLength) == paddedLength)

            var decrypted = [UInt8](repeating: 0, count: paddedLength)
            #expect(PltDecryptMessage(decryptCtx, ALGORITHM_AES_CBC, CIPHER_FLAG_RESET_IV | CIPHER_FLAG_FINISH, 0, 0,
                                      &key, 16, &iv, 16, nil, 0,
                                      &ciphertext, outLength,
                                      &decrypted, &outLength))
            #expect(Array(decrypted.prefix(Int(outLength))) == message)
        }
    }

    @Test func randomDataIsGenerated() {
        var buffer = [UInt8](repeating: 0, count: 64)
        #expect(PltGenerateRandomData(&buffer, 64))
        #expect(buffer.contains { $0 != 0 })
        #expect(PltGenerateRandomData(nil, 0))
        #expect(!PltGenerateRandomData(nil, 1))
    }

    // An aligned plaintext still gets a whole block of padding. Without one the
    // receiver strips real data, or refuses the packet.
    @Test func cbcInPlacePaddingOfAnAlignedBlock() {
        var key = [UInt8](repeating: 7, count: 16)
        var iv = [UInt8](repeating: 9, count: 16)
        let message = [UInt8](repeating: 0x41, count: 32)
        var padded = message + [UInt8](repeating: 0, count: 16)
        var ciphertext = [UInt8](repeating: 0, count: 48)
        var length: Int32 = 0

        let encryptCtx = PltCreateCryptoContext(0)
        let decryptCtx = PltCreateCryptoContext(0)
        defer {
            PltDestroyCryptoContext(encryptCtx)
            PltDestroyCryptoContext(decryptCtx)
        }
        #expect(PltEncryptMessage(encryptCtx, ALGORITHM_AES_CBC, CIPHER_FLAG_PAD_TO_BLOCK_SIZE,
                                  &key, 16, &iv, 16, nil, 0, &padded, 32, &ciphertext, &length))
        #expect(length == 48)
        #expect(padded.suffix(16).allSatisfy { $0 == 16 })

        var decrypted = [UInt8](repeating: 0, count: 64)
        #expect(PltDecryptMessage(decryptCtx, ALGORITHM_AES_CBC,
                                  CIPHER_FLAG_RESET_IV | CIPHER_FLAG_FINISH, 0, 0,
                                  &key, 16, &iv, 16, nil, 0, &ciphertext, length, &decrypted, &length))
        #expect(Array(decrypted.prefix(Int(length))) == message)
    }
}

/// The control stream gives every ENet channel its own replay window, and the
/// RTSP handshake has one. These go through the C header, so they also fail if
/// its parameters and MoonlightCrypto's stop matching.
@Suite struct ReplayWindowTests {
    /// Seals a four-byte message once and opens it under any sequence number:
    /// the number is only bookkeeping to the crypto layer.
    private final class Opener {
        private let context: PPLT_CRYPTO_CONTEXT?
        private var key = [UInt8](repeating: 1, count: 16)
        private var iv = [UInt8](repeating: 2, count: 12)
        private var tag = [UInt8](repeating: 0, count: 16)
        private var ciphertext = [UInt8](repeating: 0, count: 4)

        init(windows: UInt8) {
            context = PltCreateCryptoContext(windows)
            let encryptCtx = PltCreateCryptoContext(0)
            defer { PltDestroyCryptoContext(encryptCtx) }
            var message: [UInt8] = [1, 2, 3, 4]
            var length: Int32 = 0
            #expect(PltEncryptMessage(encryptCtx, ALGORITHM_AES_GCM, 0, &key, 16, &iv, 12, &tag, 16,
                                      &message, 4, &ciphertext, &length))
        }

        deinit { PltDestroyCryptoContext(context) }

        func open(_ sequence: UInt32, window: UInt8 = 0, flags: Int32 = 0, forged: Bool = false) -> Bool {
            var tag = tag
            if forged { tag[0] ^= 0xFF }
            var output = [UInt8](repeating: 0, count: 4)
            var length: Int32 = 0
            let opened = PltDecryptMessage(context, ALGORITHM_AES_GCM, flags, window, sequence,
                                           &key, 16, &iv, 12, &tag, 16, &ciphertext, 4, &output, &length)
            #expect(!opened || output == [1, 2, 3, 4])
            return opened
        }
    }

    @Test func eachNumberIsAcceptedOnce() {
        let opener = Opener(windows: 1)
        for sequence: UInt32 in [0, 1, 2, 5, 3, 70, 4, 69] {
            #expect(opener.open(sequence))
        }
        for sequence: UInt32 in [0, 1, 2, 3, 4, 5, 69, 70] {
            #expect(!opener.open(sequence))
        }
        #expect(opener.open(68))
    }

    @Test func numbersOlderThanTheWindowAreRefused() {
        let opener = Opener(windows: 1)
        #expect(opener.open(1000))
        #expect(!opener.open(1000 - 512))
        #expect(opener.open(1000 - 511))
        #expect(!opener.open(1000 - 511))
        // A jump past the whole window forgets what was in it.
        #expect(opener.open(5000))
        #expect(opener.open(4999))
        #expect(!opener.open(1000))
    }

    @Test func numbersWrapAround() {
        let opener = Opener(windows: 1)
        #expect(opener.open(.max - 1))
        #expect(opener.open(1))
        #expect(opener.open(.max))
        #expect(opener.open(0))
        #expect(!opener.open(.max - 1))
        #expect(!opener.open(.max))
    }

    @Test func windowsAreSeparate() {
        let opener = Opener(windows: 48)
        #expect(opener.open(9, window: 0))
        #expect(opener.open(9, window: 47))
        #expect(!opener.open(9, window: 47))
        #expect(!opener.open(10, window: 48))
    }

    @Test func aForgedMessageDoesNotUseUpItsNumber() {
        let opener = Opener(windows: 1)
        #expect(!opener.open(7, forged: true))
        #expect(opener.open(7))
        #expect(!opener.open(4000, forged: true))
        #expect(opener.open(8))
    }

    @Test func videoSkipsTheCheck() {
        let opener = Opener(windows: 0)
        #expect(opener.open(0, flags: CIPHER_FLAG_NO_REPLAY_CHECK))
        #expect(opener.open(0, flags: CIPHER_FLAG_NO_REPLAY_CHECK))
    }

    /// Against a plain set, so the bitmap's shifts are checked at every offset.
    @Test func matchesASetOfAcceptedNumbers() {
        let opener = Opener(windows: 1)
        var generator = SystemRandomNumberGenerator()
        var accepted = Set<UInt32>()
        var newest: UInt32 = 10_000
        #expect(opener.open(newest))
        accepted.insert(newest)
        for _ in 0..<4000 {
            let sequence = UInt32(Int(newest) + Int.random(in: -600...140, using: &generator))
            let expected = sequence > newest || (newest - sequence < 512 && !accepted.contains(sequence))
            #expect(opener.open(sequence) == expected)
            if expected { accepted.insert(sequence) }
            newest = max(newest, sequence)
        }
    }
}

@Suite struct CoreLinkageTests {
    @Test func stageNamesResolve() {
        #expect(!MoonlightCore.stageName().isEmpty)
        #expect(!MoonlightCore.stageName(STAGE_RTSP_HANDSHAKE).isEmpty)
    }
}
