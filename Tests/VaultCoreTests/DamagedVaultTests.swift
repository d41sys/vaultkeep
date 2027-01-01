import Foundation
import Synchronization
import Testing
@testable import VaultCore

/// Ways a vault file goes bad while the password stays right.
enum Damage: CaseIterable {
    case junk, empty, cutShort, aChangedLogin, aChangedKeyCheck, aChangedPasswordTag, aChangedGeneratedList
    case aChangedVaultID, formatZero

    func apply(to data: Data) throws -> Data {
        var file = try JSONDecoder().decode(VaultFile.self, from: data)
        switch self {
        case .junk: return Data("not a vault".utf8)
        case .empty: return Data()
        case .cutShort: return data.prefix(data.count / 2)
        case .aChangedLogin: file.records[0].box[file.records[0].box.count - 1] ^= 1
        case .aChangedKeyCheck: file.keyCheck[file.keyCheck.count - 1] ^= 1
        case .aChangedPasswordTag: file.passwordKey.value.tag[0] ^= 1
        case .aChangedVaultID: file.vaultID = UUID()
        case .formatZero: file.format = 0
        // Not sealed with the vault's key.
        case .aChangedGeneratedList: file.generated = Data(repeating: 1, count: 40)
        }
        return try JSONEncoder.canonical.encode(file)
    }
}

private let password = "correct horse"
private let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))

private func makeVault(_ titles: String...) throws -> UnlockedVault {
    let vault = try UnlockedVault.create(password: password, kdf: kdf)
    for title in titles { vault.add(CredentialDraft(title: title)) }
    return vault
}

private func titles(_ data: Data) throws -> [String] {
    try UnlockedVault.open(data, password: password).credentials.map(\.title.value)
}

/// The file a later version of VaultKeep might write: it says so, whatever else it holds.
private let newerFile = Data(#"{"format":3,"whatever":true}"#.utf8)

@Suite struct DamageTests {
    @Test(arguments: Damage.allCases) func aDamagedFileIsNotTakenForAWrongPassword(_ damage: Damage) throws {
        let data = try damage.apply(to: makeVault("One").serialized())

        #expect(throws: VaultError.damaged) { try UnlockedVault.open(data, password: password) }
    }

    @Test func aWrongPasswordIsNotCalledDamage() throws {
        let data = try makeVault("One").serialized()

        #expect(throws: VaultError.wrongPasswordOrCorrupted) { try UnlockedVault.open(data, password: "wrong") }
    }

    /// A key stored for biometric unlock that does not fit is no proof that the file is damaged.
    @Test func aWrongKeyIsNotCalledDamageButABadLoginUnderTheRightKeyIs() throws {
        let vault = try makeVault("One")
        let data = try vault.serialized()

        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(data, vaultKey: makeVault().vaultKeyData)
        }
        #expect(throws: VaultError.damaged) {
            try UnlockedVault.open(Damage.aChangedLogin.apply(to: data), vaultKey: vault.vaultKeyData)
        }
    }

    @Test func aNewerFormatIsToldApartFromDamage() throws {
        #expect(throws: VaultError.unsupportedFormat(3)) { try UnlockedVault.open(newerFile, password: password) }
    }
}

/// A vault folder of its own for each test.
class TemporaryStoreTests {
    var store = VaultStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "DamagedVaultTests-\(UUID().uuidString)", directoryHint: .isDirectory))

    deinit {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: store.directory)
    }

    func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: store.directory.path(percentEncoded: false))
    }

    func keptFiles() throws -> [URL] {
        let folder = store.directory.appending(path: "Kept")
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }
}

/// What happens to the vault file while the vault is open.
@Suite final class SavingOverABadFileTests: TemporaryStoreTests {
    private func kept() throws -> [Data] { try keptFiles().map { try Data(contentsOf: $0) } }

    private func backups() throws -> [Data] {
        try store.backups().map { try Data(contentsOf: $0) }
    }

    /// An open vault with two states saved, so that one backup exists.
    private func savedVault() throws -> UnlockedVault {
        let vault = try makeVault("One")
        try store.save(vault)
        vault.add(CredentialDraft(title: "Two"))
        try store.save(vault)
        return vault
    }

    @Test(arguments: Damage.allCases) func theDamagedFileIsKeptAndReplacedByTheOpenVault(_ damage: Damage) throws {
        let vault = try savedVault()
        let damaged = try damage.apply(to: store.load())
        try damaged.write(to: store.vaultURL)
        let before = try backups()
        var reported: Data?

        try store.save(vault, now: Date().addingTimeInterval(3600)) { reported = try? Data(contentsOf: $0) }

        #expect(try titles(store.load()) == ["One", "Two"])
        #expect(!vault.hasUnsavedChanges)
        #expect(try kept() == [damaged])
        #expect(reported == damaged)
        #expect(try backups() == before)
    }

    enum Place: CaseIterable { case file, record, clock }

    /// Nothing vouches for the counters and the clock: a high one must neither stop the app nor cost a login, at the
    /// limit neither.
    @Test(arguments: [UInt64.max, UInt64.max / 2 + 1, UInt64.max / 2], Place.allCases)
    func aFileWithTheHighestCountersStaysUsable(count: UInt64, place: Place) throws {
        let open = try savedVault()
        var file = try JSONDecoder().decode(VaultFile.self, from: store.load())
        switch place {
        case .file: file.sequence = count
        case .record: file.records[0].sequence = count
        case .clock: file.clock.observe(Stamp(millis: count, counter: .max, node: UUID()))
        }
        let crafted = try JSONEncoder.canonical.encode(file)
        try crafted.write(to: store.vaultURL)

        let direct = try UnlockedVault.open(crafted, password: password)
        direct.add(CredentialDraft(title: "Added at once"))
        #expect(direct.credentials.count == 3)
        open.add(CredentialDraft(title: "In the open vault"))
        try store.save(open)
        for i in 0..<3 {
            let vault = try UnlockedVault.open(store.load(), password: password)
            vault.add(CredentialDraft(title: "Reopened \(i)"))
            try store.save(vault)
            #expect(vault.changes(since: vault.sequence).isEmpty, "no login is numbered above the vault's counter")
        }

        #expect(try titles(store.load()) == ["In the open vault", "One", "Reopened 0", "Reopened 1", "Reopened 2", "Two"])
        #expect(try kept() == [])
    }

    @Test func theKeptCopyIsNeverPruned() throws {
        store.backupLimit = 1
        store.backupInterval = 0
        let vault = try savedVault()
        try Data("junk".utf8).write(to: store.vaultURL)
        try store.save(vault)

        for i in 0..<5 {
            vault.add(CredentialDraft(title: "\(i)"))
            try store.save(vault, now: Date().addingTimeInterval(Double(i) * 3600))
        }

        #expect(try kept() == [Data("junk".utf8)])
        #expect(try store.backups().count == 1)
    }

    @Test func ifTheDamagedFileCannotBeCopiedItStaysAndTheChangesStayUnsaved() throws {
        let vault = try savedVault()
        try Data("junk".utf8).write(to: store.vaultURL)
        // A file where the folder for the copy belongs.
        try Data().write(to: store.directory.appending(path: "Kept"))

        #expect(throws: (any Error).self) { try store.save(vault) }

        #expect(try store.load() == Data("junk".utf8))
        #expect(vault.hasUnsavedChanges)
    }

    @Test func retryingAfterAFailedReplacementKeepsOneCopy() throws {
        let vault = try savedVault()
        try Data("junk".utf8).write(to: store.vaultURL)
        try FileManager.default.createDirectory(at: store.directory.appending(path: "Kept"),
                                                withIntermediateDirectories: false)
        try setWritable(false)

        for _ in 0..<3 { #expect(throws: (any Error).self) { try store.save(vault) } }

        #expect(try store.load() == Data("junk".utf8))
        #expect(try kept() == [Data("junk".utf8)])
        #expect(vault.hasUnsavedChanges)
        try setWritable(true)
        try store.save(vault)
        #expect(try titles(store.load()) == ["One", "Two"])
    }

    @Test func aNewerFileIsNeverReplaced() throws {
        let vault = try savedVault()
        try newerFile.write(to: store.vaultURL)

        #expect(throws: VaultError.unsupportedFormat(3)) { try store.save(vault) }
        #expect(throws: VaultError.unsupportedFormat(3)) { try store.makeBackup(of: vault) }
        #expect(throws: VaultError.unsupportedFormat(3)) { try store.replaceVault(with: vault) }

        #expect(try store.load() == newerFile)
        #expect(try kept() == [])
    }

    @Test func backupsOfADifferentVaultDoNotDelayTheFirstOfThisOne() throws {
        _ = try savedVault()
        try FileManager.default.removeItem(at: store.vaultURL)
        let vault = try makeVault("Mine")
        try store.save(vault)
        let before = try backups().count

        vault.add(CredentialDraft(title: "Also mine"))
        try store.save(vault)

        #expect(try backups().count == before + 1)
    }

    @Test func anotherVaultsFileIsNotReplacedBySaving() throws {
        let vault = try savedVault()
        let other = try makeVault("Theirs").serialized()
        try other.write(to: store.vaultURL)

        #expect(throws: VaultError.otherVault) { try store.save(vault) }

        #expect(try store.load() == other)
        #expect(vault.hasUnsavedChanges, "nothing of this vault is in the file any more")
    }

    @Test func aMissingFileIsWrittenAgain() throws {
        let vault = try savedVault()
        try FileManager.default.removeItem(at: store.vaultURL)

        try store.save(vault)

        #expect(try titles(store.load()) == ["One", "Two"])
    }

    @Test(arguments: Damage.allCases) func aDamagedFileNeverPushesOutABackup(_ damage: Damage) throws {
        store.backupLimit = 1
        let vault = try savedVault()
        let before = try backups()
        try damage.apply(to: store.load()).write(to: store.vaultURL)

        #expect(throws: VaultError.damaged) { try store.makeBackup(of: vault) }

        #expect(try backups() == before)
    }

    @Test func backupsOfADifferentVaultAreNeverPruned() throws {
        store.backupLimit = 2
        store.backupInterval = 0
        let theirs = try savedVault()
        let theirBackup = try #require(try store.backups().first)
        // A file nobody can tell the vault of.
        let unreadable = store.backupsURL.appending(path: "vault-20000101T000000.000Z.vaultkeep")
        try Data("junk".utf8).write(to: unreadable)
        try FileManager.default.removeItem(at: store.vaultURL)

        let vault = try makeVault()
        for i in 0..<5 {
            vault.add(CredentialDraft(title: "\(i)"))
            try store.save(vault, now: Date().addingTimeInterval(Double(i + 1) * 3600))
        }

        let left = try store.backups().map(\.lastPathComponent)
        #expect(left.contains(theirBackup.lastPathComponent))
        #expect(left.contains(unreadable.lastPathComponent))
        #expect(left.count == 4)
        #expect(theirs.vaultID != vault.vaultID)
    }
}

/// Replacing the vault file with a backup.
@Suite final class ReplacingTheVaultTests: TemporaryStoreTests {
    private func kept() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: keptFiles().map {
            (String($0.lastPathComponent.prefix { $0 != "-" }), try Data(contentsOf: $0))
        })
    }

    /// A vault file with "Old" and "New", and a backup of it from when it had only "Old", opened.
    private func fileAndOpenedBackup() throws -> (current: Data, backup: UnlockedVault) {
        let vault = try makeVault("Old")
        try store.save(vault)
        let made = try #require(try store.makeBackup(of: vault))
        vault.add(CredentialDraft(title: "New"))
        try store.save(vault)
        return (try store.load(), try UnlockedVault.open(Data(contentsOf: made.url), password: password))
    }

    @Test func theCurrentFileIsKeptAndListedAndNeverPruned() throws {
        let (current, backup) = try fileAndOpenedBackup()
        store.backupLimit = 1
        store.backupInterval = 0

        try store.replaceVault(with: backup)

        #expect(try titles(store.load()) == ["Old"])
        #expect(!backup.hasUnsavedChanges)
        #expect(try kept() == ["replaced": current])
        for i in 0..<3 {
            backup.add(CredentialDraft(title: "\(i)"))
            try store.save(backup, now: Date().addingTimeInterval(Double(i) * 3600))
        }
        #expect(try kept() == ["replaced": current])
        #expect(try store.datedBackups().contains { try Data(contentsOf: $0.url) == current })
    }

    @Test(arguments: [true, false]) func aDamagedCurrentFileIsKeptButNotOfferedAsABackup(contentsOnly: Bool) throws {
        let (current, backup) = try fileAndOpenedBackup()
        // Damage that only the password shows is known to the caller alone.
        let damaged = contentsOnly ? try Damage.aChangedLogin.apply(to: current) : Data("junk".utf8)
        try damaged.write(to: store.vaultURL)

        try store.replaceVault(with: backup, currentIsDamaged: contentsOnly)

        #expect(try titles(store.load()) == ["Old"])
        #expect(try kept() == ["damaged": damaged])
        #expect(try !store.datedBackups().contains { try Data(contentsOf: $0.url) == damaged })
    }

    @Test func aMissingFileIsWritten() throws {
        let (_, backup) = try fileAndOpenedBackup()
        try FileManager.default.removeItem(at: store.vaultURL)

        try store.replaceVault(with: backup)

        #expect(try titles(store.load()) == ["Old"])
        #expect(try kept() == [:])
    }

    @Test func ifTheCurrentFileCannotBeCopiedNothingIsReplaced() throws {
        let (current, backup) = try fileAndOpenedBackup()
        try Data().write(to: store.directory.appending(path: "Kept"))

        #expect(throws: (any Error).self) { try store.replaceVault(with: backup) }

        #expect(try store.load() == current)
    }

    @Test func anInterruptionBeforeTheWriteLeavesTheOldFile() throws {
        struct Interrupted: Error {}
        let (current, backup) = try fileAndOpenedBackup()

        #expect(throws: Interrupted.self) {
            try store.replaceVault(with: backup) { throw Interrupted() }
        }

        #expect(try store.load() == current)
        #expect(try kept() == ["replaced": current])
    }

    @Test func aFailedWriteLeavesTheOldFile() throws {
        let (current, backup) = try fileAndOpenedBackup()
        try FileManager.default.createDirectory(at: store.directory.appending(path: "Kept"),
                                                withIntermediateDirectories: false)
        try setWritable(false)

        #expect(throws: (any Error).self) { try store.replaceVault(with: backup) }

        #expect(try store.load() == current)
    }

    /// What a reader sees at any moment is what an interruption at that moment would leave behind.
    @Test func theFileIsAtEveryMomentTheOldOrTheNewOneComplete() throws {
        let small = try makeVault("One")
        let large = try #require(try small.openCopy(small.serialized()))
        for i in 0..<300 { large.add(CredentialDraft(title: "\(i)", notes: String(repeating: "x", count: 2000))) }
        try store.save(small)
        let (store, key) = (store, small.vaultKeyData)
        let seen = Mutex(Set<Int>()), done = Mutex(false)
        let failure = Mutex<(any Error)?>(nil), finished = DispatchSemaphore(value: 0)
        // Not a task: the tests keep Swift's few task threads busy, and a task might not run before the deadline.
        Thread.detachNewThread {
            defer { finished.signal() }
            do {
                while !done.withLock({ $0 }) {
                    let count = try UnlockedVault.open(store.load(), vaultKey: key).credentials.count
                    seen.withLock { _ = $0.insert(count) }
                }
            } catch {
                failure.withLock { $0 = error }
            }
        }

        // Goes on until the reader has seen both files, so that it cannot pass by reading nothing.
        let deadline = ContinuousClock.now + .seconds(10)
        var i = 0
        while i < 40 || (seen.withLock { $0.count } < 2 && .now < deadline) {
            try store.replaceVault(with: i.isMultiple(of: 2) ? large : small)
            i += 1
        }
        done.withLock { $0 = true }

        finished.wait()
        if let error = failure.withLock({ $0 }) { throw error }
        #expect(seen.withLock { $0 } == [1, 301])
    }

    /// Whatever number a peer was told, every restored login is above it, also after the clock was set back.
    @Test(arguments: [1_800_000_000.0, 0]) func restoredLoginsAreNumberedAboveEveryMarker(now: TimeInterval) throws {
        let (_, backup) = try fileAndOpenedBackup()
        let marker = try UnlockedVault.open(store.load(), password: password).sequence
        let counter = backup.sequence

        try store.replaceVault(with: backup, now: Date(timeIntervalSince1970: now))

        let restored = try UnlockedVault.open(store.load(), password: password)
        let floor = max(UInt64(now * 1000), counter, marker)
        #expect(restored.changes(since: floor).map(\.title.value) == ["Old"])
        #expect(restored.sequence == floor + 1)
    }

    /// Nothing vouches for the numbers in clear, and counting on from the highest there is would stop the app.
    @Test(arguments: [
        (.max, 0, 0), (.max / 2, 0, 0), (1, 4_000_000_000_000, .max), (1, .max, .max), (1, .max / 2, .max),
    ] as [(UInt64, UInt64, UInt32)]) func theHighestNumbersInTheReplacedFileDoNotStopTheApp(count: UInt64, millis: UInt64, counter: UInt32) throws {
        let (current, backup) = try fileAndOpenedBackup()
        var file = try JSONDecoder().decode(VaultFile.self, from: current)
        var clock = HybridClock()
        clock.observe(Stamp(millis: millis, counter: counter, node: UUID()))
        file.clock = clock
        file.sequence = count
        let crafted = try JSONEncoder.canonical.encode(file)
        try crafted.write(to: store.vaultURL)

        try store.replaceVault(with: backup)
        backup.add(CredentialDraft(title: "At once"))
        try store.save(backup)
        for i in 0..<3 {
            let vault = try UnlockedVault.open(store.load(), password: password)
            vault.add(CredentialDraft(title: "Later \(i)"))
            try store.save(vault)
        }

        #expect(try titles(store.load()) == ["At once", "Later 0", "Later 1", "Later 2", "Old"])
        #expect(try kept() == ["replaced": crafted])
    }

    /// They are only in the vault file: no other device has them.
    @Test(arguments: [nil, Damage.aChangedLogin, .aChangedVaultID]) func generatedPasswordsOfBothFilesStay(_ damage: Damage?) throws {
        let vault = try makeVault("One")
        try store.save(vault, adding: ("in both", ""))
        let made = try #require(try store.makeBackup(of: vault))
        try store.save(vault, adding: ("newer", ""))
        if let damage { try damage.apply(to: store.load()).write(to: store.vaultURL) }

        try store.replaceVault(with: UnlockedVault.open(Data(contentsOf: made.url), password: password))

        let restored = try UnlockedVault.open(store.load(), password: password)
        #expect(restored.generatedPasswords.map(\.password) == ["newer", "in both"])
        #expect(try kept().keys.first == (damage == nil ? "replaced" : "damaged"))
    }

    /// A device whose clock is ahead leaves stamps from the future. An edit after the restore still has to win there.
    @Test func editsAfterTheRestoreAreLaterThanAnyInTheReplacedFile() throws {
        let (_, backup) = try fileAndOpenedBackup()
        let current = try UnlockedVault.open(store.load(), password: password)
        var login = try #require(current.credentials.first { $0.title.value == "Old" })
        login.username = Versioned(value: "from the future",
                                   stamp: Stamp(millis: 4_000_000_000_000, counter: 0, node: UUID()))
        current.merge([login])
        try store.save(current)

        try store.replaceVault(with: backup)
        var draft = CredentialDraft(try #require(backup[login.id]))
        draft.username = "after the restore"
        try backup.update(login.id, to: draft)

        current.merge(backup.changes(since: 0))
        #expect(current[login.id]?.username.value == "after the restore")
    }

    @Test func theNewestBackupThatOpensIsFound() throws {
        let vault = try makeVault("Good")
        try store.save(vault)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let good = try #require(try store.makeBackup(of: vault, now: start))
        try vault.changePassword(to: "other", kdf: kdf)
        try store.save(vault, now: start)
        let underOtherPassword = try #require(try store.makeBackup(of: vault, now: start.addingTimeInterval(60)))
        let damaged = store.backupsURL.appending(path: "vault-20300101T000000.000Z.vaultkeep")
        try Data("junk".utf8).write(to: damaged)

        let backups = try store.datedBackups(now: Date(timeIntervalSince1970: 2_000_000_000))
        #expect(backups.first?.url.lastPathComponent == damaged.lastPathComponent)
        let (found, opened) = try UnlockedVault.openFirst(of: backups, password: password)

        #expect(found.url.lastPathComponent == good.url.lastPathComponent)
        #expect(opened.credentials.map(\.title.value) == ["Good"])
        #expect(try UnlockedVault.openFirst(of: backups, password: "other").0.url.lastPathComponent
            == underOtherPassword.url.lastPathComponent)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.openFirst(of: backups, password: "wrong")
        }
        #expect(throws: VaultError.damaged) { try UnlockedVault.openFirst(of: [backups[0]], password: password) }
    }
}
