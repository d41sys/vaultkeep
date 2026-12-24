import Foundation
import VaultCore

/// Recovery: opening a backup when there is no vault in memory, and replacing the vault file with it.
extension VaultSession {
    /// A backup opened with no vault open. Nothing in it can change.
    public struct OpenedBackup {
        /// When the backup was made.
        public let date: Date
        /// When the vault file was last written; nil if there is none.
        public let currentFileDate: Date?
        public let logins: [Credential]
        let vault: UnlockedVault
    }

    /// Opens `backup` with its master password, or with nil the newest backup that opens with it, for
    /// `openedBackup`. Key derivation runs off the main actor. Throws `SessionError.locked` if `lock()` was called
    /// meanwhile.
    public func openBackupToRecover(_ backup: VaultStore.Backup?, password: String) async throws {
        guard vault == nil else { throw SessionError.vaultExists }
        let lockCountAtStart = lockCount
        let backups = try backup.map { [$0] } ?? store.datedBackups()
        let (found, opened) = try await Self.openFirst(of: backups, password: password)
        guard lockCount == lockCountAtStart, vault == nil else { throw SessionError.locked }
        let written = try? store.vaultURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        openedBackup = OpenedBackup(date: found.date, currentFileDate: written, logins: opened.credentials,
                                    vault: opened)
        noteActivity()
        scheduleAutoLock()
    }

    public func closeBackup() {
        openedBackup = nil
    }

    /// Replaces the vault file with `openedBackup`, once the user confirmed it, and unlocks it. The current file is
    /// kept; if it cannot be, this throws and nothing changes.
    public func replaceVaultWithOpenedBackup() throws {
        guard let openedBackup, vault == nil else { throw SessionError.locked }
        noteActivity()
        let isDamaged = if case .recovery(.damaged) = state { true } else { false }
        try store.replaceVault(with: openedBackup.vault, currentIsDamaged: isDamaged) { willReplaceVaultFile?() }
        _ = finishUnlock(openedBackup.vault, lockCountAtStart: lockCount)
        publishAutoFill(openedBackup.vault)
    }

    private nonisolated static func openFirst(
        of backups: [VaultStore.Backup], password: String
    ) async throws -> sending (VaultStore.Backup, UnlockedVault) {
        try UnlockedVault.openFirst(of: backups, password: password)
    }
}
