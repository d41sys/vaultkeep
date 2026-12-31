#if os(macOS)
import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// When the app copies the vault to the chosen folder, and what it counts as done.
@MainActor
@Suite struct FolderBackupTests {
    private let vaultFolder = TemporaryVaultFolder()
    private let target = TemporaryTarget()
    private let settings = TemporaryDefaults()
    private let clock = HeldClock()
    private let time = MovingTime()
    private let device = UUID()

    private func start() async throws -> (VaultSession, FolderBackup) {
        try vaultFolder.saveExampleVault()
        let session = vaultFolder.session()
        let backup = backup(of: session)
        try await unlock(session)
        return (session, backup)
    }

    private func backup(of session: VaultSession) -> FolderBackup {
        FolderBackup(session: session, deviceID: device, defaults: settings.defaults,
                     now: { [time] in time.now }, sleep: { [clock] in try await clock.sleep($0) })
    }

    private func unlock(_ session: VaultSession) async throws {
        try await session.unlock(password: TemporaryVaultFolder.password)
    }

    private func started() async throws -> (VaultSession, FolderBackup) {
        let (session, backup) = try await start()
        try await backup.choose(target.url)
        await backup.idle()
        return (session, backup)
    }

    private func holdsTheVault(_ name: String) throws -> Bool {
        try Data(contentsOf: target.url.appending(path: name)) == vaultFolder.store.load()
    }

    private func add(_ title: String, to session: VaultSession) throws {
        try session.add(CredentialDraft(title: title))
    }

    private func quietPasses(_ backup: FolderBackup) async throws {
        try await clock.pass(FolderBackup.quietTime)
        // The wait that just ended has yet to start the copy.
        for _ in 0..<2000 where backup.isWaitingForQuiet { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!backup.isWaitingForQuiet)
        await backup.idle()
    }

    @Test func choosingAFolderCopiesAtOnce() async throws {
        let (_, backup) = try await started()

        let name = try #require(try target.names().first)
        #expect(try holdsTheVault(name))
        #expect(backup.state?.lastSuccess == time.now)
        #expect(backup.state?.problem == nil)
    }

    @Test func aChangeIsCopiedAfterFiveQuietMinutesIntoTheSameDaysFile() async throws {
        let (session, backup) = try await started()
        let first = try target.names()

        try add("One", to: session)
        try add("Two", to: session)
        try await clock.waits(FolderBackup.quietTime)
        // Each change starts the wait over.
        #expect(clock.count(FolderBackup.quietTime) == 1)
        #expect(try !holdsTheVault(try #require(first.first)))
        try await quietPasses(backup)

        #expect(try target.names() == first)
        #expect(try holdsTheVault(try #require(first.first)))

        time.pass(days: 1)
        try add("Three", to: session)
        try await quietPasses(backup)
        #expect(try target.names().count == 2)
    }

    @Test func aCopyMadeAtLockCountsOnceItIsOpenedAtTheNextUnlock() async throws {
        let (session, backup) = try await started()
        let earlier = time.now
        time.pass(days: 1)
        try add("One", to: session)

        session.lock()
        await backup.idle()

        #expect(try target.names().count == 2)
        #expect(try holdsTheVault(try target.name(1)))
        #expect(backup.state?.lastSuccess == earlier)
        let atLock = time.now
        time.pass(days: 1)
        try await unlock(session)
        await backup.idle()
        #expect(backup.state?.lastSuccess == atLock)
        #expect(try target.names().count == 2)
    }

    @Test func aCopyMadeAtLockThatWasChangedSinceDoesNotCount() async throws {
        let (session, backup) = try await started()
        let earlier = time.now
        time.pass(days: 1)
        try add("One", to: session)
        session.lock()
        await backup.idle()
        try Data("changed".utf8).write(to: target.url.appending(path: try target.name(1)))
        // The new copy stalls before it takes its place, so that what the check found can be seen.
        let disk = StuckDisk()
        defer { disk.release() }
        backup.beforeRename = disk.wait
        // Another day: the changed file keeps its name.
        time.pass(days: 1)

        try await unlock(session)
        try await stall(disk)
        #expect(backup.state?.lastSuccess == earlier)
        #expect(backup.state?.problem == .unreadable)

        disk.release()
        await backup.idle()
        #expect(try holdsTheVault(try target.name(2)))
        #expect(backup.state?.lastSuccess == time.now)
        #expect(backup.state?.problem == nil)
    }

    @Test func theVaultIsNotKeptWhileTheFolderIsWaitedFor() async throws {
        let (session, backup) = try await started()
        time.pass(days: 1)
        try add("One", to: session)
        session.lock()
        await backup.idle()
        // The first call at the unlock reads the copy to open it; the one that prunes never ends.
        let disk = StuckDisk(passing: 1)
        defer { disk.release() }
        backup.onDisk = disk.wait
        try await unlock(session)
        weak var vault = session.vault
        try await stall(disk)

        session.lock()

        #expect(vault == nil)
    }

    @Test func aVaultFileThatCannotBeReadIsNotTakenForTheFolder() async throws {
        let (session, backup) = try await started()
        try add("One", to: session)
        try FileManager.default.removeItem(at: vaultFolder.store.vaultURL)

        backup.copyNow()
        await backup.idle()

        #expect(backup.state?.problem == .vaultFile)
    }

    @Test func quittingCopiesWhatIsNotCopiedYet() async throws {
        let (session, backup) = try await started()
        #expect(!backup.hasWorkBeforeQuit)
        try add("One", to: session)
        #expect(backup.hasWorkBeforeQuit)

        await backup.finishBeforeQuit()

        #expect(try holdsTheVault(try target.name(0)))
        #expect(!backup.hasWorkBeforeQuit)
    }

    /// The disk takes the call and never answers.
    @Test func quittingGivesUpOnAFolderThatDoesNotAnswer() async throws {
        let (session, backup) = try await started()
        let disk = StuckDisk()
        defer { disk.release() }
        backup.onDisk = disk.wait
        try add("One", to: session)

        let quit = Task { await backup.finishBeforeQuit() }
        try await clock.pass(FolderBackup.quitPatience)
        await quit.value

        #expect(disk.wasReached)
        // Nor does anything else wait for it: the vault can still be saved and locked.
        try add("Two", to: session)
        session.lock()
    }

    @Test func theFolderIsNeverReachedOnTheMainThread() async throws {
        let (session, backup) = try await start()
        let disk = StuckDisk(isStuck: false)
        backup.onDisk = disk.wait

        try await backup.choose(target.url)
        await backup.idle()
        try add("One", to: session)
        session.lock()
        await backup.idle()

        #expect(disk.wasReached)
        #expect(!disk.wasReachedOnMain)
    }

    /// What another process saves while the app is locked, as AutoFill does.
    @Test func whatTheExtensionChangedIsCopiedAtTheNextUnlock() async throws {
        let (session, backup) = try await started()
        session.lock()
        await backup.idle()
        let other = vaultFolder.session()
        try await unlock(other)
        try add("From AutoFill", to: other)
        #expect(try !holdsTheVault(try target.name(0)))

        try await unlock(session)
        await backup.idle()

        #expect(try holdsTheVault(try target.name(0)))
    }

    @Test func theFolderIsRememberedAfterARestartAndFollowedWhenMoved() async throws {
        let (session, _) = try await started()
        let moved = try target.move()
        let restarted = backup(of: session)
        #expect(restarted.state?.lastSuccess == time.now)

        try add("One", to: session)
        try await quietPasses(restarted)

        #expect(restarted.state?.problem == nil, "\(String(describing: restarted.state))")
        #expect(restarted.state?.path.hasSuffix(moved.lastPathComponent + "/") == true)
        #expect(try holdsTheVault(try target.name(0)))
    }

    @Test func aWeekWithChangesAndNoCopyNamesTheReason() async throws {
        let (session, backup) = try await started()
        try FileManager.default.removeItem(at: target.url)
        try add("One", to: session)
        try await quietPasses(backup)

        time.pass(days: 6)
        #expect(backup.overdue == nil)
        time.pass(days: 1)
        #expect(backup.overdue == .folderMissing)
    }

    @Test func aMissingFolderWithoutChangesIsNoProblem() async throws {
        let (_, backup) = try await started()
        try FileManager.default.removeItem(at: target.url)

        time.pass(days: 30)

        #expect(backup.overdue == nil)
    }

    @Test func aFolderThatCannotBeWrittenIsTheReason() async throws {
        let (session, backup) = try await started()
        let success = backup.state?.lastSuccess
        try target.setWritable(false)
        time.pass(days: 1)

        try add("One", to: session)
        try await quietPasses(backup)

        #expect(backup.state?.problem == .noPermission)
        #expect(backup.state?.lastSuccess == success)
    }

    @Test func stoppingLeavesTheCopiesAndMakesNoMore() async throws {
        let (session, backup) = try await started()
        let names = try target.names()

        backup.stop()
        time.pass(days: 1)
        try add("One", to: session)
        session.lock()
        await backup.idle()

        #expect(backup.state == nil)
        #expect(try target.names() == names)
        #expect(self.backup(of: session).state == nil)
    }

    @Test func afterAPasswordChangeTheOlderCopiesAreReplacedByANewOne() async throws {
        let (session, backup) = try await started()
        time.pass(days: 1)
        try await session.changeMasterPassword(from: TemporaryVaultFolder.password, to: "battery staple",
                                               kdf: TemporaryVaultFolder.kdf)
        #expect(try await backup.countOldCopies() == 1)

        #expect(try await backup.replaceOldCopies() == 1)

        let names = try target.names()
        #expect(names.count == 1)
        _ = try UnlockedVault.open(Data(contentsOf: target.url.appending(path: names[0])), password: "battery staple")
    }

    @Test func noOlderCopyIsRemovedIfTheNewOneCannotBeMade() async throws {
        let (session, backup) = try await started()
        let names = try target.names()
        time.pass(days: 1)
        try await session.changeMasterPassword(from: TemporaryVaultFolder.password, to: "battery staple",
                                               kdf: TemporaryVaultFolder.kdf)
        try target.setWritable(false)

        await #expect(throws: FolderBackup.Problem.noPermission) { try await backup.replaceOldCopies() }

        #expect(try target.names() == names)
    }

    /// One changed character inside the base64 of a record: still a vault file by its form, but not one that opens.
    private func damageTheVaultFile() throws {
        var text = try String(decoding: vaultFolder.store.load(), as: UTF8.self)
        let longest = try #require(text.matches(of: /[A-Za-z0-9]{16,}/).max { $0.output.count < $1.output.count })
        let index = text.index(longest.range.lowerBound, offsetBy: 8)
        text.replaceSubrange(index...index, with: text[index] == "A" ? "B" : "A")
        try Data(text.utf8).write(to: vaultFolder.store.vaultURL)
        _ = try UnlockedVault.vaultID(in: vaultFolder.store.load())
    }

    private func copy() throws -> Data { try Data(contentsOf: target.url.appending(path: try target.name(0))) }

    @Test func aDamagedVaultFileIsNotCopiedOverAGoodOne() async throws {
        let (session, backup) = try await started()
        try add("One", to: session)
        let good = try copy()
        try damageTheVaultFile()

        try await quietPasses(backup)

        #expect(try copy() == good)
        #expect(backup.state?.problem == .vaultFile)
    }

    @Test func aDamagedVaultFileIsNotCopiedAtLock() async throws {
        let (session, backup) = try await started()
        try add("One", to: session)
        let good = try copy()
        try damageTheVaultFile()
        // As on a full disk, the lock cannot write the vault file anew.
        let directory = vaultFolder.store.directory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }

        session.lock()
        await backup.idle()

        #expect(try copy() == good)
        #expect(backup.state?.problem == .vaultFile)
    }

    private func stall(_ disk: StuckDisk) async throws {
        for _ in 0..<2000 where !disk.wasReached { try await Task.sleep(for: .milliseconds(5)) }
        #expect(disk.wasReached)
    }

    @Test func choosingAFolderThatCannotBeRememberedLeavesTheCopiesGoing() async throws {
        let (session, backup) = try await started()
        let disk = StuckDisk()
        defer { disk.release() }
        backup.beforeRename = disk.wait
        try add("One", to: session)
        backup.copyNow()
        try await stall(disk)

        await #expect(throws: (any Error).self) {
            try await backup.choose(target.url.appending(path: "gone", directoryHint: .isDirectory))
        }
        // Asked for while a copy runs: it comes after that one.
        try add("Two", to: session)
        backup.copyNow()
        disk.release()
        await backup.idle()

        #expect(try holdsTheVault(try target.name(0)))
        #expect(backup.state?.problem == nil)
    }

    /// The disk answers only after the folder was given up.
    @Test func aCopyThatWasGivenUpDoesNotReplaceAnyAndItsWatchdogIsGone() async throws {
        let (session, backup) = try await started()
        let good = try copy()
        let disk = StuckDisk()
        defer { disk.release() }
        backup.beforeRename = disk.wait
        try add("One", to: session)
        backup.copyNow()
        try await stall(disk)
        try await clock.waits(FolderBackup.answerPatience)

        backup.stop()

        #expect(clock.count(FolderBackup.answerPatience) == 0)
        disk.release()
        // The write removes its own file when it has ended.
        for _ in 0..<2000 where try target.names().count > 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try target.names().count == 1)
        #expect(try copy() == good)
    }
}

private final class TemporaryTarget {
    private(set) var url = FileManager.default.temporaryDirectory
        .appending(path: "FolderBackupTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() { try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    deinit {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: url)
    }

    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }

    /// The copy at `index` by name, without a crash if there are fewer.
    func name(_ index: Int) throws -> String {
        let names = try names()
        try #require(index < names.count, "\(names)")
        return names[index]
    }

    func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: url.path)
    }

    func move() throws -> URL {
        let new = url.deletingLastPathComponent().appending(path: url.lastPathComponent + "-moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: url, to: new)
        url = new
        return new
    }
}

@MainActor
private final class MovingTime {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    func pass(days: Int) { now += Double(days) * 86400 }
}

/// Sleeps that end only when the test says their time has passed.
private final class HeldClock: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { held[id] = (duration, continuation) }
                }
            }
        } onCancel: {
            lock.withLock { held.removeValue(forKey: id) }?.1.resume(throwing: CancellationError())
        }
    }

    func count(_ duration: Duration) -> Int { lock.withLock { held.values.count { $0.0 == duration } } }

    /// Returns once something sleeps for `duration`.
    func waits(_ duration: Duration) async throws {
        for _ in 0..<2000 {
            if count(duration) > 0 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("nothing waits for \(duration)")
        throw CancellationError()
    }

    func pass(_ duration: Duration) async throws {
        try await waits(duration)
        let due: [CheckedContinuation<Void, any Error>] = lock.withLock {
            let ids = held.filter { $0.value.0 == duration }.map(\.key)
            return ids.compactMap { held.removeValue(forKey: $0)?.1 }
        }
        due.forEach { $0.resume() }
    }
}

private final class StuckDisk: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0), lock = NSLock()
    private let isStuck: Bool
    private var reached = false, reachedOnMain = false
    /// How many calls go through before the disk is stuck.
    private var passing: Int

    init(isStuck: Bool = true, passing: Int = 0) {
        self.isStuck = isStuck
        self.passing = passing
    }

    var wasReached: Bool { lock.withLock { reached } }
    var wasReachedOnMain: Bool { lock.withLock { reachedOnMain } }

    var wait: @Sendable () -> Void {
        { [self] in
            let passes = lock.withLock {
                if Thread.isMainThread { reachedOnMain = true }
                guard passing == 0 else {
                    passing -= 1
                    return true
                }
                reached = true
                return false
            }
            if isStuck, !passes {
                gate.wait()
                gate.signal()
            }
        }
    }

    func release() { gate.signal() }
}
#endif
