#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import VaultCore

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func posixMode(of url: URL) throws -> mode_t {
    var st = stat()
    let path = url.path(percentEncoded: false)
    guard lstat(path, &st) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return st.st_mode & 0o777
}

@Suite struct VaultStoreHardeningTests {
    private func tempStore() -> VaultStore {
        VaultStore(directory: FileManager.default.temporaryDirectory.appending(path: "vaultkeep-hardening-\(UUID().uuidString)"))
    }

    @Test func enforces0700DirectoriesAnd0600FilesOnCreateAndPreExisting() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        // Pre-create loose directories and a loose vault file to verify existing permissions are hardened.
        let fm = FileManager.default
        try fm.createDirectory(at: store.backupsURL, withIntermediateDirectories: true)
        #expect(chmod(store.directory.path(percentEncoded: false), 0o755) == 0)
        #expect(chmod(store.backupsURL.path(percentEncoded: false), 0o755) == 0)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.add(CredentialDraft(title: "Mail", username: "a@example.com", password: "s1"))
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(vault, now: t0)

        #expect(try posixMode(of: store.directory) == 0o700)
        #expect(try posixMode(of: store.vaultURL) == 0o600)
        #expect(try posixMode(of: store.lockURL) == 0o600)

        // Loosen again and trigger backup creation + overwrite.
        #expect(chmod(store.directory.path(percentEncoded: false), 0o755) == 0)
        #expect(chmod(store.backupsURL.path(percentEncoded: false), 0o755) == 0)
        #expect(chmod(store.vaultURL.path(percentEncoded: false), 0o644) == 0)

        vault.add(CredentialDraft(title: "Git", username: "dev", password: "s2"))
        try store.save(vault, now: t0.addingTimeInterval(60))

        #expect(try posixMode(of: store.directory) == 0o700)
        #expect(try posixMode(of: store.backupsURL) == 0o700)
        #expect(try posixMode(of: store.vaultURL) == 0o600)
        let backups = try store.backups()
        #expect(backups.count == 1)
        #expect(try posixMode(of: backups[0]) == 0o600)

        // Ensure no hidden atomic temp files were left behind.
        let dirEntries = try fm.contentsOfDirectory(atPath: store.directory.path(percentEncoded: false))
        let backupEntries = try fm.contentsOfDirectory(atPath: store.backupsURL.path(percentEncoded: false))
        #expect(!dirEntries.contains(where: { $0.contains(".tmp.") }))
        #expect(!backupEntries.contains(where: { $0.contains(".tmp.") }))
    }

    @Test func createBackupThrowsWhenVaultMissing() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        #expect(throws: VaultStoreError.vaultNotFound) {
            try store.createBackup()
        }
    }

    @Test func sameMillisecondCollisionsSortChronologicallyAndPreserveThrottling() throws {
        var store = tempStore()
        store.backupLimit = 3
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.add(CredentialDraft(title: "Alpha", password: "1"))
        let t0 = Date(timeIntervalSince1970: 1_800_000_123.456)
        try store.save(vault, now: t0)

        let first = try store.createBackup(now: t0)
        let second = try store.createBackup(now: t0)
        let third = try store.createBackup(now: t0)

        #expect(first != second)
        #expect(second != third)
        #expect(second.deletingPathExtension().lastPathComponent.hasSuffix("-001"))
        #expect(third.deletingPathExtension().lastPathComponent.hasSuffix("-002"))

        // Backups must sort newest-first: -002, -001, then unsuffixed.
        let listed = try store.backups()
        #expect(listed.map(\.lastPathComponent) == [
            third.lastPathComponent,
            second.lastPathComponent,
            first.lastPathComponent,
        ])

        // Parsing must strip -NNN collision suffixes so newestBackupDate() and throttling keep working.
        let parsedFirst = try #require(VaultStore.backupDate(for: first))
        let parsedThird = try #require(VaultStore.backupDate(for: third))
        #expect(abs(parsedFirst.timeIntervalSince(t0)) < 0.002)
        #expect(abs(parsedThird.timeIntervalSince(t0)) < 0.002)
        let newest = try #require(try store.newestBackupDate())
        #expect(abs(newest.timeIntervalSince(t0)) < 0.002)

        // Saving within backupInterval must NOT create an extra backup even when newest has a -002 suffix.
        vault.add(CredentialDraft(title: "Beta", password: "2"))
        try store.save(vault, now: t0.addingTimeInterval(60))
        #expect(try store.backups().count == 3)

        // Creating a fourth backup at a later time prunes down to backupLimit (3).
        let fourth = try store.createBackup(now: t0.addingTimeInterval(3600))
        let afterPrune = try store.backups()
        #expect(afterPrune.count == 3)
        #expect(afterPrune.first?.lastPathComponent == fourth.lastPathComponent)
    }

    @Test func loadBackupRefusesPathTraversalWrongExtensionAndSymlinks() throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.add(CredentialDraft(title: "Account", password: "secret"))
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(vault, now: t0)
        let validBackup = try store.createBackup(now: t0)

        // Valid backup loads cleanly.
        let loaded = try store.loadBackup(at: validBackup)
        #expect(try UnlockedVault.open(loaded, password: "pw").credentials.count == 1)

        // Path traversal to ../vault.vaultkeep must fail.
        let traversal = store.backupsURL.appending(path: "../vault.vaultkeep")
        #expect(throws: VaultStoreError.invalidBackupURL) {
            try store.loadBackup(at: traversal)
        }

        // Direct reference to vault.vaultkeep outside Backups/ must fail.
        #expect(throws: VaultStoreError.invalidBackupURL) {
            try store.loadBackup(at: store.vaultURL)
        }

        // Wrong extension inside Backups/ must fail.
        let wrongExt = store.backupsURL.appending(path: "notes.txt")
        try Data("hello".utf8).write(to: wrongExt)
        #expect(throws: VaultStoreError.invalidBackupURL) {
            try store.loadBackup(at: wrongExt)
        }

        // Symlink inside Backups/ pointing outside Backups/ must fail.
        let outsideLink = store.backupsURL.appending(path: "escape.vaultkeep")
        try FileManager.default.createSymbolicLink(at: outsideLink, withDestinationURL: store.vaultURL)
        #expect(throws: VaultStoreError.invalidBackupURL) {
            try store.loadBackup(at: outsideLink)
        }

        // Symlink inside Backups/ pointing to another valid backup INSIDE Backups/ must fail (O_NOFOLLOW).
        let internalLink = store.backupsURL.appending(path: "alias.vaultkeep")
        try FileManager.default.createSymbolicLink(at: internalLink, withDestinationURL: validBackup)
        #expect(throws: VaultStoreError.symlinkNotAllowed) {
            try store.loadBackup(at: internalLink)
        }
    }
}

@Suite struct BackupRestoreAndPasswordChangeTests {
    private func sync(_ a: UnlockedVault, _ b: UnlockedVault) {
        let fromA = a.changes(since: 0)
        let fromB = b.changes(since: 0)
        b.merge(fromA)
        a.merge(fromB)
    }

    @Test func crdtTombstoneRevivalWinsSyncAgainstPeerHoldingTombstone() throws {
        let a = try UnlockedVault.create(password: "master-1", kdf: fastKDF())
        let b = UnlockedVault.join(a.identity)

        let original = a.add(CredentialDraft(
            title: "GitHub",
            urls: ["https://github.com"],
            username: "octocat",
            password: "initial-password",
            notes: "recovery note",
            totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: [CustomField(name: "Org", value: "Acme", isSecret: false)],
            tags: ["dev"],
            favorite: true
        ))
        sync(a, b)
        #expect(b[original.id] == original)

        // Capture encrypted backup before deletion.
        let backupData = try a.serialized()

        // Delete on A and sync tombstone to B.
        try a.delete(original.id)
        sync(a, b)
        #expect(a[original.id] == nil)
        #expect(b[original.id] == nil)

        // Preview before restoring on A.
        let preview = try a.previewRestore(from: backupData, mode: .mergeAndRevert)
        #expect(preview == UnlockedVault.RestorePreview(
            credentialCount: 1,
            willRestoreCount: 0,
            willAddCount: 1,
            willDeleteCount: 0
        ))

        // Restore on A.
        let summary = try a.restore(from: backupData, mode: .mergeAndRevert)
        #expect(summary == UnlockedVault.RestoreSummary(
            updatedIDs: [],
            revivedIDs: [original.id],
            deletedIDs: []
        ))

        let revivedOnA = try #require(a[original.id])
        #expect(CredentialDraft(revivedOnA) == CredentialDraft(original))
        #expect(revivedOnA.passwordHistory.isEmpty, "active password must not be duplicated into passwordHistory")

        // Sync back to peer B holding the older tombstone; revival MUST win cleanly!
        sync(a, b)
        #expect(b[original.id] == revivedOnA)
        #expect(a[original.id] == revivedOnA)
        #expect(b.merge(a.changes(since: 0)).isEmpty, "repeat sync must be a no-op")
    }

    @Test func mergeAndRevertPreservesNewerRecordsWhileExactSnapshotDeletesThem() throws {
        let base = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let c1 = base.add(CredentialDraft(title: "One", username: "u1", password: "v1"))
        let c2 = base.add(CredentialDraft(title: "Two", username: "u2", password: "v2"))
        let backupData = try base.serialized()

        // Modify c1, delete c2, add newer local record c3.
        var edited = CredentialDraft(c1)
        edited.password = "v1-modified"
        try base.update(c1.id, to: edited)
        try base.delete(c2.id)
        let c3 = base.add(CredentialDraft(title: "Three", username: "u3", password: "v3"))
        let mutatedData = try base.serialized()

        // Branch 1: .mergeAndRevert
        let mergeVault = try UnlockedVault.open(mutatedData, password: "pw")
        let mergePreview = try mergeVault.previewRestore(from: backupData, mode: .mergeAndRevert)
        #expect(mergePreview == UnlockedVault.RestorePreview(
            credentialCount: 2,
            willRestoreCount: 1,
            willAddCount: 1,
            willDeleteCount: 0
        ))
        let mergeSummary = try mergeVault.restore(from: backupData, mode: .mergeAndRevert)
        #expect(mergeSummary == UnlockedVault.RestoreSummary(
            updatedIDs: [c1.id],
            revivedIDs: [c2.id],
            deletedIDs: []
        ))
        #expect(mergeVault[c1.id]?.password.value == "v1")
        #expect(mergeVault[c2.id]?.password.value == "v2")
        #expect(mergeVault[c3.id]?.password.value == "v3")

        // Branch 2: .exactSnapshot + peer convergence
        let exactVault = try UnlockedVault.open(mutatedData, password: "pw")
        let peer = UnlockedVault.join(exactVault.identity)
        peer.merge(exactVault.changes(since: 0))
        #expect(peer[c3.id] != nil)

        let exactPreview = try exactVault.previewRestore(from: backupData, mode: .exactSnapshot)
        #expect(exactPreview == UnlockedVault.RestorePreview(
            credentialCount: 2,
            willRestoreCount: 1,
            willAddCount: 1,
            willDeleteCount: 1
        ))
        let exactSummary = try exactVault.restore(from: backupData, mode: .exactSnapshot)
        #expect(exactSummary == UnlockedVault.RestoreSummary(
            updatedIDs: [c1.id],
            revivedIDs: [c2.id],
            deletedIDs: [c3.id]
        ))
        #expect(exactVault[c1.id]?.password.value == "v1")
        #expect(exactVault[c2.id]?.password.value == "v2")
        #expect(exactVault[c3.id] == nil)

        sync(exactVault, peer)
        #expect(peer[c1.id]?.password.value == "v1")
        #expect(peer[c2.id]?.password.value == "v2")
        #expect(peer[c3.id] == nil)
    }

    @Test func restoreNeverRevertsMasterPasswordKey() throws {
        let vault = try UnlockedVault.create(password: "old-master", kdf: fastKDF())
        let c = vault.add(CredentialDraft(title: "Bank", password: "p1"))
        let backupUnderOldPassword = try vault.serialized()

        // Change master password and delete credential.
        try vault.changePassword(to: "new-master", kdf: fastKDF())
        try vault.delete(c.id)

        // Restore older backup; credentials come back, master password stays "new-master".
        _ = try vault.restore(from: backupUnderOldPassword, mode: .mergeAndRevert)
        let savedAfterRestore = try vault.serialized()

        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(savedAfterRestore, password: "old-master")
        }
        let reopened = try UnlockedVault.open(savedAfterRestore, password: "new-master")
        #expect(reopened[c.id]?.password.value == "p1")
    }

    @Test func restoreAndPreviewRejectWrongVaultAndCorruptedData() throws {
        let vaultA = try UnlockedVault.create(password: "same-password", kdf: fastKDF())
        let vaultB = try UnlockedVault.create(password: "same-password", kdf: fastKDF())
        vaultB.add(CredentialDraft(title: "Foreign", password: "nope"))
        let foreignData = try vaultB.serialized()

        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try vaultA.previewRestore(from: foreignData)
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try vaultA.restore(from: foreignData)
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try vaultA.previewRestore(from: Data("not-json".utf8))
        }
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try vaultA.restore(from: Data("not-json".utf8))
        }
    }

    @Test func passwordChangeContextVerifiesCurrentPasswordZeroizesAndSyncsToPeer() throws {
        let a = try UnlockedVault.create(password: "original-pass", kdf: fastKDF())
        let b = UnlockedVault.join(a.identity)
        let biometricKey = a.vaultKeyData

        // Wrong current password must fail and consume/zeroize the context.
        let wrongContext = a.preparePasswordChange()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try wrongContext.verifyAndWrap(current: "wrong-pass", new: "updated-pass", kdf: fastKDF())
        }
        // Reusing a consumed context must fail even with the right password (key bytes were zeroized).
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try wrongContext.verifyAndWrap(current: "original-pass", new: "updated-pass", kdf: fastKDF())
        }

        // Valid current password wraps cleanly and adopts.
        let validContext = a.preparePasswordChange()
        let newWrapped = try validContext.verifyAndWrap(current: "original-pass", new: "updated-pass", kdf: fastKDF())
        #expect(a.adoptPreparedPasswordKey(newWrapped) == true)

        let savedA = try a.serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(savedA, password: "original-pass")
        }
        #expect(try UnlockedVault.open(savedA, password: "updated-pass").vaultID == a.vaultID)
        // Biometric raw vault key remains unchanged and still unlocks.
        #expect(try UnlockedVault.open(savedA, vaultKey: biometricKey).vaultID == a.vaultID)

        // Sync updated wrapping to paired peer B.
        #expect(b.mergePasswordKey(a.passwordKey) == true)
        let savedB = try b.serialized()
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(savedB, password: "original-pass")
        }
        #expect(try UnlockedVault.open(savedB, password: "updated-pass").vaultID == a.vaultID)

        // A stale prepared password change must NOT overwrite a newer one.
        let olderContext = a.preparePasswordChange()
        let newerContext = a.preparePasswordChange()
        let newerWrapped = try newerContext.verifyAndWrap(current: "updated-pass", new: "newest-pass", kdf: fastKDF())
        let olderWrapped = try olderContext.verifyAndWrap(current: "updated-pass", new: "stale-pass", kdf: fastKDF())
        #expect(a.adoptPreparedPasswordKey(newerWrapped) == true)
        #expect(a.adoptPreparedPasswordKey(olderWrapped) == false)

        let finalData = try a.serialized()
        #expect(try UnlockedVault.open(finalData, password: "newest-pass").vaultID == a.vaultID)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) {
            try UnlockedVault.open(finalData, password: "stale-pass")
        }
    }
}
