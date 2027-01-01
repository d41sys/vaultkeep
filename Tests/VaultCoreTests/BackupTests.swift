import Foundation
import Testing
@testable import VaultCore

@Suite final class BackupTests {
    static let password = "correct horse"
    static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))

    let store = VaultStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "BackupTests-\(UUID().uuidString)", directoryHint: .isDirectory))

    deinit { try? FileManager.default.removeItem(at: store.directory) }

    private func makeVault() throws -> UnlockedVault {
        try UnlockedVault.create(password: Self.password, kdf: Self.kdf)
    }

    /// A process that is killed while it writes leaves a copy of the vault under the name the system gave it.
    @Test func aSaveDeletesWhatAKilledOneLeftAndNothingElse() throws {
        var store = store
        store.backupInterval = 0
        let vault = try makeVault()
        try store.save(vault)
        try store.save(vault)
        let kept = [store.directory.appending(path: "vault.vaultkeep.copy"),
                    store.backupsURL.appending(path: "vault-copy.vaultkeep.sb"), try #require(store.backups().first)]
        let left = [store.directory.appending(path: "vault.vaultkeep.sb-c0804acf-RXITOW"),
                    store.backupsURL.appending(path: "vault-20250101T000000.000Z.vaultkeep.sb-c0804acf-XBtHx1"),
                    store.directory.appending(path: "last-write.json.sb-c0804acf-Qm3kTz")]
        for url in kept.dropLast() + left { try store.load().write(to: url) }

        try store.save(vault)

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
        #expect(kept.allSatisfy(exists))
        #expect(!left.contains(where: exists))
    }

    private func titles(in backup: VaultStore.Backup) throws -> [String] {
        try UnlockedVault.open(Data(contentsOf: backup.url), password: Self.password).credentials.map(\.title.value)
    }

    @Test func backupsAreListedNewestFirstWithTheTimeTheyWereMade() throws {
        let vault = try makeVault()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try store.datedBackups().isEmpty)
        for (i, title) in ["One", "Two", "Three"].enumerated() {
            vault.add(CredentialDraft(title: title))
            try store.save(vault, now: start.addingTimeInterval(Double(i) * 3600))
        }

        let backups = try store.datedBackups(now: start.addingTimeInterval(7200))

        #expect(backups.map(\.date) == [start.addingTimeInterval(7200), start.addingTimeInterval(3600)])
        #expect(try backups.map { try titles(in: $0).count } == [2, 1])
    }

    @Test func aBackupCanBeMadeAtAnyTimeAndNeverReplacesAnother() throws {
        let vault = try makeVault()
        #expect(try store.makeBackup(of: vault) == nil)
        vault.add(CredentialDraft(title: "One"))
        try store.save(vault)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try #require(try store.makeBackup(of: vault, now: now))
        vault.add(CredentialDraft(title: "Two"))
        try store.save(vault, now: now)
        let second = try #require(try store.makeBackup(of: vault, now: now))

        #expect(try titles(in: first) == ["One"])
        #expect(try titles(in: second) == ["One", "Two"])
        #expect(try store.datedBackups().map(\.url.lastPathComponent)
            == [second.url.lastPathComponent, first.url.lastPathComponent])
    }

    /// The clock can be set back, so that the backups already there look newer than the one being made.
    @Test func theBackupJustMadeIsNeverPrunedAway() throws {
        var store = store
        store.backupLimit = 2
        let vault = try makeVault()
        try store.save(vault)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for hour in [2.0, 3.0] { _ = try store.makeBackup(of: vault, now: now.addingTimeInterval(hour * 3600)) }

        let made = try #require(try store.makeBackup(of: vault, now: now))

        let left = try store.datedBackups().map(\.url.lastPathComponent)
        #expect(left.count == 2 && left.contains(made.url.lastPathComponent))
    }

    @Test func aBackupDatedInTheFutureDoesNotStopNewOnes() throws {
        let vault = try makeVault()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(vault, now: now)
        // The clock is a year ahead, then set right.
        try store.save(vault, now: now.addingTimeInterval(365 * 86400))

        for minutes in [1.0, 2.0, 20.0] { try store.save(vault, now: now.addingTimeInterval(minutes * 60)) }

        #expect(try store.datedBackups(now: now.addingTimeInterval(20 * 60)).map { $0.date.timeIntervalSince(now) / 60 }
            == [20, 1, 365.0 * 1440])
    }

    /// Backups from while the clock was ahead must not crowd out those made since.
    @Test func backupsDatedInTheFutureArePrunedBeforeEarlierOnes() throws {
        var store = store
        store.backupLimit = 3
        let vault = try makeVault()
        try store.save(vault)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for day in [365.0, 366, 367] { _ = try store.makeBackup(of: vault, now: now.addingTimeInterval(day * 86400)) }

        for hour in [1.0, 2.0] { _ = try store.makeBackup(of: vault, now: now.addingTimeInterval(hour * 3600)) }

        #expect(try store.datedBackups(now: now.addingTimeInterval(2 * 3600)).map { $0.date.timeIntervalSince(now) / 3600 }
            == [2, 1, 367.0 * 24])
    }

    @Test func theOpenVaultOpensItsOwnBackupsWithoutAPasswordAlsoAfterAPasswordChange() throws {
        let vault = try makeVault()
        vault.add(CredentialDraft(title: "One"))
        let before = try vault.serialized()
        try vault.changePassword(to: "new password", kdf: Self.kdf)

        #expect(try vault.openCopy(before)?.credentials.map(\.title.value) == ["One"])
    }

    @Test func anotherVaultsFileNeedsItsOwnPassword() throws {
        let other = try makeVault().serialized()

        #expect(try makeVault().openCopy(other) == nil)
    }

    @Test func aDamagedCopyOfTheOpenVaultIsAnError() throws {
        let vault = try makeVault()
        vault.add(CredentialDraft(title: "One"))
        var file = try JSONDecoder().decode(VaultFile.self, from: vault.serialized())
        file.records[0].box[file.records[0].box.count - 1] ^= 1
        let damaged = try JSONEncoder.canonical.encode(file)

        #expect(throws: VaultError.damaged) { try vault.openCopy(damaged) }
        #expect(throws: VaultError.damaged) { try vault.openCopy(Data("junk".utf8)) }
    }

    @Test func aCopiedLoginIsANewLoginWithTheSameValuesAndPasswordHistory() throws {
        let old = try makeVault()
        let draft = CredentialDraft(title: "Mail", urls: ["https://mail.example"], username: "alice", password: "first",
                                    notes: "n", totpSecret: "JBSWY3DPEHPK3PXP",
                                    customFields: [CustomField(name: "pin", value: "1", isSecret: true)],
                                    tags: ["home"], favorite: true)
        let id = old.add(draft).id
        var changed = draft
        changed.password = "second"
        try old.update(id, to: changed)
        var source = try #require(old[id])
        // Set by a device whose clock runs ahead.
        source.password.stamp.millis += 1_000_000_000
        let vault = try makeVault()

        let copy = try #require(vault.add(copying: [source]).first)

        #expect(copy.id != source.id)
        #expect(CredentialDraft(copy) == changed)
        #expect(copy.passwordHistory == source.passwordHistory && copy.passwordHistory.map(\.password) == ["first"])

        // Later changes sort after what was copied, so the history stays in order.
        for password in ["third", "fourth"] {
            var next = changed
            next.password = password
            try vault.update(copy.id, to: next)
        }
        #expect(vault[copy.id]?.passwordHistory.map(\.password) == ["third", "second", "first"])
    }

    @Test func loginsTheVaultStillHasAreToldFromLostOnes() throws {
        let vault = try makeVault()
        let renamed = vault.add(CredentialDraft(title: "Renamed", username: "alice", password: "p"))
        let readded = vault.add(CredentialDraft(title: "Shop", urls: ["shop.example"], username: "bob", password: "p"))
        let lost = vault.add(CredentialDraft(title: "Lost", urls: ["lost.example"], username: "carol", password: "p"))
        let backup = try #require(try vault.openCopy(vault.serialized()))
        try vault.update(renamed.id, to: CredentialDraft(title: "New name", username: "alice2", password: "p"))
        try vault.delete(readded.id)
        vault.add(CredentialDraft(title: "Shop again", urls: ["https://www.shop.example/login"], username: "Bob"))
        try vault.delete(lost.id)

        #expect(vault.stillHas(backup.credentials) == [renamed.id, readded.id])
    }

    /// With neither a website nor a title, only the values can tell.
    @Test func aCopiedBackLoginIsToldFromALostOne() throws {
        let vault = try makeVault()
        let bare = vault.add(CredentialDraft(username: "alice", password: "p"))
        let backup = try #require(try vault.openCopy(vault.serialized()))
        try vault.delete(bare.id)
        #expect(vault.stillHas(backup.credentials).isEmpty)

        vault.add(copying: [try #require(backup[bare.id])])

        #expect(vault.stillHas(backup.credentials) == [bare.id])
    }
}
