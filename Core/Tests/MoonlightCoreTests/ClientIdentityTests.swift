import Foundation
import MoonlightCore
import Testing
import X509

/// Runs a test body against a FileIdentityStore in a fresh temporary
/// directory, removed afterwards. Tests never touch the real Keychain.
private func withFreshStore<T>(_ body: (FileIdentityStore) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("serval-identity-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(FileIdentityStore(directory: directory))
}

@Suite struct ClientIdentityTests {

    @Test func certificateParsesAndRoundTripsThroughPEM() throws {
        try withFreshStore { store in
            let identity = try ClientIdentity.loadOrCreate(store: store)

            // DER parses back through swift-certificates.
            let parsed = try Certificate(derEncoded: Array(identity.certificateDER))

            // DER -> PEM -> DER, byte-identical. Decode the PEM body by hand
            // so the comparison is on raw bytes, not Certificate equality.
            let pem = identity.certificatePEM
            #expect(pem.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
            #expect(pem.hasSuffix("\n-----END CERTIFICATE-----\n"))
            let body = pem
                .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
                .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
            let decoded = Data(base64Encoded: body, options: .ignoreUnknownCharacters)
            #expect(decoded == identity.certificateDER)

            // And the PEM is one swift-certificates itself accepts.
            #expect(try Certificate(pemEncoded: pem) == parsed)
        }
    }

    @Test func certificateFieldsMatchMoonlightExpectations() throws {
        try withFreshStore { store in
            let identity = try ClientIdentity.loadOrCreate(store: store)
            let certificate = try Certificate(derEncoded: Array(identity.certificateDER))

            let expectedName = try DistinguishedName {
                CommonName("NVIDIA GameStream Client")
            }
            #expect(certificate.subject == expectedName)
            #expect(certificate.issuer == expectedName)

            let twentyYears: TimeInterval = 20 * 365 * 24 * 60 * 60
            #expect(certificate.notValidAfter.timeIntervalSince(certificate.notValidBefore) == twentyYears)

            let serialBytes = certificate.serialNumber.bytes
            let leadingByte = try #require(serialBytes.first)
            #expect(leadingByte > 0)
            #expect(leadingByte < 0x80, "serial must encode as a positive DER INTEGER")

            #expect(certificate.signature.description.contains("RSA"))
        }
    }

    @Test func signVerifyRoundTripAndTamperRejection() throws {
        try withFreshStore { store in
            let identity = try ClientIdentity.loadOrCreate(store: store)
            let message = Data("serval pairing challenge".utf8)

            let signature = try identity.sign(message)
            #expect(signature.count == 256, "2048-bit RSA signatures are 256 bytes")
            #expect(identity.verify(signature: signature, for: message))

            var tampered = signature
            tampered[tampered.count / 2] ^= 0x01
            #expect(!identity.verify(signature: tampered, for: message))

            #expect(!identity.verify(signature: signature, for: message + Data([0x00])))
        }
    }

    @Test func loadOrCreateIsStableAcrossRelaunch() throws {
        try withFreshStore { store in
            let first = try ClientIdentity.loadOrCreate(store: store)
            let storedAfterFirst = try #require(try store.load())

            // Same store, second call: a simulated relaunch.
            let second = try ClientIdentity.loadOrCreate(store: store)
            let storedAfterSecond = try #require(try store.load())

            #expect(first.certificateDER == second.certificateDER)
            #expect(storedAfterFirst == storedAfterSecond)

            // Same key on both sides, not merely the same certificate.
            let message = Data("still the same key".utf8)
            #expect(second.verify(signature: try first.sign(message), for: message))
        }
    }

    @Test func freshStoreMintsDistinctSerial() throws {
        let firstSerial = try withFreshStore { store in
            try Certificate(derEncoded: Array(ClientIdentity.loadOrCreate(store: store).certificateDER)).serialNumber
        }
        let secondSerial = try withFreshStore { store in
            try Certificate(derEncoded: Array(ClientIdentity.loadOrCreate(store: store).certificateDER)).serialNumber
        }
        #expect(firstSerial != secondSerial)
    }
}
