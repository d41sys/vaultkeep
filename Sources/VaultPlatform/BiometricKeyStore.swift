#if canImport(Darwin)
import Darwin
#endif
import Dispatch
import Foundation
import LocalAuthentication
import Security
import Synchronization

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

protocol BiometricKeychainBackend: Sendable {
    func checkAvailability() throws(BiometricError)
    func add(_ attributes: [CFString: Any]) -> OSStatus
    func copyMatching(
        _ query: [CFString: Any],
        reason: String,
        registerCancel: @Sendable (@escaping @Sendable () -> Void) -> Bool
    ) -> (OSStatus, Any?)
    func delete(_ query: [CFString: Any]) -> OSStatus
    func hasMatching(_ query: [CFString: Any]) -> OSStatus
}

private final class ContextCancelBox: Sendable {
    private struct State: @unchecked Sendable {
        var context: LAContext?
    }

    private let state: Mutex<State>

    init(context: LAContext) {
        self.state = Mutex(State(context: context))
    }

    func invalidateOnce() {
        state.withLock { state in
            state.context?.invalidate()
            state.context = nil
        }
    }
}

private final class SingleFireCancelBox: Sendable {
    private struct State {
        var handler: (@Sendable () -> Void)?
        var cancelled = false
    }

    private let state = Mutex(State())

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func register(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let alreadyCancelled = state.withLock { state in
            if state.cancelled {
                return true
            }
            state.handler = handler
            return false
        }
        if alreadyCancelled {
            handler()
            return false
        }
        return true
    }

    func cancel() {
        let handler: (@Sendable () -> Void)? = state.withLock { state in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            let registered = state.handler
            state.handler = nil
            return registered
        }
        handler?()
    }

    func finish() {
        state.withLock { state in
            state.handler = nil
        }
    }
}

private struct SystemBiometricKeychainBackend: BiometricKeychainBackend {
    func checkAvailability() throws(BiometricError) {
        try BiometricKeyStore.checkAvailability()
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func copyMatching(
        _ query: [CFString: Any],
        reason: String,
        registerCancel: @Sendable (@escaping @Sendable () -> Void) -> Bool
    ) -> (OSStatus, Any?) {
        let context = LAContext()
        context.localizedReason = reason
        context.touchIDAuthenticationAllowableReuseDuration = 0
        let contextBox = ContextCancelBox(context: context)
        defer { contextBox.invalidateOnce() }

        guard registerCancel({ contextBox.invalidateOnce() }) else {
            return (errSecUserCanceled, nil)
        }

        var authQuery = query
        authQuery[kSecUseAuthenticationContext] = context
        var item: CFTypeRef?
        let status = SecItemCopyMatching(authQuery as CFDictionary, &item)
        return (status, item)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }

    func hasMatching(_ query: [CFString: Any]) -> OSStatus {
        let context = LAContext()
        defer { context.invalidate() }
        context.interactionNotAllowed = true
        var authQuery = query
        authQuery[kSecUseAuthenticationContext] = context
        authQuery[kSecMatchLimit] = kSecMatchLimitOne
        return SecItemCopyMatching(authQuery as CFDictionary, nil)
    }
}

/// Keeps a vault's raw key in the data-protection Keychain, released only by the currently enrolled biometrics.
///
/// Items are `kSecClassGenericPassword` with service `service`, account = vault id, accessible
/// `WhenUnlockedThisDeviceOnly` (never synced, never in backups) and access control `.biometryCurrentSet`.
/// `accessGroup` must be a keychain access group shared by the app and its AutoFill extension, or nil for the
/// app's default group.
public struct BiometricKeyStore: Sendable {
    public static let expectedKeyByteCount = 32

    public var service: String
    public var accessGroup: String?
    private let backend: any BiometricKeychainBackend

    public init(service: String = "app.vaultkeep.vault-key", accessGroup: String? = nil) {
        self.init(service: service, accessGroup: accessGroup, backend: SystemBiometricKeychainBackend())
    }

    internal init(
        service: String = "app.vaultkeep.vault-key",
        accessGroup: String? = nil,
        backend: any BiometricKeychainBackend
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.backend = backend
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

    /// Throws `missingEntitlement`, `notAvailable`, `notEnrolled` or `lockout` when biometrics cannot currently
    /// protect or release a key.
    public static func checkAvailability() throws(BiometricError) {
        guard hasKeychainEntitlement else { throw .missingEntitlement }
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            throw error.map(Self.map) ?? .notAvailable
        }
    }

    /// Replaces any stored key for `vaultID`. Never prompts.
    public func store(_ key: Data, for vaultID: UUID) throws(BiometricError) {
        try validateIdentifiers()
        guard key.count == Self.expectedKeyByteCount else {
            throw .keychain(errSecParam)
        }
        try backend.checkAvailability()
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
        var status = backend.add(attributes)
        if status == errSecDuplicateItem {
            try delete(for: vaultID)
            status = backend.add(attributes)
        }
        try Self.check(status)
    }

    /// Shows the biometric prompt with `reason` and returns the key. The blocking Keychain call runs on a
    /// global dispatch queue, never on the caller's thread or the cooperative pool.
    public func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data {
        try validateIdentifiers()
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReason = trimmed.isEmpty ? "Unlock VaultKeep" : trimmed
        if Task.isCancelled { throw .cancelled }

        let cancelBox = SingleFireCancelBox()
        let result: Result<Data, BiometricError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { cancelBox.finish() }
                    if cancelBox.isCancelled {
                        continuation.resume(returning: .failure(.cancelled))
                        return
                    }
                    var query = baseQuery(vaultID)
                    query[kSecReturnData] = true
                    query[kSecMatchLimit] = kSecMatchLimitOne
                    let (status, item) = backend.copyMatching(query, reason: effectiveReason) { cancelHandler in
                        cancelBox.register(cancelHandler)
                    }
                    if status == errSecSuccess {
                        if var data = item as? Data {
                            if data.count == Self.expectedKeyByteCount {
                                if cancelBox.isCancelled {
                                    Self.wipe(&data)
                                    continuation.resume(returning: .failure(.cancelled))
                                } else {
                                    continuation.resume(returning: .success(data))
                                }
                            } else {
                                Self.wipe(&data)
                                continuation.resume(returning: .failure(.keychain(errSecDecode)))
                            }
                        } else {
                            continuation.resume(returning: .failure(.keychain(errSecDecode)))
                        }
                    } else {
                        continuation.resume(returning: .failure(Self.map(status)))
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        return try result.get()
    }

    /// Whether a key is stored for `vaultID`, without prompting. An invalidated item reads as absent.
    public func hasKey(for vaultID: UUID) -> Bool {
        guard (try? validateIdentifiers()) != nil else { return false }
        var query = baseQuery(vaultID)
        query[kSecMatchLimit] = kSecMatchLimitOne
        let status = backend.hasMatching(query)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Idempotent: succeeds when nothing is stored.
    public func delete(for vaultID: UUID) throws(BiometricError) {
        try validateIdentifiers()
        let status = backend.delete(baseQuery(vaultID))
        guard status != errSecItemNotFound else { return }
        try Self.check(status)
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        !value.utf8.contains(0) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func validateIdentifiers() throws(BiometricError) {
        guard Self.isValidIdentifier(service) else {
            throw .keychain(errSecParam)
        }
        if let accessGroup, !Self.isValidIdentifier(accessGroup) {
            throw .keychain(errSecParam)
        }
    }

    private func baseQuery(_ vaultID: UUID) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
            kSecAttrService: service,
            kSecAttrAccount: vaultID.uuidString,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }

    private static func wipe(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress, !buf.isEmpty else { return }
            #if canImport(Darwin)
            _ = memset_s(base, buf.count, 0, buf.count)
            #else
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            #endif
        }
    }

    private static func check(_ status: OSStatus) throws(BiometricError) {
        guard status == errSecSuccess else { throw map(status) }
    }

    static func map(_ status: OSStatus) -> BiometricError {
        switch status {
        case errSecUserCanceled: .cancelled
        case errSecItemNotFound: .keyInvalidated
        case errSecAuthFailed: .authenticationFailed
        case errSecInteractionNotAllowed, errSecNotAvailable: .notAvailable
        case errSecMissingEntitlement: .missingEntitlement
        default: .keychain(status)
        }
    }

    static func map(_ error: NSError) -> BiometricError {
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
