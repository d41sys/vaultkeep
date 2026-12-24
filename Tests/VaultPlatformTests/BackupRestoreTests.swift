import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

@MainActor
@Suite struct BackupRestoreTests {
    let folder = TemporaryVaultFolder()

    /// An open vault whose login "Example" was deleted after a backup of it was made.
    private func sessionThatLostALogin() async throws -> (VaultSession, VaultStore.Backup) {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let vault = try #require(session.vault)
        let backup = try #require(try folder.store.makeBackup(of: vault))
        try session.delete(try #require(session.vault?.credentials.first).id)
        return (session, backup)
    }

    private func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password).credentials.map(\.title.value)
    }

    /// A backup of some other vault, with the password "other".
    private func otherVaultsBackup() throws -> VaultStore.Backup {
        let other = VaultStore(directory: folder.store.directory.appending(path: "other", directoryHint: .isDirectory))
        let vault = try UnlockedVault.create(password: "other", kdf: TemporaryVaultFolder.kdf)
        vault.add(CredentialDraft(title: "Theirs", username: "dan", password: "secret"))
        try other.save(vault)
        return try #require(try other.makeBackup(of: vault))
    }

    @Test func aDeletedLoginComesBackFromABackup() async throws {
        let (session, backup) = try await sessionThatLostALogin()
        #expect(try titlesOnDisk() == [])

        let opened = try #require(try session.openBackup(backup))
        try session.copyIntoVault(opened.credentials)

        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
        #expect(session.vault?.credentials.first?.password.value == "secret")
        #expect(try titlesOnDisk() == ["Example"])
    }

    @Test func anotherVaultsBackupOpensWithItsPassword() async throws {
        let (session, _) = try await sessionThatLostALogin()
        let theirs = try otherVaultsBackup()
        #expect(try session.openBackup(theirs) == nil)

        let opened = try await session.openBackup(theirs, password: "other")
        try session.copyIntoVault(opened.credentials)

        #expect(try titlesOnDisk() == ["Theirs"])
    }

    @Test func aBackupThatDoesNotOpenChangesNothing() async throws {
        let (session, _) = try await sessionThatLostALogin()
        let theirs = try otherVaultsBackup()
        let file = try folder.store.load()
        let revision = session.revision

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            _ = try await session.openBackup(theirs, password: "wrong")
        }
        try Data("junk".utf8).write(to: theirs.url)
        #expect(throws: VaultError.damaged) { _ = try session.openBackup(theirs) }

        #expect(try folder.store.load() == file)
        #expect(session.revision == revision)
        #expect(session.vault?.credentials.isEmpty == true)
    }

    @Test func aLockWhileABackupIsOpeningWins() async throws {
        let (session, _) = try await sessionThatLostALogin()
        let theirs = try otherVaultsBackup()

        let result = await interrupt({ _ = try await session.openBackup(theirs, password: "other") },
                                     with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
    }

    @Test func nothingIsCopiedIntoALockedVault() async throws {
        let (session, backup) = try await sessionThatLostALogin()
        let logins = try #require(try session.openBackup(backup)).credentials
        session.lock()

        #expect(throws: VaultSession.SessionError.locked) { _ = try session.openBackup(backup) }
        #expect(throws: VaultSession.SessionError.locked) { try session.copyIntoVault(logins) }
        #expect(try titlesOnDisk() == [])
    }

    @Test func aCopyThatCannotBeSavedIsReportedAndKept() async throws {
        let (session, backup) = try await sessionThatLostALogin()
        let logins = try #require(try session.openBackup(backup)).credentials
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.copyIntoVault(logins) }

        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
        #expect(session.failedSave != nil)
    }
}
