import Dispatch
import Foundation
import LocalAuthentication
import LocalTransport
import Security

public enum BiometryKind: Sendable, Equatable {
    case none, touchID, faceID, opticID
}

public enum BiometricError: Error, Equatable {
    /// The user, the app or the system cancelled the prompt.
    case cancelled
    /// The user chose the password fallback button.
    case userFallback
    /// No key stored for this vault, or the biometric enrollment changed (`.biometryCurrentSet` invalidates the
    /// item when a finger or face is added or removed). Unlock with the password and enable biometrics again.
    case keyInvalidated
    /// The stored key does not open the vault file. The master password shows what is wrong with it.
    case keyDoesNotFit
    case notAvailable
    case notEnrolled
    case lockout
    case authenticationFailed
    /// The process lacks a keychain-access-groups / application-identifier entitlement, typical of unsigned builds.
    case missingEntitlement
    case keychain(OSStatus)
}

/// Where a session keeps a vault's raw key for biometric unlock. The app uses `BiometricKeyStore`; tests pass their
/// own, because the Keychain refuses unsigned processes and a prompt needs a person.
public protocol BiometricKeyStoring: Sendable {
    func store(_ key: Data, for vaultID: UUID) throws(BiometricError)
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data
    func hasKey(for vaultID: UUID) -> Bool
    func delete(for vaultID: UUID) throws(BiometricError)
}

/// Keeps a vault's raw key in the data-protection Keychain, released only by the currently enrolled biometrics.
///
/// Items are `kSecClassGenericPassword` with service `service`, account = vault id, accessible
/// `WhenUnlockedThisDeviceOnly` (never synced, never in backups) and access control `.biometryCurrentSet`.
/// `accessGroup` must be a keychain access group shared by the app and its AutoFill extension, or nil for the
/// app's default group.
public struct BiometricKeyStore: BiometricKeyStoring {
    public var service: String
    public var accessGroup: String?

    public init(service: String = "app.vaultkeep.vault-key", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public static var biometryKind: BiometryKind {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .touchID: .touchID
        case .faceID: .faceID
        case .opticID: .opticID
        default: .none
        }
    }

    /// Whether biometric unlock can work in this process: the hardware is ready and the build may use the
    /// data-protection Keychain. False in unsigned development builds even on a Mac with Touch ID.
    public static var isBiometryAvailable: Bool {
        hasKeychainEntitlement && isBiometryHardwareReady
    }

    /// Whether the device has enrolled biometrics, regardless of whether this build may store a key behind them.
    public static var isBiometryHardwareReady: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// The data-protection Keychain needs an application identifier from a provisioning profile. macOS builds
    /// without one (unsigned or ad-hoc signed, e.g. `swift build`) get `errSecMissingEntitlement` on every call.
    /// A trial run goes without the Keychain, however it is signed: every call here and in `KeychainValue` asks this
    /// first.
    public static let hasKeychainEntitlement: Bool = {
        if TrialDirectory.url() != nil { return false }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        for name in ["com.apple.application-identifier", "keychain-access-groups"] {
            if SecTaskCopyValueForEntitlement(task, name as CFString, nil) != nil { return true }
        }
        return false
        #else
        return true
        #endif
    }()

    /// Throws `missingEntitlement`, `notAvailable`, `notEnrolled` or `lockout` when biometrics cannot currently
    /// protect or release a key.
    public static func checkAvailability() throws(BiometricError) {
        guard hasKeychainEntitlement else { throw .missingEntitlement }
        var error: NSError?
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            throw error.map(Self.map) ?? .notAvailable
        }
    }

    /// Replaces any stored key for `vaultID`. Never prompts.
    public func store(_ key: Data, for vaultID: UUID) throws(BiometricError) {
        try Self.checkAvailability()
        var cfError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                          .biometryCurrentSet, &cfError) else {
            cfError?.release()
            throw .notAvailable
        }
        try delete(for: vaultID)
        var attributes = baseQuery(vaultID)
        attributes[kSecValueData] = key
        attributes[kSecAttrAccessControl] = access
        attributes[kSecAttrLabel] = "VaultKeep vault key"
        try Self.check(SecItemAdd(attributes as CFDictionary, nil))
    }

    /// Shows the biometric prompt with `reason` and returns the key. The blocking Keychain call runs on a
    /// global dispatch queue, never on the caller's thread or the cooperative pool.
    public func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data {
        guard Self.hasKeychainEntitlement else { throw .missingEntitlement }
        let result: Result<Data, BiometricError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                context.localizedReason = reason
                var query = baseQuery(vaultID)
                query[kSecReturnData] = true
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecUseAuthenticationContext] = context
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecSuccess, let data = item as? Data {
                    continuation.resume(returning: .success(data))
                } else {
                    continuation.resume(returning: .failure(Self.map(status == errSecSuccess ? errSecDecode : status)))
                }
            }
        }
        return try result.get()
    }

    /// Whether a key is stored for `vaultID`, without prompting. An invalidated item reads as absent.
    public func hasKey(for vaultID: UUID) -> Bool {
        guard Self.hasKeychainEntitlement else { return false }
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = baseQuery(vaultID)
        query[kSecUseAuthenticationContext] = context
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Idempotent: succeeds when nothing is stored.
    public func delete(for vaultID: UUID) throws(BiometricError) {
        guard Self.hasKeychainEntitlement else { return }
        let status = SecItemDelete(baseQuery(vaultID) as CFDictionary)
        guard status != errSecItemNotFound else { return }
        try Self.check(status)
    }

    private func baseQuery(_ vaultID: UUID) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrAccount: vaultID.uuidString,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }

    private static func check(_ status: OSStatus) throws(BiometricError) {
        guard status == errSecSuccess else { throw map(status) }
    }

    private static func map(_ status: OSStatus) -> BiometricError {
        switch status {
        case errSecUserCanceled: .cancelled
        case errSecItemNotFound: .keyInvalidated
        case errSecAuthFailed: .authenticationFailed
        case errSecInteractionNotAllowed, errSecNotAvailable: .notAvailable
        case errSecMissingEntitlement: .missingEntitlement
        default: .keychain(status)
        }
    }

    private static func map(_ error: NSError) -> BiometricError {
        guard error.domain == LAError.errorDomain else { return .notAvailable }
        return switch LAError.Code(rawValue: error.code) {
        case .userCancel, .appCancel, .systemCancel: .cancelled
        case .userFallback: .userFallback
        case .biometryNotEnrolled: .notEnrolled
        case .biometryLockout: .lockout
        case .authenticationFailed: .authenticationFailed
        default: .notAvailable
        }
    }
}
