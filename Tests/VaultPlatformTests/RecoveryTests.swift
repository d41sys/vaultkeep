import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// Damage to a vault file, some of which shows only with the password or in the open vault.
enum FileDamage: CaseIterable {
    case junk, cutShort, formatZero, aChangedLogin, aChangedVaultID, impossibleKeySettings

    static let withoutPassword: [FileDamage] = [.junk, .cutShort, .formatZero]

    func apply(to data: Data) throws -> Data {
        var file = try JSONDecoder().decode(VaultFile.self, from: data)
        switch self {
        case .junk: return Data("not a vault".utf8)
        case .cutShort: return data.prefix(data.count / 2)
        case .formatZero: file.format = 0
        case .aChangedLogin: file.records[0].box[file.records[0].box.count - 1] ^= 1
        case .aChangedVaultID: file.vaultID = UUID()
        case .impossibleKeySettings: file.passwordKey.value.kdf.iterations = 0
        }
        return try JSONEncoder.canonical.encode(file)
    }
}

private let newerFile = Data(#"{"format":3,"vaultID":"A"}"#.utf8)

extension VaultSession {
    var recovery: Recovery? {
        if case .recovery(let problem) = state { problem } else { nil }
    }

    var hasNoVault: Bool {
        if case .noVault = state { true } else { false }
    }
}

extension TemporaryVaultFolder {
    /// A backup holding "Example", and a vault file holding "Example" and "Newer".
    func saveExampleVaultWithBackup() throws {
        try saveExampleVault()
        let vault = try UnlockedVault.open(store.load(), password: Self.password)
        _ = try store.makeBackup(of: vault)
        vault.add(CredentialDraft(title: "Newer", username: "bob", password: "secret"))
        try store.save(vault)
    }

    func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(store.load(), password: Self.password).credentials.map(\.title.value)
    }

    func damage(_ damage: FileDamage) throws {
        try damage.apply(to: store.load()).write(to: store.vaultURL)
    }

    /// The file is there, but reading it fails.
    func makeVaultFileUnreadable() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0],
                                              ofItemAtPath: store.vaultURL.path(percentEncoded: false))
    }

    func removeVaultFile() throws {
        try FileManager.default.removeItem(at: store.vaultURL)
    }

    var keptFiles: [Data] {
        get throws {
            let folder = store.directory.appending(path: "Kept")
            guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .map { try Data(contentsOf: $0) }
        }
    }
}

/// No vault in memory.
@MainActor
@Suite struct RecoveryTests {
    let folder = TemporaryVaultFolder()

    /// Nothing but choosing a backup may follow: no new vault, and none joined over the old one.
    private func expectNoNewVault(_ session: VaultSession) async throws {
        let before = folder.store.exists ? try folder.store.load() : nil
        await #expect(throws: VaultSession.SessionError.vaultExists) {
            try await session.createVault(password: "new password", enableBiometrics: false, kdf: TemporaryVaultFolder.kdf)
        }
        let other = try UnlockedVault.create(password: "new password", kdf: TemporaryVaultFolder.kdf)
        #expect(throws: VaultSession.SessionError.vaultExists) {
            try session.adoptJoinedVault(other, lockCountAtStart: session.lockCount)
        }
        #expect((folder.store.exists ? try folder.store.load() : nil) == before)
    }

    @Test(arguments: FileDamage.withoutPassword)
    func aFileThatDoesNotDecodeShowsRecoveryAlsoAfterARestart(_ damage: FileDamage) async throws {
        try folder.saveExampleVaultWithBackup()
        try folder.damage(damage)
        let damaged = try folder.store.load()

        for session in [folder.session(), folder.session()] {
            #expect(session.recovery == .damaged)
            try await expectNoNewVault(session)
        }
        #expect(try folder.store.load() == damaged)
        #expect(try folder.keptFiles == [])
    }

    @Test func damageThatOnlyThePasswordShowsIsStillKnownAfterARestart() async throws {
        try folder.saveExampleVaultWithBackup()
        let good = try folder.store.load()
        try folder.damage(.aChangedLogin)
        let session = folder.session()
        #expect(session.isLocked)

        await #expect(throws: VaultError.damaged) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }

        #expect(session.recovery == .damaged)
        let restarted = folder.session()
        #expect(restarted.recovery == .damaged)
        try await expectNoNewVault(restarted)

        // The user put a good file back, e.g. from Time Machine.
        try good.write(to: folder.store.vaultURL)
        try restarted.reloadFromDisk()
        #expect(restarted.isLocked)
        try await restarted.unlock(password: TemporaryVaultFolder.password)
        #expect(restarted.vault?.credentials.count == 2)
    }

    /// Recovery must not wait for a restart when the settings still give this process their old values.
    @Test func damageIsKnownAtOnceAlsoWhenTheSettingsAreSlow() async throws {
        try folder.saveExampleVaultWithBackup()
        try folder.damage(.aChangedLogin)
        let session = VaultSession(store: folder.store, biometrics: InMemoryBiometricKeys(),
                                   defaults: StaleDefaults(),
                                   publishesAutoFillIdentities: false, observesSystemEvents: false)

        await #expect(throws: VaultError.damaged) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }

        #expect(session.recovery == .damaged)
        try await expectNoNewVault(session)
    }

    @Test func aWrongPasswordChangesNothing() async throws {
        try folder.saveExampleVaultWithBackup()
        let file = try folder.store.load()
        let session = folder.session()

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) { try await session.unlock(password: "wrong") }

        #expect(session.isLocked)
        #expect(folder.session().isLocked)
        #expect(try folder.store.load() == file)
        #expect(try folder.keptFiles == [])
        #expect(session.offersBackup)
        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(!session.offersBackup)
    }

    @Test func aNewerFileIsNeverReplaced() async throws {
        try folder.saveExampleVaultWithBackup()
        try newerFile.write(to: folder.store.vaultURL)
        let session = folder.session()
        #expect(session.isLocked)

        await #expect(throws: VaultError.unsupportedFormat(3)) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }
        #expect(session.isLocked)
        try await expectNoNewVault(session)

        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)
        #expect(throws: VaultError.unsupportedFormat(3)) { try session.replaceVaultWithOpenedBackup() }
        #expect(try folder.store.load() == newerFile)
    }

    @Test func aMissingFileWithBackupsShowsRecoveryAlsoAfterARestart() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        try folder.removeVaultFile()

        try session.reloadFromDisk()

        for session in [session, folder.session()] {
            #expect(session.recovery == .missing)
            try await expectNoNewVault(session)
        }
        #expect(!folder.store.exists)
    }

    /// Without a backup there is nothing to lead the user to.
    @Test func aMissingFileWithoutBackupsIsNoVault() throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try folder.removeVaultFile()

        try session.reloadFromDisk()

        #expect(session.hasNoVault)
    }

    @Test func unlockingAfterTheFileWasRemovedLeadsToRecovery() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        try folder.removeVaultFile()

        await #expect(throws: VaultSession.SessionError.needsRecovery) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }

        #expect(session.recovery == .missing)
    }

    @Test func aFileThatCannotBeReadOffersABackup() async throws {
        try folder.saveExampleVaultWithBackup()
        try folder.makeVaultFileUnreadable()
        let session = folder.session()

        await #expect(throws: (any Error).self) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }

        #expect(session.isLocked)
        #expect(session.offersBackup)
    }

    /// Nobody typed a password, so none can be wrong: the user is asked for it, and it shows the damage.
    @Test func aStoredKeyThatDoesNotFitTheFileAsksForThePassword() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        try session.enableBiometrics()
        session.lock()
        var file = try JSONDecoder().decode(VaultFile.self, from: folder.store.load())
        file.keyCheck[file.keyCheck.count - 1] ^= 1
        try JSONEncoder.canonical.encode(file).write(to: folder.store.vaultURL)

        await #expect(throws: BiometricError.keyDoesNotFit) { try await session.unlockWithBiometrics(reason: "Test") }
        #expect(session.isLocked)
        await #expect(throws: VaultError.damaged) {
            try await session.unlock(password: TemporaryVaultFolder.password)
        }
        #expect(session.recovery == .damaged)
    }

    /// The user agreed to replace the file whose date was shown, not one that was saved since.
    @Test func aFileThatChangedWhileTheBackupWasOpenIsNotReplacedUnseen() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)
        let shown = session.openedBackup?.currentFileDate
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        other.add(CredentialDraft(title: "Saved meanwhile"))
        try folder.store.save(other)

        #expect(throws: VaultSession.SessionError.fileChanged) { try session.replaceVaultWithOpenedBackup() }

        #expect(try folder.titlesOnDisk().contains("Saved meanwhile"))
        #expect(try folder.keptFiles == [])
        #expect(try #require(session.openedBackup?.currentFileDate) != shown)
        try session.replaceVaultWithOpenedBackup()
        #expect(try folder.titlesOnDisk() == ["Example"])
    }

    enum Start: CaseIterable { case junk, aChangedLogin, missing, wrongPassword, impossibleKeySettings }

    @Test(arguments: Start.allCases)
    func aBackupIsOnlyReadUntilTheUserConfirmsAndThenBecomesTheVault(_ start: Start) async throws {
        try folder.saveExampleVaultWithBackup()
        switch start {
        case .junk: try folder.damage(.junk)
        case .aChangedLogin: try folder.damage(.aChangedLogin)
        case .missing: try folder.removeVaultFile()
        case .impossibleKeySettings: try folder.damage(.impossibleKeySettings)
        case .wrongPassword: break
        }
        let session = folder.session()
        if [.aChangedLogin, .wrongPassword, .impossibleKeySettings].contains(start) {
            await #expect(throws: (any Error).self) {
                try await session.unlock(password: start == .wrongPassword ? "wrong" : TemporaryVaultFolder.password)
            }
        }
        #expect(session.recovery != nil || session.offersBackup, "the user is led to a backup")
        let current = folder.store.exists ? try folder.store.load() : nil
        let backup = try #require(try folder.store.datedBackups().first)

        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)

        let opened = try #require(session.openedBackup)
        #expect(opened.logins.map(\.title.value) == ["Example"])
        #expect(opened.date == backup.date)
        #expect((opened.currentFileDate != nil) == (start != .missing))
        #expect(session.vault == nil)
        #expect((folder.store.exists ? try folder.store.load() : nil) == current)

        try session.replaceVaultWithOpenedBackup()

        #expect(session.openedBackup == nil)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
        #expect(try folder.titlesOnDisk() == ["Example"])
        #expect(try folder.keptFiles == (current.map { [$0] } ?? []))
        #expect(folder.session().isLocked)
    }

    /// A backup made while the clock was ahead is older than the ones made since it was set right.
    @Test func theNewestBackupIsNotOneDatedInTheFuture() async throws {
        try folder.saveExampleVault()
        let vault = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        _ = try folder.store.makeBackup(of: vault, now: .now.addingTimeInterval(86400))
        vault.add(CredentialDraft(title: "Newer", username: "bob", password: "secret"))
        try folder.store.save(vault)
        _ = try folder.store.makeBackup(of: vault)
        try folder.removeVaultFile()
        let session = folder.session()

        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)

        #expect(session.openedBackup?.logins.map(\.title.value) == ["Example", "Newer"])
    }

    @Test func aBackupThatDoesNotOpenIsNotOpened() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        let backup = try #require(try folder.store.datedBackups().first)

        await #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try await session.openBackupToRecover(backup, password: "wrong")
        }
        #expect(session.openedBackup == nil)
        #expect(throws: VaultSession.SessionError.locked) { try session.replaceVaultWithOpenedBackup() }
    }

    @Test(arguments: [Lock.automatic, .byTheUser]) func lockingPutsAnOpenedBackupAway(_ lock: Lock) async throws {
        try folder.saveExampleVaultWithBackup()
        let file = try folder.store.load()
        let session = folder.session()
        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)

        try lock.perform(on: session)

        #expect(session.openedBackup == nil)
        #expect(throws: VaultSession.SessionError.locked) { try session.replaceVaultWithOpenedBackup() }
        #expect(try folder.store.load() == file)
    }

    @Test func anOpenedBackupIsPutAwayWhenIdle() async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        session.autoLockInterval = .milliseconds(20)

        try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)

        // Counted in turns: on a busy machine a deadline can pass before the lock has had one on the main actor.
        for _ in 0..<1000 where session.openedBackup != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.openedBackup == nil)
    }

    /// The screen said "damaged", but by now the file is a good one.
    @Test func aFilePutRightWhileABackupIsOpeningIsNotOfferedForReplacement() async throws {
        try folder.saveExampleVaultWithBackup()
        let good = try folder.store.load()
        try folder.damage(.junk)
        let session = folder.session()
        #expect(session.recovery == .damaged)
        try good.write(to: folder.store.vaultURL)

        await #expect(throws: VaultSession.SessionError.fileChanged) {
            try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)
        }

        #expect(session.openedBackup == nil)
        #expect(session.isLocked)
    }

    /// Otherwise the backup would be open behind the lock screen, for anyone to look at.
    @Test(arguments: [true, false])
    func lockingOrClosingWhileABackupIsOpeningWins(byLocking: Bool) async throws {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()

        let result = await interrupt({
            try await session.openBackupToRecover(nil, password: TemporaryVaultFolder.password)
        }, with: { byLocking ? session.lock() : session.closeBackup() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.openedBackup == nil)
    }
}

/// The vault is open while something else damages or removes its file.
@MainActor
@Suite struct RepairTests {
    let folder = TemporaryVaultFolder()

    private func unlockedSession() async throws -> VaultSession {
        try folder.saveExampleVaultWithBackup()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    /// The moments at which the open vault makes sure of its file.
    enum Moment: CaseIterable { case lock, userLock, confirmedLock, comingForward, quitting, saving }

    private func pass(_ moment: Moment, _ session: VaultSession) throws {
        switch moment {
        case .lock: session.lock()
        case .userLock: try session.lockAfterSaving()
        case .confirmedLock: session.lockDiscardingChanges()
        case .comingForward: try session.reloadFromDisk()
        case .quitting: try session.ensureSaved()
        case .saving: try session.save()
        }
    }

    @Test(arguments: Moment.allCases, FileDamage.allCases)
    func aDamagedFileIsKeptAndTheOpenVaultWrittenInItsPlace(_ moment: Moment, _ damage: FileDamage) async throws {
        let session = try await unlockedSession()
        try folder.damage(damage)
        let damaged = try folder.store.load()

        try pass(moment, session)

        #expect(try folder.titlesOnDisk() == ["Example", "Newer"])
        #expect(try folder.keptFiles == [damaged])
        #expect(session.failedSave == nil)
        #expect(session.lostChanges == nil)
        let name = try #require(session.keptDamagedCopy)
        #expect(folder.session().keptDamagedCopy == name)
        session.dismissKeptDamagedCopy()
        #expect(folder.session().keptDamagedCopy == nil)
    }

    @Test(arguments: Moment.allCases) func aMissingFileIsWrittenAgain(_ moment: Moment) async throws {
        let session = try await unlockedSession()
        try folder.removeVaultFile()

        try pass(moment, session)

        #expect(try folder.titlesOnDisk() == ["Example", "Newer"])
        #expect(session.keptDamagedCopy == nil)
    }

    /// Without this the app would offer to create a vault over the logins the user just had.
    @Test func aFileRemovedFromANewVaultIsWrittenAgainWhenItLocks() async throws {
        let session = folder.session()
        try await session.createVault(password: TemporaryVaultFolder.password, enableBiometrics: false,
                                      kdf: TemporaryVaultFolder.kdf)
        try folder.removeVaultFile()

        session.lock()

        #expect(session.isLocked)
        #expect(try folder.titlesOnDisk() == [])
    }

    @Test(arguments: [FileDamage.junk, .aChangedLogin, nil])
    func aFileThatCannotBePutRightWarnsBeforeTheVaultLeavesMemory(_ damage: FileDamage?) async throws {
        let session = try await unlockedSession()
        if let damage { try folder.damage(damage) } else { try folder.removeVaultFile() }
        // Kept can be written, the vault's own folder cannot, not even for the file it locks while saving.
        try FileManager.default.createDirectory(at: folder.store.directory.appending(path: "Kept"),
                                                withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: folder.store.directory.appending(path: "vault.lock"))
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.ensureSaved() }
        #expect(throws: (any Error).self) { try session.lockAfterSaving() }

        #expect(session.vault != nil)
        #expect(session.failedSave != nil)
        try folder.setWritable(true)
        try session.lockAfterSaving()
        #expect(try folder.titlesOnDisk() == ["Example", "Newer"])
        #expect(try folder.keptFiles.count == (damage == nil ? 0 : 1))
    }

    /// An automatic lock cannot wait until the file can be written.
    @Test(arguments: [FileDamage.junk, .aChangedLogin, nil])
    func aFileThatCannotBePutRightShowsRecoveryOnceLocked(_ damage: FileDamage?) async throws {
        let session = try await unlockedSession()
        if let damage { try folder.damage(damage) } else { try folder.removeVaultFile() }
        try folder.setWritable(false)

        session.lock()

        let expected: VaultSession.Recovery = damage == nil ? .missing : .damaged
        #expect(session.recovery == expected)
        #expect(folder.session().recovery == expected)
        #expect(session.lostChanges != nil)
    }

    enum Gone: CaseIterable { case damaged, missing, anotherVaults, unreadable, unreadableWithItsLock }

    /// What was saved long ago is then lost as well, unless a backup has it.
    @Test(arguments: Gone.allCases, [true, false])
    func ifTheFileNoLongerHoldsTheVaultTheWarningCountsFromTheNewestBackup(_ gone: Gone, hasBackup: Bool) async throws {
        let session = try await unlockedSession()
        let backup = try #require(try folder.store.datedBackups().first)
        let lastSaved = try UnlockedVault.open(Data(contentsOf: backup.url), password: TemporaryVaultFolder.password)
            .credentials.first?.lastModified.date
        if !hasBackup { try FileManager.default.removeItem(at: folder.store.backupsURL) }
        switch gone {
        case .damaged: try folder.damage(.junk)
        case .missing: try folder.removeVaultFile()
        case .anotherVaults:
            try UnlockedVault.create(password: "other", kdf: TemporaryVaultFolder.kdf).serialized()
                .write(to: folder.store.vaultURL)
        case .unreadable: try folder.makeVaultFileUnreadable()
        case .unreadableWithItsLock:
            try folder.makeVaultFileUnreadable()
            try FileManager.default.setAttributes(
                [.posixPermissions: 0],
                ofItemAtPath: folder.store.directory.appending(path: "vault.lock").path(percentEncoded: false))
        }
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.lockAfterSaving() }

        #expect(try #require(session.failedSave).savedUntil == (hasBackup ? lastSaved : nil))
        session.lock()
        #expect(session.vault == nil)
        #expect(try #require(session.lostChanges).since == (hasBackup ? lastSaved : nil))
    }

    /// A device whose clock was ahead dates its changes in the future, which says nothing about what a backup has.
    @Test func aChangeFromTheFutureDoesNotShortenTheWarning() async throws {
        try folder.saveExampleVault()
        let vault = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        var login = try #require(vault.credentials.first)
        login.username = Versioned(value: "x", stamp: Stamp(millis: 4_000_000_000_000, counter: 0, node: UUID()))
        vault.merge([login])
        try folder.store.save(vault)
        let backup = try #require(try folder.store.makeBackup(of: vault))
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        try folder.removeVaultFile()
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.ensureSaved() }

        #expect(try #require(session.failedSave).savedUntil == backup.date)
    }

    /// Sync tries to save again on every revision.
    @Test func retryingOverAFileWithACounterNoVaultReachesIsNotAChange() async throws {
        let session = try await unlockedSession()
        var file = try JSONDecoder().decode(VaultFile.self, from: folder.store.load())
        file.sequence = .max
        try JSONEncoder.canonical.encode(file).write(to: folder.store.vaultURL)
        try folder.setWritable(false)
        try session.add(CredentialDraft(title: "Unsaved"))
        #expect(session.failedSave != nil)
        let revision = session.revision

        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(5))
            #expect(throws: (any Error).self) { try session.save() }
        }

        #expect(session.revision == revision)
    }

    /// The file on disk was exchanged for another vault's: what is in memory is then nowhere else.
    @Test func anotherVaultsFileIsLeftAloneAndLockingWarnsFirst() async throws {
        let session = try await unlockedSession()
        let other = try UnlockedVault.create(password: "other", kdf: TemporaryVaultFolder.kdf).serialized()
        try other.write(to: folder.store.vaultURL)

        #expect(throws: VaultError.otherVault) { try session.lockAfterSaving() }

        #expect(session.vault != nil)
        #expect(session.failedSave != nil)
        session.lock()
        #expect(session.isLocked)
        #expect(session.lostChanges != nil)
        #expect(try folder.store.load() == other)
        #expect(try folder.keptFiles == [])
    }

    @Test(arguments: Moment.allCases.filter { $0 != .saving }) func aNewerFileIsLeftAlone(_ moment: Moment) async throws {
        let session = try await unlockedSession()
        try newerFile.write(to: folder.store.vaultURL)

        try? pass(moment, session)

        #expect(try folder.store.load() == newerFile)
        #expect(try folder.keptFiles == [])
    }
}
