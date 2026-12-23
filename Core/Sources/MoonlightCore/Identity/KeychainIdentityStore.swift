import Foundation
import Security

/// A Keychain operation that returned a failure status. Carries enough to
/// tell the user which call failed and why.
public struct KeychainIdentityError: Error, Sendable {
    /// The SecItem/SecKey call that failed, e.g. "SecItemAdd(key)".
    public let operation: String
    /// The `OSStatus` it returned, or `errSecParam` for CF-level failures.
    public let status: OSStatus
    /// The `CFError` a SecKey call filled in, when it had one. Without it,
    /// every key-encoding failure reads as a bare `errSecParam`, which says
    /// nothing about what was wrong with the key.
    public let underlying: (any Error)?

    init(operation: String, status: OSStatus, underlying: (any Error)? = nil) {
        self.operation = operation
        self.status = status
        self.underlying = underlying
    }
}

/// Identity storage in the Keychain, as a `kSecClassKey` +
/// `kSecClassCertificate` pair. Both must be Keychain-resident for the system
/// to vend the `SecIdentity` that URLSession client-certificate auth
/// requires; that constraint is the reason this store exists.
///
/// Every query sets `kSecUseDataProtectionKeychain`, which is not optional
/// here: the legacy file-based keychain refuses a sandboxed app that has no
/// `keychain-access-groups` entitlement, and `SecItemAdd` fails with
/// errSecMissingEntitlement (-34018) at first launch. The data-protection
/// keychain scopes items to the app's own identifier, which a signed sandboxed
/// app already has, so it needs no added entitlement.
///
/// Deliberately thin and unit-untested: CI has no interactive Keychain.
/// Everything above the SecItem calls lives in ``ClientIdentity`` and is
/// tested through ``FileIdentityStore``.
public struct KeychainIdentityStore: IdentityStore, TLSCredentialProviding {
    /// `kSecAttrLabel` on both items; what the user sees in Keychain Access.
    public let label: String
    /// `kSecAttrApplicationTag` on the key, scoping queries to this app.
    public let tag: Data

    public init(
        label: String = "Serval Client Identity",
        tag: String = "com.rootbloader.serval.client-identity"
    ) {
        self.label = label
        self.tag = Data(tag.utf8)
    }

    public func load() throws -> StoredIdentity? {
        var certificateItem: CFTypeRef?
        let certificateStatus = SecItemCopyMatching([
            kSecClass: kSecClassCertificate,
            kSecAttrLabel: label,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary, &certificateItem)
        if certificateStatus == errSecItemNotFound { return nil }
        guard certificateStatus == errSecSuccess, let certificateDER = certificateItem as? Data else {
            throw KeychainIdentityError(operation: "SecItemCopyMatching(certificate)", status: certificateStatus)
        }

        var keyItem: CFTypeRef?
        let keyStatus = SecItemCopyMatching([
            kSecClass: kSecClassKey,
            kSecAttrApplicationTag: tag,
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary, &keyItem)
        if keyStatus == errSecItemNotFound { return nil }
        guard keyStatus == errSecSuccess, let keyItem, CFGetTypeID(keyItem) == SecKeyGetTypeID() else {
            throw KeychainIdentityError(operation: "SecItemCopyMatching(key)", status: keyStatus)
        }
        // For RSA, SecKeyCopyExternalRepresentation yields PKCS#1 DER — the
        // same bytes save() was handed.
        var copyError: Unmanaged<CFError>?
        guard let privateKeyDER = SecKeyCopyExternalRepresentation((keyItem as! SecKey), &copyError) as Data? else {
            throw KeychainIdentityError(operation: "SecKeyCopyExternalRepresentation",
                                        status: errSecParam,
                                        underlying: copyError?.takeRetainedValue())
        }

        return StoredIdentity(certificateDER: certificateDER, privateKeyDER: privateKeyDER)
    }

    public func save(_ identity: StoredIdentity) throws {
        try deleteExisting()

        var createError: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(identity.privateKeyDER as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary, &createError) else {
            throw KeychainIdentityError(operation: "SecKeyCreateWithData",
                                        status: errSecParam,
                                        underlying: createError?.takeRetainedValue())
        }
        let keyStatus = SecItemAdd([
            kSecClass: kSecClassKey,
            kSecValueRef: key,
            kSecAttrLabel: label,
            kSecAttrApplicationTag: tag,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary, nil)
        guard keyStatus == errSecSuccess else {
            throw KeychainIdentityError(operation: "SecItemAdd(key)", status: keyStatus)
        }

        guard let certificate = SecCertificateCreateWithData(nil, identity.certificateDER as CFData) else {
            throw KeychainIdentityError(operation: "SecCertificateCreateWithData", status: errSecParam)
        }
        let certificateStatus = SecItemAdd([
            kSecClass: kSecClassCertificate,
            kSecValueRef: certificate,
            kSecAttrLabel: label,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary, nil)
        guard certificateStatus == errSecSuccess else {
            throw KeychainIdentityError(operation: "SecItemAdd(certificate)", status: certificateStatus)
        }
    }

    /// The `SecIdentity` pairing the stored certificate with its key, for
    /// URLSession client-certificate challenges. The Keychain assembles it
    /// once both halves are present.
    public func secIdentity() throws -> SecIdentity {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassIdentity,
            kSecAttrLabel: label,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecIdentityGetTypeID() else {
            throw KeychainIdentityError(operation: "SecItemCopyMatching(identity)", status: status)
        }
        return (item as! SecIdentity)
    }

    /// Same identity, under the name `NvHTTPClient` asks for.
    public func clientIdentity() throws -> SecIdentity {
        try secIdentity()
    }

    private func deleteExisting() throws {
        let keyStatus = SecItemDelete([
            kSecClass: kSecClassKey,
            kSecAttrApplicationTag: tag,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary)
        guard keyStatus == errSecSuccess || keyStatus == errSecItemNotFound else {
            throw KeychainIdentityError(operation: "SecItemDelete(key)", status: keyStatus)
        }
        let certificateStatus = SecItemDelete([
            kSecClass: kSecClassCertificate,
            kSecAttrLabel: label,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary)
        guard certificateStatus == errSecSuccess || certificateStatus == errSecItemNotFound else {
            throw KeychainIdentityError(operation: "SecItemDelete(certificate)", status: certificateStatus)
        }
    }
}
