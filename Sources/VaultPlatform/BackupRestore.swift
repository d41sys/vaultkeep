import Foundation
import VaultCore

/// Bringing logins back from a backup. A backup is opened as a vault of its own, only to read from.
extension VaultSession {
    /// Opens a backup of the open vault, without a password. Returns nil for a backup of a different vault, which
    /// needs `openBackup(_:password:)`.
    public func openBackup(_ backup: VaultStore.Backup) throws -> UnlockedVault? {
        guard let vault else { throw SessionError.locked }
        noteActivity()
        return try vault.openCopy(Data(contentsOf: backup.url))
    }

    /// Opens a backup with the master password it was made with. Key derivation runs off the main actor. Throws
    /// `SessionError.locked` if `lock()` was called meanwhile.
    public func openBackup(_ backup: VaultStore.Backup, password: String) async throws -> UnlockedVault {
        let lockCountAtStart = lockCount
        noteActivity()
        let data = try Data(contentsOf: backup.url)
        let opened = try await Self.open(data, password: password)
        guard lockCount == lockCountAtStart, vault != nil else { throw SessionError.locked }
        return opened
    }

    /// Adds logins from an opened backup as new logins, in one save. If saving fails, this throws and they stay in
    /// the open vault, like any unsaved change.
    public func copyIntoVault(_ logins: [Credential]) throws {
        guard let vault else { throw SessionError.locked }
        noteActivity()
        for login in logins { vault.add(copying: login) }
        try save()
    }
}
