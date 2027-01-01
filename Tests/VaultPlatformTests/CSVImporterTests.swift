import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// The files are written by hand with made-up data. One test at a time: several let a save wait, each on one of the
/// few threads Swift runs tasks on, and together they could take them all.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct CSVImporterTests {
    let folder = TemporaryVaultFolder()
    var downloads: URL { folder.downloads }

    private func file(_ rows: String = "New,https://new.example,bob,pw,\n") throws -> URL {
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let url = downloads.appending(path: "passwords.csv")
        try Data(("name,url,username,password,note\n" + rows).utf8).write(to: url)
        return url
    }

    private func unlocked() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    private func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password).credentials.map(\.title.value)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    private func preview(_ importer: LoginImporter) -> ImportPreview? {
        if case .preview(let preview) = importer.phase { preview } else { nil }
    }

    private func report(_ importer: LoginImporter) -> LoginImporter.Report? {
        if case .imported(let report) = importer.phase { report } else { nil }
    }

    @Test func aFileIsImportedAfterABackupAndThenDeleted() async throws {
        let session = try await unlocked()
        // A backup that was just made does not stand in for the one before an import.
        try session.store.makeBackup(of: try #require(session.vault))
        let backups = try session.store.backups().count
        let importer = LoginImporter(session: session)
        let url = try file()

        await importer.open(url)
        #expect(preview(importer)?.added.count == 1)
        #expect(try titlesOnDisk() == ["Example"])

        await importer.importLogins()
        #expect(report(importer)?.added == 1)
        #expect(try titlesOnDisk() == ["Example", "New"])
        #expect(try session.store.backups().count == backups + 1)
        #expect(exists(url))

        await importer.deleteFile()
        #expect(!exists(url))
    }

    @Test func ifTheSaveFailsNothingIsImportedAndItCanBeTriedAgain() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file("A,https://a.example,a,1,\nB,https://b.example,b,2,\n"))
        // With the folder for backups there, the backup is made and the write of the vault fails.
        try FileManager.default.createDirectory(at: folder.store.backupsURL, withIntermediateDirectories: true)
        try folder.setWritable(false)

        await importer.importLogins()

        #expect(importer.saveError != nil)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
        #expect(session.failedSave == nil)
        #expect(session.vault?.hasUnsavedChanges == false)

        try folder.setWritable(true)
        #expect(try titlesOnDisk() == ["Example"])
        #expect(try folder.store.backups().count == 1)
        // Nothing of the failed try is left to save, also not after a reload.
        try session.reloadFromDisk()
        #expect(session.vault?.hasUnsavedChanges == false)
        await importer.importLogins()
        #expect(importer.saveError == nil)
        #expect(try titlesOnDisk() == ["A", "B", "Example"])
    }

    @Test func locksDiscardTheOpenPreview() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())

        session.lock()

        guard case .idle = importer.phase else { return #expect(Bool(false), "the preview is still there") }
        try await session.unlock(password: TemporaryVaultFolder.password)
        await importer.importLogins()
        #expect(try titlesOnDisk() == ["Example"])
    }

    /// Another writer holding the vault's lock stops a save before it writes anything, until `release`. It lets go by
    /// itself after a while, so that a save that blocks the main actor fails a test instead of hanging it.
    private final class HeldVaultLock: Sendable {
        private let descriptor: Int32

        init(_ url: URL) throws {
            descriptor = open(url.path(percentEncoded: false), O_RDWR | O_CREAT, 0o600)
            try #require(descriptor >= 0 && flock(descriptor, LOCK_EX) == 0)
            DispatchQueue.global().asyncAfter(deadline: .now() + 45) { [descriptor] in _ = flock(descriptor, LOCK_UN) }
        }

        func release() { _ = flock(descriptor, LOCK_UN) }
        deinit { close(descriptor) }
    }

    /// Starts the import and returns once its batch is made, which is not saved while `lock` is held.
    private func startImporting(_ importer: LoginImporter) async throws -> Task<Void, Never> {
        let importing = Task { await importer.importLogins() }
        func isMade() -> Bool { importer.isSaving && importer.work?.isFinished == true }
        for _ in 0..<2000 where !isMade() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isMade())
        return importing
    }

    /// Holds the comparison at its first check until it is cancelled, or for so long that the test fails.
    private final class HoldingFlag: CancellationFlag, @unchecked Sendable {
        private let lock = NSLock()
        private var isHolding = false
        var hasStarted: Bool { lock.withLock { isHolding } }

        override func check() throws {
            lock.withLock { isHolding = true }
            let end = Date(timeIntervalSinceNow: 45)
            while !isCancelled, Date() < end { Thread.sleep(forTimeInterval: 0.005) }
            try super.check()
        }
    }

    /// Until the batch is made, a lock or a close ends the import like a preview that is still being made.
    @Test(arguments: [true, false]) func aLockAndCloseEndTheComparisonBeforeTheSave(byLock: Bool) async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        let flag = HoldingFlag()
        importer.importFlag = { flag }
        let importing = Task { await importer.importLogins() }
        for _ in 0..<6000 where !flag.hasStarted { try await Task.sleep(for: .milliseconds(5)) }
        try #require(flag.hasStarted && importer.isSaving)

        if byLock { session.lock() } else { importer.close() }
        #expect(flag.isCancelled && !flag.isFinished)
        await importing.value

        guard case .idle = importer.phase else { return #expect(Bool(false), "the import is not closed") }
        #expect(!importer.isSaving && importer.saveError == nil && !flag.isFinished)
        #expect(try titlesOnDisk() == ["Example"])
        #expect(try folder.store.backups().isEmpty)
        // The user had asked for the import, and after a lock only the lasting notice says that it was not done.
        #expect((session.lostChanges != nil) == byLock)
    }

    /// The user asked for the import. It is finished, whole, and the session stays locked.
    @Test func aLockWhileTheImportIsSavedKeepsTheSessionLocked() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file("New,https://new.example,bob,pw,\nTwo,https://two.example,bob,pw,\n"))
        let held = try HeldVaultLock(folder.store.lockURL)
        let importing = try await startImporting(importer)

        session.lock()
        #expect(session.vault == nil)
        #expect(try titlesOnDisk() == ["Example"])
        held.release()
        await importing.value

        #expect(session.vault == nil)
        #expect(!importer.isSaving)
        #expect(try titlesOnDisk() == ["Example", "New", "Two"])
    }

    /// The lock closed the import, so that only a lasting notice can still say that nothing was added.
    @Test(arguments: [false, true])
    func anImportThatFailsAfterALockIsReported(isUnlockedAgain: Bool) async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        let start = Date()
        let held = try HeldVaultLock(folder.store.lockURL)
        let importing = try await startImporting(importer)

        session.lock()
        #expect(session.lostChanges == nil)
        if isUnlockedAgain { try await session.unlock(password: TemporaryVaultFolder.password) }
        try folder.setWritable(false)
        held.release()
        await importing.value

        let lost = try #require(session.lostChanges)
        #expect(try #require(lost.since) >= start && lost.until <= Date())
        try folder.setWritable(true)
        #expect(try titlesOnDisk() == ["Example"])
    }

    /// Another process changed the vault, so that the import would do something else than the preview said.
    @Test func anImportThatCallsForAnotherPreviewAfterALockIsReported() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        try saveElsewhere(CredentialDraft(title: "New", urls: ["https://new.example"], username: "bob", password: "other"))

        _ = await interrupt({ await importer.importLogins() }, with: { session.lock() })

        #expect(session.vault == nil)
        #expect(session.lostChanges != nil)
        #expect(try titlesOnDisk() == ["Example", "New"])
    }

    @Test func aSessionUnlockedAgainWhileTheImportIsSavedHasWhatWasImported() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        let held = try HeldVaultLock(folder.store.lockURL)
        let importing = try await startImporting(importer)

        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)
        held.release()
        await importing.value

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "New"])
        #expect(session.vault?.hasUnsavedChanges == false)
    }

    /// The unlock read the file before the import wrote it, and ends after.
    @Test func anUnlockStillRunningWhenTheImportIsSavedEndsWithWhatWasImported() async throws {
        try folder.saveExampleVault()
        let keys = WaitingBiometricKeys()
        let session = folder.session(biometrics: keys)
        try await session.unlock(password: TemporaryVaultFolder.password)
        try session.enableBiometrics()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        let held = try HeldVaultLock(folder.store.lockURL)
        let importing = try await startImporting(importer)
        session.lock()
        let unlocking = Task { try await session.unlockWithBiometrics(reason: "test") }
        await keys.asked()

        held.release()
        await importing.value
        keys.confirm()
        try await unlocking.value

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "New"])
    }

    /// An import must not hold up the window while it is saved.
    @Test func theMainActorStaysFreeWhileTheImportIsSaved() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        let held = try HeldVaultLock(folder.store.lockURL)
        let importing = try await startImporting(importer)

        // The main actor runs this while the save waits.
        try await Task.sleep(for: .milliseconds(50))
        #expect(importer.isSaving)
        held.release()
        await importing.value

        #expect(report(importer)?.added == 1)
        #expect(session.vault?.credentials.count == 2)
        #expect(session.vault?.hasUnsavedChanges == false)
    }

    @Test func aDamagedVaultFileIsWrittenAgainBeforeTheImport() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        try Data("broken".utf8).write(to: folder.store.vaultURL)

        await importer.importLogins()

        #expect(importer.saveError == nil)
        #expect(try titlesOnDisk() == ["Example", "New"])
    }

    @Test func aLockWhileTheFileIsReadWins() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file()

        let reading = Task { await importer.open(url) }
        await Task.yield()
        session.lock()
        await reading.value

        guard case .idle = importer.phase else { return #expect(Bool(false), "a preview outlived the lock") }
    }

    @Test func theImportUsesWhatWasReadAndAChangedFileIsNotDeleted() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file()
        await importer.open(url)
        _ = try file("Later,https://later.example,bob,pw,\n")

        await importer.importLogins()
        await importer.deleteFile()

        #expect(try titlesOnDisk() == ["Example", "New"])
        #expect(exists(url))
        guard case .changed = importer.fileState else { return #expect(Bool(false), "not reported as changed") }
    }

    @Test func aFileThatIsGoneIsReportedAsGone() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file()
        await importer.open(url)
        try FileManager.default.removeItem(at: url)

        await importer.importLogins()
        await importer.deleteFile()

        #expect(try titlesOnDisk() == ["Example", "New"])
        guard case .gone = importer.fileState else { return #expect(Bool(false), "not reported as gone") }
    }

    @Test func deletingALinkDeletesTheFileWithThePasswords() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file()
        let link = downloads.appending(path: "link.csv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)

        await importer.open(link)
        await importer.importLogins()
        await importer.deleteFile()

        #expect(!exists(url))
    }

    @Test func aVeryLargeFileAndAFolderAreRefused() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file()
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(LoginImport.byteLimit) + 1)
        try handle.close()

        await importer.open(url)
        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? ImportError == .tooLarge)

        await importer.open(downloads)
        guard case .refused = importer.phase else { return #expect(Bool(false), "a folder was not refused") }
    }

    @Test func thePreviewFollowsTheVault() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        try session.add(CredentialDraft(title: "New", urls: ["https://new.example"], username: "bob", password: "pw"))

        // Behind the vault, so nothing is saved.
        await importer.importLogins()
        #expect(report(importer) == nil)

        await importer.compare()
        #expect(preview(importer)?.added.isEmpty == true)
        #expect(preview(importer)?.alreadySaved == [2])
    }

    /// What another process wrote, which this session has not read yet.
    private func saveElsewhere(_ draft: CredentialDraft) throws {
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        other.add(draft)
        try folder.store.save(other)
    }

    @Test func aLoginAnotherProcessJustSavedIsNotImportedAgain() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try file())
        try saveElsewhere(CredentialDraft(title: "New", urls: ["https://new.example"], username: "bob", password: "pw"))

        await importer.importLogins()
        #expect(report(importer) == nil)
        await importer.compare()
        #expect(preview(importer)?.alreadySaved == [2])
        #expect(try titlesOnDisk() == ["Example", "New"])
    }

    @Test func saveAllDoesNotMakeACodeOfAWord() async throws {
        let session = try await unlocked()
        let drafts = PasteParser.parse("GitHub\nuser: alice\npass: pw\n2fa: enabled\n\nMail\nuser: bob\npass: pw\n2fa: JBSWY3DPEHPK3PXP")
        try #require(drafts.count == 2)

        let saved = try await session.addNew(drafts).map(\.1)

        #expect(saved.map(\.totpSecret.value) == ["", "JBSWY3DPEHPK3PXP"])
        #expect(saved.map { $0.customFields.value.map(\.value) } == [["enabled"], []])
    }

    @Test func saveAllMakesACodeOfAWordTheUserConfirmed() async throws {
        let session = try await unlocked()
        var drafts = PasteParser.parse("GitHub\nuser: alice\npass: pw\n2fa: abcdefghabcdefgh\n\nMail\nuser: bob\npass: pw\n2fa: enabled")
        try #require(drafts.count == 2)
        drafts[0].isCodeConfirmed = true

        let saved = try await session.addNew(drafts).map(\.1)

        #expect(saved.map(\.totpSecret.value) == ["abcdefghabcdefgh", ""])
        #expect(saved.map { $0.customFields.value.map(\.value) } == [[], ["enabled"]])
    }

    @Test func saveAllSkipsWhatAnotherProcessJustSaved() async throws {
        let session = try await unlocked()
        let drafts = [CredentialDraft(title: "New", urls: ["https://new.example"], username: "bob", password: "pw"),
                      CredentialDraft(title: "Other", urls: ["https://other.example"], username: "bob", password: "pw")]
        try saveElsewhere(drafts[0])

        let saved = try await session.addNew(drafts)

        #expect(saved.map(\.0) == [1])
        #expect(try titlesOnDisk() == ["Example", "New", "Other"])
    }

    /// The batch's logins get new numbers when the file has changed under them. A peer that was told a number before
    /// must still be offered them.
    @Test func loginsAreOfferedToAPeerAfterAnotherProcessSavedDuringTheImport() async throws {
        let session = try await unlocked()
        let marker = try #require(session.vault).sequence + 1
        let store = folder.store
        let imported = CredentialDraft(title: "New", urls: ["https://new.example"], username: "bob", password: "pw")

        let done = try await session.apply { _ in
            let other = try UnlockedVault.open(store.load(), password: TemporaryVaultFolder.password)
            other.add(CredentialDraft(title: "Other", urls: ["https://other.example"], username: "bob", password: "pw"))
            try store.save(other)
            return (LoginBatch(added: [imported]), ())
        }

        let added = try #require(done?.added.first?.id)
        #expect(try #require(session.vault).changes(since: marker).contains { $0.id == added })
        #expect(try titlesOnDisk().sorted() == ["Example", "New", "Other"])
    }

    @Test func fiveThousandLoginsAreSavedInOneGo() async throws {
        let session = try await unlocked()
        let drafts = (0..<5000).map {
            CredentialDraft(title: "Site \($0)", urls: ["https://site\($0).example"], username: "bob", password: "pw\($0)")
        }
        try await session.apply { _ in (LoginBatch(added: drafts), ()) }
        let importer = LoginImporter(session: session)
        let rows = (5000..<10000).map { "Site \($0),https://site\($0).example,bob,pw\($0),\n" }.joined()
        let url = try file(rows)

        let start = ContinuousClock.now
        await importer.open(url)
        let read = ContinuousClock.now - start
        await importer.importLogins()
        let saved = ContinuousClock.now - start - read

        #expect(report(importer)?.added == 5000)
        print("5,000 into 5,000: read and compared in \(read), saved in \(saved)")
    }

    // MARK: Columns assigned by hand

    private func otherFile(_ text: String = "title,website,user,password,junk\nNew,https://new.example,bob,pw,x\n")
        throws -> URL {
        let url = try file()
        try Data(text.utf8).write(to: url)
        return url
    }

    private func isAssigning(_ importer: LoginImporter) -> Bool {
        if case .assigning = importer.phase { true } else { false }
    }

    @Test func aFileOfAnotherProgramIsAssignedPreviewedAndImported() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)

        await importer.open(try otherFile())
        #expect(isAssigning(importer))
        #expect(importer.assignment.uses == [
            .field(.title), .field(.url), .field(.username), .field(.password), .secretField,
        ])

        await importer.assign()
        #expect(preview(importer)?.keptColumns == ["junk"])

        // Back, and the column is left out after all.
        importer.back()
        #expect(isAssigning(importer))
        importer.assignment.uses[4] = .leftOut
        await importer.assign()
        #expect(preview(importer)?.leftOut == ["junk"])
        #expect(preview(importer)?.keptColumns == [])

        await importer.importLogins()
        #expect(report(importer)?.added == 1)
        #expect(report(importer)?.leftOut == ["junk"])
        #expect(session.vault?.credentials.first { $0.title.value == "New" }?.customFields.value == [])
    }

    @Test func nothingHappensWithAnAssignmentThatCannotBeImported() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try otherFile())
        importer.assignment.uses[3] = .secretField

        await importer.assign()

        #expect(isAssigning(importer))
    }

    @Test func unknownColumnNamesWaitForTheUsersWordAndCanBeRefused() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try otherFile("Namn,Hemsida,Losen\nNew,new,pw\n")
        await importer.open(url)
        importer.assignment.uses = [.field(.title), .secretField, .field(.password)]

        await importer.assign()
        #expect(isAssigning(importer))

        importer.refuseFirstRow()
        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? ImportError == .noHeader)

        await importer.open(url)
        importer.assignment.uses = [.field(.title), .secretField, .field(.password)]
        importer.assignment.firstRowIsNames = true
        await importer.assign()
        #expect(preview(importer)?.added.count == 1)
    }

    @Test(arguments: [false, true])
    func aLockDiscardsTheAssignment(afterPreview: Bool) async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        await importer.open(try otherFile())
        if afterPreview { await importer.assign() }

        session.lock()
        try await session.unlock(password: TemporaryVaultFolder.password)
        importer.back()
        await importer.assign()
        await importer.importLogins()

        guard case .idle = importer.phase else { return #expect(Bool(false), "the file is still open") }
        #expect(importer.assignment == ColumnAssignment())
        #expect(try titlesOnDisk() == ["Example"])
    }
}

/// A user who confirms the Touch ID prompt only when `confirm` says so.
private final class WaitingBiometricKeys: BiometricKeyStoring {
    private let keys = InMemoryBiometricKeys()
    private let prompt = AsyncStream.makeStream(of: Void.self)
    private let answer = AsyncStream.makeStream(of: Void.self)

    func store(_ key: Data, for vaultID: UUID) { keys.store(key, for: vaultID) }
    func hasKey(for vaultID: UUID) -> Bool { keys.hasKey(for: vaultID) }
    func delete(for vaultID: UUID) { keys.delete(for: vaultID) }
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data {
        prompt.continuation.yield()
        for await _ in answer.stream { break }
        return try await keys.load(for: vaultID, reason: reason)
    }

    /// Returns once the prompt is showing.
    func asked() async { for await _ in prompt.stream { break } }
    func confirm() { answer.continuation.yield() }
}
