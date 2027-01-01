import Foundation
import VaultCore

/// Changing the master password, and deleting the backups that still open with an earlier one.
extension VaultSession {
    /// Changes the master password and saves. The vault key, and with it biometric unlock, stays. If this throws, the
    /// old password stays in place: `VaultError.wrongPasswordOrCorrupted` if `current` is wrong,
    /// `VaultError.passwordChanged` if it was changed elsewhere meanwhile, and `SessionError.locked` if `lock()` was
    /// called meanwhile. Key derivation runs off the main actor.
    public func changeMasterPassword(from current: String, to new: String, kdf: KDFParams = .standard()) async throws {
        noteActivity()
        let lockCountAtStart = lockCount
        // Another process may have set the current password.
        try reloadFromDisk()
        guard let vault else { throw SessionError.locked }
        let change = try await Self.passwordChange(of: vault.identity, from: current, to: new, kdf: kdf)
        guard lockCount == lockCountAtStart else { throw SessionError.locked }
        try save(changing: change)
        noteActivity()
    }

    /// Throws `VaultError.wrongPasswordOrCorrupted` if `password` is not the master password, and `SessionError.locked` if
    /// the vault was locked meanwhile.
    public func checkMasterPassword(_ password: String) async throws {
        noteActivity()
        guard let vault else { throw SessionError.locked }
        let lockCountAtStart = lockCount
        try await Self.check(password, of: vault.identity)
        guard lockCount == lockCountAtStart else { throw SessionError.locked }
        noteActivity()
    }

    /// Makes a backup, and once it has proven to open with `password`, the master password, deletes the backups of
    /// this vault that do not hold the current wrapping of the key. If this throws before that, no backup was deleted.
    /// Returns how many were deleted.
    @discardableResult
    public func deleteOldBackups(password: String) async throws -> Int {
        noteActivity()
        let lockCountAtStart = lockCount
        // The new backup has to hold what the open vault holds.
        try ensureSaved()
        guard let vault else { throw SessionError.locked }
        guard let backup = try store.makeBackup(of: vault, pruning: false) else { throw CocoaError(.fileNoSuchFile) }
        do {
            try await Self.prove(backup, opensWith: password)
        } catch {
            // Only a copy of the vault file, and one too many for the next pruning.
            try? FileManager.default.removeItem(at: backup.url)
            throw error
        }
        guard lockCount == lockCountAtStart else { throw SessionError.locked }
        let deleted = try store.deleteBackups(of: vault, provenBy: backup)
        noteActivity()
        return deleted
    }

    private nonisolated static func passwordChange(of identity: VaultIdentity, from current: String, to new: String,
                                                   kdf: KDFParams) async throws -> PasswordChange {
        try UnlockedVault.passwordChange(of: identity, from: current, to: new, kdf: kdf)
    }

    private nonisolated static func check(_ password: String, of identity: VaultIdentity) async throws {
        try identity.check(password: password)
    }

    private nonisolated static func prove(_ backup: VaultStore.Backup, opensWith password: String) async throws {
        _ = try UnlockedVault.open(Data(contentsOf: backup.url), password: password)
    }
}
