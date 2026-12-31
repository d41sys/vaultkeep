import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// All data is made up. The save panel is stood in for.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct EncryptedCopyTests {
    /// The Mac the copy is made on, and a place outside its vault folder.
    let folder = TemporaryVaultFolder()
    /// Another Mac, with nothing on it.
    let newMac = TemporaryVaultFolder()
    let outside = TemporaryVaultFolder()

    private var copy: URL { outside.store.directory.appending(path: "copy.vaultkeep") }

    init() throws {
        try FileManager.default.createDirectory(at: outside.store.directory, withIntermediateDirectories: true)
    }

    private func unlockedExample() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    private func filesOutside() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: outside.store.directory.path(percentEncoded: false))
    }

    private func titles(in file: URL) throws -> [String] {
        try UnlockedVault.open(Data(contentsOf: file), password: TemporaryVaultFolder.password)
            .credentials.map(\.title.value)
    }

    // MARK: Saving a copy

    @Test func pendingChangesAreSavedFirstAndTheCopyIsTheVaultFile() async throws {
        let session = try await unlockedExample()
        try folder.setWritable(false)
        try session.add(CredentialDraft(title: "Pending"))
        #expect(session.failedSave != nil)
        try folder.setWritable(true)

        try session.saveEncryptedCopy(to: copy)

        #expect(try Data(contentsOf: copy) == folder.store.load())
        #expect(try titles(in: copy) == ["Example", "Pending"])
        #expect(session.failedSave == nil)
        #expect(try filesOutside() == ["copy.vaultkeep"])
    }

    @Test func noCopyIsMadeWhilePendingChangesCannotBeSaved() async throws {
        let session = try await unlockedExample()
        try Data("older".utf8).write(to: copy)
        try folder.setWritable(false)
        try session.add(CredentialDraft(title: "Pending"))

        #expect(throws: (any Error).self) { try session.saveEncryptedCopy(to: copy) }

        #expect(try Data(contentsOf: copy) == Data("older".utf8))
        #expect(try filesOutside() == ["copy.vaultkeep"])
    }

    @Test func aCopyThatCannotBeWrittenLeavesTheOlderFileAndNothingElse() async throws {
        let session = try await unlockedExample()
        try Data("older".utf8).write(to: copy)
        try outside.setWritable(false)

        #expect(throws: (any Error).self) { try session.saveEncryptedCopy(to: copy) }

        #expect(try Data(contentsOf: copy) == Data("older".utf8))
        #expect(try filesOutside() == ["copy.vaultkeep"])
    }

    @Test(arguments: ["vault.vaultkeep", "last-write.json", "vault.lock", "Backups/vault-20260101T000000.000Z.vaultkeep",
                      "Kept/replaced-20260101T000000.000Z.vaultkeep", "my copy.vaultkeep", "VAULT.vaultkeep"])
    func aCopyIsNeverWrittenIntoTheVaultFolder(_ name: String) async throws {
        let session = try await unlockedExample()
        _ = try folder.store.makeBackup(of: try #require(session.vault))
        for sub in ["Backups", "Kept"] {
            try FileManager.default.createDirectory(at: folder.store.directory.appending(path: sub),
                                                    withIntermediateDirectories: true)
        }
        // Another way to the same folder.
        let link = outside.store.directory.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.store.directory)
        let before = try folder.store.load()

        for destination in [folder.store.directory.appending(path: name), link.appending(path: name)] {
            #expect(throws: VaultSession.SessionError.inVaultFolder) {
                try session.saveEncryptedCopy(to: destination)
            }
        }

        #expect(try folder.store.load() == before)
    }

    @Test func thereIsNoCopyOfALockedVault() async throws {
        let session = try await unlockedExample()
        session.lock()

        #expect(throws: VaultSession.SessionError.locked) { try session.saveEncryptedCopy(to: copy) }
        #expect(try filesOutside() == [])
    }

    @Test func theCopyGoesWhereTheUserSays() async throws {
        let session = try await unlockedExample()
        let saver = EncryptedCopySaver(session: session) { [copy] in copy }

        #expect(try await saver.save() == copy)
        #expect(try titles(in: copy) == ["Example"])
    }

    @Test func nothingIsWrittenIfTheUserCancels() async throws {
        let session = try await unlockedExample()
        let saver = EncryptedCopySaver(session: session) { nil }

        #expect(try await saver.save() == nil)
        #expect(!saver.isChoosing)
        #expect(try filesOutside() == [])
    }

    @Test func aLockWhileThePlaceIsChosenEndsIt() async throws {
        let session = try await unlockedExample()
        let saver = EncryptedCopySaver(session: session) { [copy] in
            session.lock()
            return copy
        }

        #expect(try await saver.save() == nil)
        #expect(try filesOutside() == [])
    }

    // MARK: Starting from a file

    private func makeCopy(_ change: (VaultSession) throws -> Void = { _ in }) async throws -> VaultSession {
        let session = try await unlockedExample()
        try change(session)
        try session.saveEncryptedCopy(to: copy)
        return session
    }

    @Test func aNewMacStartsWithEverythingThatWasSaved() async throws {
        let original = try await makeCopy { session in
            let example = try #require(session.vault?.credentials.first)
            var draft = CredentialDraft(example)
            draft.password = "second secret"
            draft.customFields = [CustomField(name: "PIN", value: "1234", isSecret: true)]
            try session.update(example.id, to: draft)
            try session.save(adding: (password: "generated-1", site: "https://shop.example"))
        }
        let session = newMac.session()
        #expect(session.hasNoVault)

        try await session.openFile(copy, password: TemporaryVaultFolder.password)
        #expect(session.hasNoVault)
        #expect(!newMac.store.exists)
        #expect(session.openedFile?.summary == original.vault?.summary)
        #expect(session.openedFile?.summary.loginCount == 1)
        try session.startFromOpenedFile()

        #expect(session.openedFile == nil)
        #expect(session.vault?.credentials == original.vault?.credentials)
        #expect(session.vault?.credentials.first?.passwordHistory.map(\.password) == ["secret"])
        #expect(session.vault?.generatedPasswords == original.vault?.generatedPasswords)
        #expect(session.vault?.generatedPasswords.map(\.password) == ["generated-1"])
        // The same once it is read from the disk.
        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.credentials == original.vault?.credentials)
        #expect(session.vault?.generatedPasswords == original.vault?.generatedPasswords)
    }

    /// No device that synced the vault can hold a change number this high, so it asks for all of them again.
    @Test func everyRecordIsNumberedAboveAnythingThatWasSynced() async throws {
        _ = try await makeCopy()
        let session = newMac.session()
        let before = UInt64(Date().timeIntervalSince1970 * 1000)

        try await session.openFile(copy, password: TemporaryVaultFolder.password)
        try session.startFromOpenedFile()

        #expect(session.vault?.changes(since: before).count == 1)
        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.changes(since: before).count == 1)
    }

    @Test func aWrongPasswordATruncatedADamagedAndANewerFileChangeNothing() async throws {
        _ = try await makeCopy()
        let good = try Data(contentsOf: copy)
        let session = newMac.session()
        let newer = Data(#"{"format":2,"vaultID":"A"}"#.utf8)
        let files: [(Data, String, VaultError)] = [
            (good, "wrong", .wrongPasswordOrCorrupted),
            (good.prefix(good.count / 2), TemporaryVaultFolder.password, .damaged),
            (try FileDamage.aChangedLogin.apply(to: good), TemporaryVaultFolder.password, .damaged),
            (newer, TemporaryVaultFolder.password, .unsupportedFormat(2)),
        ]

        for (data, password, error) in files {
            try data.write(to: copy)
            await #expect(throws: error) { try await session.openFile(copy, password: password) }
            #expect(session.openedFile == nil)
        }

        #expect(session.hasNoVault)
        #expect(!newMac.store.exists)
    }

    @Test func aFileTooLargeForAVaultAndWhatIsNoFileAreNotRead() async throws {
        let session = newMac.session()
        // Sparse: it takes no room on the disk.
        try Data().write(to: copy)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.truncate(atOffset: UInt64(VaultSession.openedFileByteLimit + 1))
        try handle.close()

        for file in [copy, outside.store.directory] {
            await #expect(throws: VaultSession.SessionError.notAVaultFile) {
                try await session.openFile(file, password: TemporaryVaultFolder.password)
            }
        }

        #expect(session.openedFile == nil)
        #expect(!newMac.store.exists)
    }

    /// Or the warning about changes that are only in memory would count from too early.
    @Test func aPasswordGeneratedAfterTheLastLoginChangeDatesWhatABackupHolds() async throws {
        let session = try await unlockedExample()
        try await Task.sleep(for: .milliseconds(5))
        try session.save(adding: (password: "generated-1", site: "https://shop.example"))
        let vault = try #require(session.vault)
        let generated = try #require(vault.generatedPasswords.first).stamp.date
        #expect(generated > vault.credentials[0].lastModified.date)
        _ = try folder.store.makeBackup(of: vault)
        try folder.removeVaultFile()
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.ensureSaved() }

        #expect(try #require(session.failedSave).savedUntil == generated)
    }

    @Test func aVaultThatAppearedMeanwhileIsNotReplaced() async throws {
        _ = try await makeCopy()
        let session = newMac.session()
        try await session.openFile(copy, password: TemporaryVaultFolder.password)
        let other = try UnlockedVault.create(password: "other password", kdf: TemporaryVaultFolder.kdf)
        try newMac.store.save(other)
        let theirs = try newMac.store.load()

        #expect(throws: VaultSession.SessionError.vaultExists) { try session.startFromOpenedFile() }

        #expect(try newMac.store.load() == theirs)
        #expect(try newMac.keptFiles == [])
        #expect(session.openedFile == nil)
        #expect(!session.hasNoVault)
        #expect(session.vault == nil)
    }

    @Test func backupsThatAppearedMeanwhileAreRecoveredFromInstead() async throws {
        _ = try await makeCopy()
        let session = newMac.session()
        try await session.openFile(copy, password: TemporaryVaultFolder.password)
        try newMac.saveExampleVaultWithBackup()
        try newMac.removeVaultFile()

        #expect(throws: VaultSession.SessionError.vaultExists) { try session.startFromOpenedFile() }

        #expect(!newMac.store.exists)
        #expect(session.recovery == .missing)
    }

    @Test func itIsNotOfferedWhileAVaultOrBackupsAreThere() async throws {
        _ = try await makeCopy()
        try newMac.saveExampleVault()
        await #expect(throws: VaultSession.SessionError.vaultExists) {
            try await newMac.session().openFile(copy, password: TemporaryVaultFolder.password)
        }
        _ = try newMac.store.makeBackup(of: UnlockedVault.open(newMac.store.load(),
                                                               password: TemporaryVaultFolder.password))
        try newMac.removeVaultFile()
        let session = newMac.session()

        #expect(!session.hasNoVault)
        await #expect(throws: VaultSession.SessionError.vaultExists) {
            try await session.openFile(copy, password: TemporaryVaultFolder.password)
        }
    }

    @Test func aLockDropsTheOpenedFile() async throws {
        _ = try await makeCopy()
        let session = newMac.session()
        try await session.openFile(copy, password: TemporaryVaultFolder.password)

        session.lock()

        #expect(session.openedFile == nil)
        #expect(throws: VaultSession.SessionError.locked) { try session.startFromOpenedFile() }
        #expect(!newMac.store.exists)
    }
}
