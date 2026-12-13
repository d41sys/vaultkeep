import Dispatch
import Foundation
import LocalAuthentication
import Security
import VaultCore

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
    case notAvailable
    case notEnrolled
    case lockout
    case authenticationFailed
    /// The process lacks a keychain-access-groups / application-identifier entitlement, typical of unsigned builds.
    case missingEntitlement
    case keychain(OSStatus)
}

/// Keeps a vault's raw key in the data-protection Keychain, released only by the enrolled quick-unlock factor(s).
///
/// Items are `kSecClassGenericPassword` with service `service`, account = vault id, accessible
/// `WhenUnlockedThisDeviceOnly` (never synced, never in backups) and access control `.biometryCurrentSet`,
/// `.companion` (macOS 15+), or `[.biometryCurrentSet, .or, .companion]` (macOS 15+).
/// `accessGroup` must be a keychain access group shared by the app and its AutoFill extension, or nil for the
/// app's default group.
public struct BiometricKeyStore: Sendable {
    public var service: String
    public var accessGroup: String?

    public init(service: String = "app.vaultkeep.vault-key", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public static var biometryKind: BiometryKind {
        let context = LAContext()
        defer { context.invalidate() }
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
        let context = LAContext()
        defer { context.invalidate() }
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Whether a paired companion device (Apple Watch on macOS 15+) is ready for authentication, regardless of
    /// whether this build may store a key behind it. Always `false` on iOS.
    public static var isCompanionHardwareReady: Bool {
        #if os(macOS)
        let hasUsableWatch = LAEnvironment.currentUser.state.companions.contains {
            $0.type == .watch && $0.isUsable
        }
        guard hasUsableWatch else { return false }
        let context = LAContext()
        defer { context.invalidate() }
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithCompanion, error: nil)
        #else
        return false
        #endif
    }

    /// Whether companion unlock (Apple Watch on macOS 15+) can work in this process. Always `false` on iOS.
    public static var isCompanionAvailable: Bool {
        hasKeychainEntitlement && isCompanionHardwareReady
    }

    /// Snapshot of current device quick-unlock hardware and process keychain entitlement.
    public static var hardwareCapabilities: UnlockHardwareCapabilities {
        UnlockHardwareCapabilities(
            hasBiometry: isBiometryHardwareReady,
            hasCompanion: isCompanionHardwareReady,
            hasKeychainEntitlement: hasKeychainEntitlement
        )
    }

    /// The data-protection Keychain needs an application identifier from a provisioning profile. macOS builds
    /// without one (unsigned or ad-hoc signed, e.g. `swift build`) get `errSecMissingEntitlement` on every call.
    public static let hasKeychainEntitlement: Bool = {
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

    /// Throws `missingEntitlement`, `notAvailable`, `notEnrolled` or `lockout` when the requested quick-unlock
    /// mode cannot currently protect or release a key.
    public static func checkAvailability(for mode: QuickUnlockMode = .biometryOnly) throws(BiometricError) {
        guard hasKeychainEntitlement else { throw .missingEntitlement }
        guard let policy = policy(for: mode) else { throw .notAvailable }
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            throw error.map(Self.map) ?? .notAvailable
        }
    }

    /// Replaces any stored key for `vaultID` under `mode`. Never prompts.
    ///
    /// Validates entitlement, policy availability, and Keychain access control before deleting any existing key,
    /// so an error never wipes a working Keychain item.
    public func store(_ key: Data, for vaultID: UUID, mode: QuickUnlockMode = .biometryOnly) throws(BiometricError) {
        guard mode != .disabled else { throw .notAvailable }
        try Self.checkAvailability(for: mode)
        guard let flags = Self.accessControlFlags(for: mode) else { throw .notAvailable }
        var cfError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                          flags, &cfError) else {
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

    /// Shows the quick-unlock prompt with `reason` and returns the key. The blocking Keychain call runs on a
    /// global dispatch queue, never on the caller's thread or the cooperative pool.
    public func load(for vaultID: UUID, reason: String, mode: QuickUnlockMode? = nil) async throws(BiometricError) -> Data {
        if let mode {
            guard mode != .disabled, Self.policy(for: mode) != nil else { throw .notAvailable }
        }
        let result: Result<Data, BiometricError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                defer { context.invalidate() }
                context.localizedReason = reason
                context.touchIDAuthenticationAllowableReuseDuration = 0
                var query = baseQuery(vaultID)
                query[kSecReturnData] = true
                query[kSecMatchLimit] = kSecMatchLimitOne
                query[kSecUseAuthenticationContext] = context
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecSuccess, let data = item as? Data {
                    continuation.resume(returning: .success(data))
                } else if status == errSecSuccess {
                    continuation.resume(returning: .failure(Self.map(errSecDecode)))
                } else {
                    if status != errSecUserCanceled, status != errSecItemNotFound,
                       let mode, let policy = Self.policy(for: mode) {
                        let checkContext = LAContext()
                        defer { checkContext.invalidate() }
                        var laError: NSError?
                        if !checkContext.canEvaluatePolicy(policy, error: &laError), let laError {
                            continuation.resume(returning: .failure(Self.map(laError)))
                            return
                        }
                    }
                    continuation.resume(returning: .failure(Self.map(status)))
                }
            }
        }
        return try result.get()
    }

    /// Whether a key is stored for `vaultID`, without prompting. An invalidated item reads as absent.
    public func hasKey(for vaultID: UUID) -> Bool {
        let context = LAContext()
        defer { context.invalidate() }
        context.interactionNotAllowed = true
        var query = baseQuery(vaultID)
        query[kSecUseAuthenticationContext] = context
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Idempotent: succeeds when nothing is stored.
    public func delete(for vaultID: UUID) throws(BiometricError) {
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

    private static func policy(for mode: QuickUnlockMode) -> LAPolicy? {
        switch mode {
        case .disabled:
            return nil
        case .biometryOnly:
            return .deviceOwnerAuthenticationWithBiometrics
        case .companionOnly:
            #if os(macOS)
            return .deviceOwnerAuthenticationWithCompanion
            #else
            return nil
            #endif
        case .biometryOrCompanion:
            #if os(macOS)
            return .deviceOwnerAuthenticationWithBiometricsOrCompanion
            #else
            return nil
            #endif
        }
    }

    private static func accessControlFlags(for mode: QuickUnlockMode) -> SecAccessControlCreateFlags? {
        switch mode {
        case .disabled:
            return nil
        case .biometryOnly:
            return .biometryCurrentSet
        case .companionOnly:
            #if os(macOS)
            return .companion
            #else
            return nil
            #endif
        case .biometryOrCompanion:
            #if os(macOS)
            return [.biometryCurrentSet, .or, .companion]
            #else
            return nil
            #endif
        }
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
        let code = LAError.Code(rawValue: error.code)
        #if os(macOS)
        if code == .companionNotAvailable {
            return .notAvailable
        }
        #endif
        return switch code {
        case .userCancel, .appCancel, .systemCancel: .cancelled
        case .userFallback: .userFallback
        case .biometryNotEnrolled: .notEnrolled
        case .biometryLockout: .lockout
        case .authenticationFailed: .authenticationFailed
        default: .notAvailable
        }
    }
}
