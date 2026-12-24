import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

@MainActor
@Suite struct PasswordChangeTests {
    let folder = TemporaryVaultFolder()
    private static let new = "battery staple"

    private func unlockedSession() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    private func change(_ session: VaultSession, from current: String = TemporaryVaultFolder.password) async throws {
        try await session.changeMasterPassword(from: current, to: Self.new, kdf: TemporaryVaultFolder.kdf)
    }

    private func opens(_ url: URL, with password: String) throws -> Bool {
        (try? UnlockedVault.open(Data(contentsOf: url), password: password)) != nil
    }

    private func expectPassword(_ password: String, not other: String,
                                sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try opens(folder.store.vaultURL, with: password), sourceLocation: sourceLocation)
        #expect(try !opens(folder.store.vaultURL, with: other), sourceLocation: sourceLocation)
    }

    // MARK: Changing

    @Test func theNewPasswordOpensTheVaultAndTheOldOneDoesNot() async throws {
        let session = try await unlockedSession()

        try await change(session)

        try expectPassword(Self.new, not: TemporaryVaultFolder.password)
        session.lock()
        try await session.unlock(password: Self.new)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }

    @Test func aWrongCurrentPasswordChangesNothing() async throws {
        let session = try await unlockedSession()
        let file = try folder.store.load()

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) { try await change(session, from: "wrong") }

        #expect(try folder.store.load() == file)
        try session.save()
        try expectPassword(TemporaryVaultFolder.password, not: Self.new)
    }

    @Test func ifSavingFailsTheOldPasswordStaysAlsoForLaterSaves() async throws {
        let session = try await unlockedSession()
        // With a recent backup the save makes none, and fails only at the vault file.
        let vault = try #require(session.vault)
        _ = try folder.store.makeBackup(of: vault)
        try folder.setWritable(false)

        await #expect(throws: (any Error).self) { try await change(session) }
        #expect(session.failedSave == nil)

        try folder.setWritable(true)
        try session.add(CredentialDraft(title: "Later", username: "bob", password: "secret"))
        try expectPassword(TemporaryVaultFolder.password, not: Self.new)
    }

    @Test func aLockDuringTheChangeWins() async throws {
        let session = try await unlockedSession()

        let result = await interrupt({ try await change(session) }, with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        try expectPassword(TemporaryVaultFolder.password, not: Self.new)
    }

    /// E.g. a second copy of the app: the password it set is the current one.
    @Test func aPasswordSetByAnotherProcessIsTheCurrentOne() async throws {
        let session = try await unlockedSession()
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        try other.changePassword(to: "elsewhere", kdf: TemporaryVaultFolder.kdf)
        try folder.store.save(other)

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) { try await change(session) }
        try expectPassword("elsewhere", not: TemporaryVaultFolder.password)

        try await change(session, from: "elsewhere")
        try expectPassword(Self.new, not: "elsewhere")
    }

    @Test func aPasswordSetElsewhereWhileThisOneIsBeingSetStays() async throws {
        let session = try await unlockedSession()
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        try other.changePassword(to: "elsewhere", kdf: TemporaryVaultFolder.kdf)

        let result = await interrupt({ try await change(session) },
                                     with: { _ = try? folder.store.save(other) })

        #expect(throws: VaultError.passwordChanged) { try result.get() }
        try expectPassword("elsewhere", not: Self.new)
    }

    // MARK: Old backups

    private func oldCopies(_ session: VaultSession) throws -> (backups: [URL], kept: [URL]) {
        let vault = try #require(session.vault)
        return try folder.store.copiesUnderOtherPasswords(than: vault)
    }

    /// A changed password, with a backup from before the change.
    private func sessionWithAnOldBackup() async throws -> (VaultSession, VaultStore.Backup) {
        let session = try await unlockedSession()
        let vault = try #require(session.vault)
        let backup = try #require(try folder.store.makeBackup(of: vault))
        try await change(session)
        return (session, backup)
    }

    @Test func deletingOldBackupsLeavesOneThatOpensWithTheNewPassword() async throws {
        let (session, _) = try await sessionWithAnOldBackup()
        #expect(try oldCopies(session).backups.count >= 1)

        try await session.deleteOldBackups(password: Self.new)

        let backups = try folder.store.backups()
        #expect(backups.count == 1)
        #expect(try backups.allSatisfy { try opens($0, with: Self.new) })
        #expect(try oldCopies(session).backups == [])
    }

    @Test func otherVaultsBackupsAndKeptFilesStay() async throws {
        let (session, backup) = try await sessionWithAnOldBackup()
        let other = try UnlockedVault.create(password: "other", kdf: TemporaryVaultFolder.kdf)
        let theirs = folder.store.backupsURL.appending(path: "vault-20000101T000000.000Z.vaultkeep")
        try other.serialized().write(to: theirs)
        // A file VaultKeep set aside when it was replaced with a backup.
        let kept = folder.store.directory.appending(path: "Kept/replaced-20000101T000000.000Z.vaultkeep")
        try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: backup.url, to: kept)

        try await session.deleteOldBackups(password: Self.new)

        #expect(!FileManager.default.fileExists(atPath: backup.url.path))
        #expect(FileManager.default.fileExists(atPath: theirs.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(try oldCopies(session).kept.map(\.lastPathComponent)
            == [kept.lastPathComponent])
    }

    @Test func noOldBackupIsDeletedIfTheNewOneCannotBeMade() async throws {
        let (session, backup) = try await sessionWithAnOldBackup()
        let before = try folder.store.backups()
        // No file can be added to the folder, but those in it could still be deleted.
        try setACL("+a", on: folder.store.backupsURL)
        defer { try? setACL("-a", on: folder.store.backupsURL) }

        await #expect(throws: (any Error).self) { try await session.deleteOldBackups(password: Self.new) }

        #expect(try folder.store.backups() == before)
        #expect(FileManager.default.fileExists(atPath: backup.url.path))
    }

    private func setACL(_ change: String, on folder: URL) throws {
        let chmod = try Process.run(URL(filePath: "/bin/chmod"),
                                    arguments: [change, "everyone deny add_file", folder.path(percentEncoded: false)])
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)
    }

    /// Nothing shows which password a newer version's file opens with.
    @Test func aBackupFromANewerVersionStays() async throws {
        let (session, backup) = try await sessionWithAnOldBackup()
        let newer = folder.store.backupsURL.appending(path: "vault-20000101T000000.000Z.vaultkeep")
        try String(decoding: Data(contentsOf: backup.url), as: UTF8.self)
            .replacing("\"format\":1", with: "\"format\":2")
            .write(to: newer, atomically: true, encoding: .utf8)

        try await session.deleteOldBackups(password: Self.new)

        #expect(FileManager.default.fileExists(atPath: newer.path))
        #expect(!FileManager.default.fileExists(atPath: backup.url.path))
    }

    /// Also with as many backups as are ever kept, where one more usually pushes the oldest out.
    @Test func noOldBackupIsDeletedIfTheNewOneDoesNotOpenWithThePassword() async throws {
        let (session, _) = try await sessionWithAnOldBackup()
        let vault = try #require(session.vault)
        while try folder.store.backups().count < folder.store.backupLimit { _ = try folder.store.makeBackup(of: vault) }
        let before = try folder.store.backups()

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try await session.deleteOldBackups(password: "not the password")
        }

        // Nor is the unproven one left behind, to push out an old one later.
        #expect(try folder.store.backups() == before)
    }

    @Test func aLockWhileTheNewBackupIsProvenKeepsTheOldOnes() async throws {
        let (session, backup) = try await sessionWithAnOldBackup()

        let result = await interrupt({ try await session.deleteOldBackups(password: Self.new) },
                                     with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(FileManager.default.fileExists(atPath: backup.url.path))
    }

    /// The proof is of no use once the password is another one, also if it was set in between.
    @Test func noBackupIsDeletedOnAProofUnderAReplacedPassword() async throws {
        let (session, backup) = try await sessionWithAnOldBackup()
        let vault = try #require(session.vault)
        let proof = try #require(try folder.store.makeBackup(of: vault))
        try vault.changePassword(to: "third one", kdf: TemporaryVaultFolder.kdf)
        try folder.store.save(vault)

        #expect(throws: VaultError.passwordChanged) { try folder.store.deleteBackups(of: vault, provenBy: proof) }
        #expect(FileManager.default.fileExists(atPath: backup.url.path))
    }
}
