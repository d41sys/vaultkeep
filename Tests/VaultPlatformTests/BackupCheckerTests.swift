#if os(macOS)
import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// Checking that a backup opens: what it tells, and that it changes and keeps nothing.
@MainActor
@Suite struct BackupCheckerTests {
    private let vaultFolder = TemporaryVaultFolder()
    private let elsewhere = TemporaryVaultFolder()
    /// A place outside the vault folder, for the backup folder and the user's files.
    private var other: URL { elsewhere.store.directory }
    private let settings = TemporaryDefaults()

    /// A vault with a backup in the app's folder, a copy in the backup folder and a file of the user's.
    private func start() async throws -> (VaultSession, FolderBackup, BackupChecker, [BackupChecker.Source]) {
        try vaultFolder.saveExampleVault()
        let session = vaultFolder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let target = other.appending(path: "Target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let folder = FolderBackup(session: session, deviceID: UUID(), defaults: settings.defaults)
        try await folder.choose(target)
        await folder.idle()
        let vault = try #require(session.vault)
        let own = try #require(try vaultFolder.store.makeBackup(of: vault)).url
        let picked = other.appending(path: "My copy.vaultkeep")
        try vaultFolder.store.load().write(to: picked)
        let checker = BackupChecker(session: session, folder: folder)
        await checker.lookInFolder()
        let copy = try #require(checker.folderCopies.first)
        return (session, folder, checker, [.file(own), .folderCopy(copy), .file(picked)])
    }

    private func check(_ source: BackupChecker.Source, with checker: BackupChecker,
                       password: String = TemporaryVaultFolder.password) async {
        checker.source = source
        checker.password = password
        await checker.check()
    }

    /// Every file under both folders: what it holds and what the disk says of it.
    private func disk() throws -> [String: [String]] {
        var files: [String: [String]] = [:]
        for root in [vaultFolder.store.directory, other] {
            for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
                let url = root.appending(path: path)
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                files[url.path] = [FileAttributeKey.modificationDate, .posixPermissions, .systemFileNumber, .size]
                    .map { "\(String(describing: attributes[$0]))" }
                    + [(try? Data(contentsOf: url))?.base64EncodedString() ?? ""]
            }
        }
        return files
    }

    private nonisolated func isSignalled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }

    @Test func allThreeSourcesTellTheLastChangeAndTheLoginsAndChangeNothing() async throws {
        let (session, _, checker, sources) = try await start()
        let expected = try #require(session.vault).summary
        let before = try disk()

        for source in sources {
            await check(source, with: checker)
            #expect(try checker.outcome?.get() == expected, "\(source)")
            #expect(checker.password.isEmpty)
            await check(source, with: checker, password: "wrong")
            #expect(throws: VaultError.wrongPasswordOrCorrupted) { try checker.outcome?.get() }
            // What a secure field does as it loses the keyboard.
            checker.password = "wrong"
            #expect(checker.outcome != nil)
        }

        #expect(try disk() == before)
    }

    /// The vault may be locked, as when the user wonders whether they still know the password.
    @Test func aLockedVaultsBackupsCanBeChecked() async throws {
        let (session, folder, _, sources) = try await start()
        session.lock()
        let checker = BackupChecker(session: session, folder: folder)
        await checker.lookInFolder()

        #expect(checker.folderCopies.count == 1)
        await check(sources[1], with: checker)
        #expect(try checker.outcome?.get() != nil)
        #expect(session.vault == nil)
    }

    @Test func aDamagedCopyInTheFolderIsStillListedAndSaidToBeDamaged() async throws {
        let (_, _, checker, sources) = try await start()
        guard case .folderCopy(let name) = sources[1] else { return }
        let copy = other.appending(path: "Target").appending(path: name)
        try Data(contentsOf: copy).dropLast(20).write(to: copy)

        await checker.lookInFolder()
        #expect(checker.folderCopies == [name])
        await check(sources[1], with: checker)
        #expect(throws: VaultError.damaged) { try checker.outcome?.get() }
    }

    /// When a good copy matters most: the vault file cannot say which vault this is.
    @Test func theCopiesAreListedWhenTheVaultFileIsGone() async throws {
        let (_, folder, _, sources) = try await start()
        try FileManager.default.removeItem(at: vaultFolder.store.vaultURL)
        let checker = BackupChecker(session: vaultFolder.session(), folder: folder)

        await checker.lookInFolder()
        #expect(checker.folderCopies.map(BackupChecker.Source.folderCopy) == [sources[1]])
        await check(sources[1], with: checker)
        #expect(try checker.outcome?.get().loginCount == 1)
    }

    @Test func aDamagedFileAndANewerFormatAreNotAWrongPassword() async throws {
        let (_, _, checker, _) = try await start()
        let good = try vaultFolder.store.load()
        let file = other.appending(path: "bad.vaultkeep")
        func failure(of data: Data) async throws -> any Error {
            try data.write(to: file)
            await check(.file(file), with: checker)
            guard case .failure(let error)? = checker.outcome else { throw CancellationError() }
            return error
        }

        #expect(try await failure(of: good.prefix(good.count / 2)) as? VaultError == .damaged)
        #expect(try await failure(of: Data("junk".utf8)) as? VaultError == .damaged)
        #expect(try await failure(of: FileDamage.aChangedLogin.apply(to: good)) as? VaultError == .damaged)
        var json = try #require(try JSONSerialization.jsonObject(with: good) as? [String: Any])
        json["format"] = 99
        #expect(try await failure(of: JSONSerialization.data(withJSONObject: json)) as? VaultError
                == .unsupportedFormat(99))
    }

    @Test func aFileThatIsNotThereOrTooLargeIsNotRead() async throws {
        let (_, _, checker, _) = try await start()
        let large = other.appending(path: "large.vaultkeep")
        FileManager.default.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(VaultSession.openedFileByteLimit + 1))
        try handle.close()

        await check(.file(large), with: checker)
        #expect(throws: VaultSession.SessionError.notAVaultFile) { try checker.outcome?.get() }
        await check(.file(other.appending(path: "gone.vaultkeep")), with: checker)
        #expect(throws: CocoaError.self) { try checker.outcome?.get() }
        await check(.folderCopy("VaultKeep-2000-01-01-gone.vaultkeep"), with: checker)
        #expect(throws: CocoaError.self) { try checker.outcome?.get() }
    }

    @Test func lockingAndClosingDropThePasswordAndTheResult() async throws {
        let (session, _, checker, sources) = try await start()
        await check(sources[0], with: checker)
        checker.password = TemporaryVaultFolder.password

        session.lock()
        #expect(checker.password.isEmpty)
        #expect(checker.outcome == nil)

        await check(sources[0], with: checker)
        checker.password = TemporaryVaultFolder.password
        checker.close()
        #expect(checker.password.isEmpty)
        #expect(checker.outcome == nil)
        #expect(checker.source == nil)
        #expect(checker.folderCopies.isEmpty)
    }

    @Test func aCheckThatALockInterruptsTellsNothing() async throws {
        let (session, _, checker, sources) = try await start()
        checker.source = sources[0]
        checker.password = TemporaryVaultFolder.password
        let running = Task { await checker.check() }
        while !checker.isChecking { await Task.yield() }

        session.lock()
        await running.value

        #expect(checker.outcome == nil)
        #expect(!checker.isChecking)
    }

    @Test func aFolderThatDoesNotAnswerLeavesTheMainThreadFree() async throws {
        let (_, folder, checker, sources) = try await start()
        let disk = DispatchSemaphore(value: 0), reached = DispatchSemaphore(value: 0)
        folder.onDisk = {
            reached.signal()
            _ = disk.wait(timeout: .now() + 10)
        }
        checker.source = sources[1]
        checker.password = TemporaryVaultFolder.password
        let running = Task { await checker.check() }

        // Only a free main thread gets here while the folder's thread still waits.
        while !isSignalled(reached) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(checker.isChecking)
        checker.close()
        disk.signal()
        await running.value

        #expect(checker.outcome == nil)
        #expect(!checker.isChecking)
    }
}
#endif
