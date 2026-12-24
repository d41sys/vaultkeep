import Foundation
import VaultCore

/// Recovery: opening a backup when there is no vault in memory, and replacing the vault file with it.
extension VaultSession {
    /// A backup opened with no vault open. Nothing in it can change.
    public struct OpenedBackup {
        /// When the backup was made.
        public let date: Date
        /// When the vault file was last written; nil if there is none.
        public private(set) var currentFileDate: Date?
        /// Of the vault file the user was told that date of.
        private(set) var currentFileDigest: Data?
        public let logins: [Credential]
        let vault: UnlockedVault

        init(date: Date, vault: UnlockedVault, store: VaultStore) {
            self.date = date
            self.vault = vault
            logins = vault.credentials
            lookAtCurrentFile(in: store)
        }

        mutating func lookAtCurrentFile(in store: VaultStore) {
            // In this order, a file written in between counts as changed.
            currentFileDigest = (try? store.load()).map(VaultSession.digest)
            currentFileDate = try? store.vaultURL.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
        }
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
        openedBackup = OpenedBackup(date: found.date, vault: opened, store: store)
        noteActivity()
        scheduleAutoLock()
    }

    public func closeBackup() {
        openedBackup = nil
    }

    /// Replaces the vault file with `openedBackup`, once the user confirmed it, and unlocks it. The current file is
    /// kept; if it cannot be, this throws and nothing changes. Throws `SessionError.fileChanged` if the file is not the
    /// one the user was shown the date of; `openedBackup` then has the date to confirm.
    public func replaceVaultWithOpenedBackup() throws {
        guard let openedBackup, vault == nil else { throw SessionError.locked }
        noteActivity()
        let isDamaged = if case .recovery(.damaged) = state { true } else { false }
        do {
            try store.replaceVault(with: openedBackup.vault, currentIsDamaged: isDamaged,
                                   beforeWriting: { willReplaceVaultFile?() }, checkCurrent: { current in
                guard current.map(Self.digest) == openedBackup.currentFileDigest else { throw SessionError.fileChanged }
            })
        } catch SessionError.fileChanged {
            // The file may be a good one again, which closes the backup, or damaged only now.
            try? reloadFromDisk()
            self.openedBackup?.lookAtCurrentFile(in: store)
            throw SessionError.fileChanged
        }
        _ = finishUnlock(openedBackup.vault, lockCountAtStart: lockCount)
        publishAutoFill(openedBackup.vault)
    }

    private nonisolated static func openFirst(
        of backups: [VaultStore.Backup], password: String
    ) async throws -> sending (VaultStore.Backup, UnlockedVault) {
        try UnlockedVault.openFirst(of: backups, password: password)
    }
}
