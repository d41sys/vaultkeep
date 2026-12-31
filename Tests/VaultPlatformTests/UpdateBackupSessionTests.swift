import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// The backup made before a version of VaultKeep first changes the vault, as the app meets it.
@MainActor
@Suite struct UpdateBackupSessionTests {
    let folder = TemporaryVaultFolder()

    private func unlockedSessionOfANewVersion() async throws -> VaultSession {
        try folder.saveExampleVault()
        folder.store.version = "9.0"
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    @Test func aBackupThatFailsIsReportedAsAFailedSave() async throws {
        let session = try await unlockedSessionOfANewVersion()
        let file = try folder.store.load()
        try Data().write(to: folder.store.backupsURL)

        try session.add(CredentialDraft(title: "New"))

        #expect(session.failedSave != nil)
        #expect(try folder.store.load() == file)

        try FileManager.default.removeItem(at: folder.store.backupsURL)
        try session.ensureSaved()
        #expect(session.failedSave == nil)
        #expect(try folder.store.datedBackups().map(\.beforeVersion) == ["9.0"])
    }

    @Test func changingTheMasterPasswordOffersToDeleteTheseBackupsToo() async throws {
        let session = try await unlockedSessionOfANewVersion()

        try await session.changeMasterPassword(from: TemporaryVaultFolder.password, to: "battery staple",
                                               kdf: TemporaryVaultFolder.kdf)

        let vault = try #require(session.vault)
        #expect(try folder.store.datedBackups().map(\.beforeVersion) == ["9.0"])
        #expect(try folder.store.copiesUnderOtherPasswords(than: vault).backups.count == 1)

        try await session.deleteOldBackups(password: "battery staple")

        #expect(try folder.store.datedBackups().map(\.beforeVersion) == [nil])
    }
}
