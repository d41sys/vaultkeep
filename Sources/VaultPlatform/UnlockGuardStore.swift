import Foundation
import Security
import VaultCore

/// Persists `UnlockGuardRecord` (`UnlockAttemptState` + `WipeThreshold`) strictly in the data-protection
/// Keychain, scoped per vault ID. Never falls back to `UserDefaults`.
public struct UnlockGuardStore: Sendable {
    public var service: String
    public var accessGroup: String?

    public init(service: String = "app.vaultkeep.unlock-guard", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    /// True only when this build can persist tamper-resistant state in the data-protection Keychain.
    /// False on unsigned development builds without a Keychain entitlement, cleanly disabling local wipe-on-failure.
    public static var isSupported: Bool {
        BiometricKeyStore.hasKeychainEntitlement
    }

    /// Loads the stored guard record for `vaultID`, returning the default record if none exists or
    /// if Keychain persistence is unavailable in this build.
    public func load(for vaultID: UUID) throws(KeychainValue<UnlockGuardRecord>.Failure) -> UnlockGuardRecord {
        guard Self.isSupported else { return UnlockGuardRecord() }
        return try keychainItem(for: vaultID).load() ?? UnlockGuardRecord()
    }

    /// Saves `record` (`state` + `wipeThreshold`) to the Keychain for `vaultID`.
    public func save(_ record: UnlockGuardRecord, for vaultID: UUID) throws(KeychainValue<UnlockGuardRecord>.Failure) {
        guard Self.isSupported else { throw .keychain(errSecMissingEntitlement) }
        try keychainItem(for: vaultID).save(record)
    }

    /// Removes the guard record for `vaultID`. Idempotent.
    public func delete(for vaultID: UUID) throws(KeychainValue<UnlockGuardRecord>.Failure) {
        guard Self.isSupported else { return }
        try keychainItem(for: vaultID).delete()
    }

    /// Erases only the local vault copy and its local Keychain/AutoFill artifacts on this device.
    /// Never generates or broadcasts sync tombstones to paired devices.
    @MainActor
    public static func wipeLocalVault(session: VaultSession, guardStore: UnlockGuardStore) async {
        // 1. Capture vaultID before locking or deleting vault files.
        let vaultID = session.vault?.vaultID ?? (try? UnlockedVault.vaultID(in: session.store.load()))

        // 2. Lock first so no in-memory vault or sync session remains active.
        session.lock()

        // 3. Remove biometric key BEFORE deleting vaultURL, because disableBiometrics() reads
        //    storedVaultID() from vault.vaultkeep while locked.
        try? session.disableBiometrics()

        // 4. Remove local vault file, backups directory, and lock file if present.
        let fm = FileManager.default
        let targets = [
            session.store.vaultURL,
            session.store.backupsURL,
            session.store.directory.appending(path: "vault.lock"),
        ]
        for url in targets where fm.fileExists(atPath: url.path(percentEncoded: false)) {
            try? fm.removeItem(at: url)
        }

        // 5. Delete the Keychain UnlockGuardRecord for this vault.
        if let vaultID {
            try? guardStore.delete(for: vaultID)
        }

        // 6. Clear local system AutoFill identities.
        try? await AutoFillIdentities.removeAll()

        // 7. Reload session state (.locked -> .noVault) and clear biometric flag without syncing tombstones.
        try? session.reloadFromDisk()
    }

    private func keychainItem(for vaultID: UUID) -> KeychainValue<UnlockGuardRecord> {
        KeychainValue(service: service, account: vaultID.uuidString, accessGroup: accessGroup)
    }
}
