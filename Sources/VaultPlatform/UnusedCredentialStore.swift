import Foundation
import VaultCore

/// Serializes Keychain read-modify-write access to `UnusedCredentialRegistry`, shared between the host app and
/// the AutoFill extension via `VaultKeepKeychainGroup`.
///
/// Keychain access is gated on `BiometricKeyStore.hasKeychainEntitlement` so unsigned/ad-hoc builds degrade
/// cleanly to an empty registry without failing AutoFill operations.
public actor UnusedCredentialStore {
    public static let defaultService = "app.vaultkeep.autofill.unused-credentials"
    public static let defaultAccount = "registry"

    public static let shared = UnusedCredentialStore()

    private let storage: KeychainValue<UnusedCredentialRegistry>
    private let hasEntitlement: Bool

    public init(
        service: String = UnusedCredentialStore.defaultService,
        account: String = UnusedCredentialStore.defaultAccount,
        accessGroup: String? = UnusedCredentialStore.defaultAccessGroup(),
        hasEntitlement: Bool = BiometricKeyStore.hasKeychainEntitlement
    ) {
        self.storage = KeychainValue(service: service, account: account, accessGroup: accessGroup)
        self.hasEntitlement = hasEntitlement
    }

    public static func defaultAccessGroup(bundle: Bundle = .main) -> String? {
        (bundle.object(forInfoDictionaryKey: "VaultKeepKeychainGroup") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Loads the stored registry, falling back to an empty registry on missing entitlement or Keychain error.
    public func load() -> UnusedCredentialRegistry {
        guard hasEntitlement else { return UnusedCredentialRegistry() }
        return (try? storage.load()) ?? UnusedCredentialRegistry()
    }

    /// Records `(domain, username)` as unused and persists the bounded registry.
    /// Returns `true` if persisted, `false` if unentitled, invalid input, or Keychain write failed.
    @discardableResult
    public func recordUnused(domain: String, username: String, at date: Date = Date()) -> Bool {
        guard hasEntitlement else { return false }
        guard UnusedCredentialKey(domain: domain, username: username) != nil else { return false }
        var registry = (try? storage.load()) ?? UnusedCredentialRegistry()
        guard registry.recordUnused(domain: domain, username: username, at: date) else { return false }
        do {
            try storage.save(registry)
            return true
        } catch {
            return false
        }
    }

    /// Loads the registry, prunes entries whose credentials have since updated their passwords, persists if
    /// changed, and returns the resulting registry for filtering AutoFill identities.
    public func pruneAutoRestored(for credentials: [Credential]) -> UnusedCredentialRegistry {
        guard hasEntitlement else { return UnusedCredentialRegistry() }
        var registry = (try? storage.load()) ?? UnusedCredentialRegistry()
        if registry.pruneAutoRestored(for: credentials) {
            try? storage.save(registry)
        }
        return registry
    }

    /// Clears the persisted registry (best-effort).
    public func clear() {
        guard hasEntitlement else { return }
        try? storage.delete()
    }
}
