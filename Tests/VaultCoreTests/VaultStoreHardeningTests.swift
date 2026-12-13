import Foundation
import Testing
@testable import VaultCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite struct VaultStoreHardeningTests {
    private func fastKDF() -> KDFParams { KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16)) }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "vaultkeep-hardening-\(UUID().uuidString)")
    }

    private func modeOf(_ url: URL) throws -> mode_t {
        let path = VaultStore.normalizedPath(url)
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw VaultStoreError.ioFailure("lstat failed for \(path) with errno \(errno)")
        }
        return st.st_mode & 0o777
    }

    // MARK: - Stateless UTC Gregorian Timestamps & Filename Parsing

    @Test func statelessUTCTimestampRoundTripsAndEdgeDates() {
        let cases: [(Date, String)] = [
            (Date(timeIntervalSince1970: 0), "19700101T000000.000Z"),
            (Date(timeIntervalSince1970: -0.001), "19691231T235959.999Z"),
            (Date(timeIntervalSince1970: -86_400), "19691231T000000.000Z"),
            (Date(timeIntervalSince1970: 1_800_000_000), "20270115T080000.000Z"),
            (Date(timeIntervalSince1970: 1_800_000_000.123), "20270115T080000.123Z"),
            // Leap year divisible by 400 (2000-02-29T12:34:56.789Z)
            (Date(timeIntervalSince1970: 951_827_696.789), "20000229T123456.789Z"),
            // Leap year divisible by 4 (2024-02-29T23:59:59.999Z)
            (Date(timeIntervalSince1970: 1_709_251_199.999), "20240229T235959.999Z"),
            // Century non-leap year boundary (1900-02-28T23:59:59.999Z -> 1900-03-01T00:00:00.000Z)
            (Date(timeIntervalSince1970: -2_203_891_200.001), "19000228T235959.999Z"),
            (Date(timeIntervalSince1970: -2_203_891_200.000), "19000301T000000.000Z"),
            // Pre-epoch leap day (1960-02-29T06:07:08.009Z)
            (Date(timeIntervalSince1970: -310_499_571.991), "19600229T060708.009Z"),
            // Supported 4-digit year extremes
            (Date(timeIntervalSince1970: -62_167_219_200), "00000101T000000.000Z"),
            (Date(timeIntervalSince1970: 253_402_300_799.999), "99991231T235959.999Z"),
        ]

        for (date, expectedStamp) in cases {
            let formatted = VaultStore.formatTimestamp(date)
            #expect(formatted == expectedStamp)
            let parsed = VaultStore.parseTimestamp(formatted)
            #expect(parsed != nil)
            if let parsed {
                #expect(abs(parsed.timeIntervalSince1970 - date.timeIntervalSince1970) < 0.0005)
            }
        }
    }

    @Test func rejectsInvalidTimestampsAndCollisionSuffixes() {
        let invalidStamps = [
            "",
            "20270115T080000.00Z",      // short ms
            "20270115T080000.0000Z",    // long ms
            "20270115t080000.000Z",     // lowercase t
            "20270115T080000.000z",     // lowercase z
            "20270115T080000-000Z",     // wrong ms separator
            "20270015T080000.000Z",     // month 00
            "20271315T080000.000Z",     // month 13
            "20270100T080000.000Z",     // day 00
            "20270132T080000.000Z",     // day 32
            "20270431T080000.000Z",     // April 31
            "20230229T080000.000Z",     // non-leap Feb 29
            "19000229T080000.000Z",     // century non-leap Feb 29
            "21000229T080000.000Z",     // future century non-leap Feb 29
            "20270115T240000.000Z",     // hour 24
            "20270115T086000.000Z",     // minute 60
            "20270115T080060.000Z",     // second 60
            "٢٠٢٧0115T080000.000Z",     // non-ASCII digits
        ]
        for stamp in invalidStamps {
            #expect(VaultStore.parseTimestamp(stamp) == nil, "Expected rejection for \(stamp)")
        }

        let validBase = "vault-20270115T080000.000Z.vaultkeep"
        #expect(VaultStore.parseBackupFilename(validBase)?.sequence == 0)
        #expect(VaultStore.parseBackupFilename("vault-20270115T080000.000Z-01.vaultkeep")?.sequence == 1)
        #expect(VaultStore.parseBackupFilename("vault-20270115T080000.000Z-99.vaultkeep")?.sequence == 99)
        #expect(VaultStore.parseBackupFilename("vault-20270115T080000.000Z-100.vaultkeep")?.sequence == 100)
        #expect(VaultStore.parseBackupFilename("vault-20270115T080000.000Z-999.vaultkeep")?.sequence == 999)

        let invalidFilenames = [
            "vault-20270115T080000.000Z-0.vaultkeep",
            "vault-20270115T080000.000Z-00.vaultkeep",
            "vault-20270115T080000.000Z-000.vaultkeep",
            "vault-20270115T080000.000Z-1000.vaultkeep",
            "vault-20270115T080000.000Z-.vaultkeep",
            "vault-20270115T080000.000Z-ab.vaultkeep",
            "vault-20270115T080000.000Z+01.vaultkeep",
            "other-20270115T080000.000Z.vaultkeep",
            "vault-20270115T080000.000Z.txt",
        ]
        for filename in invalidFilenames {
            #expect(VaultStore.parseBackupFilename(filename) == nil, "Expected rejection for \(filename)")
        }
    }

    @Test func backupCollisionSuffixSortsNewerThanBaseFile() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = VaultStore(directory: dir)
        store.backupInterval = 0

        let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        try store.save(vault, now: now)
        vault.add(CredentialDraft(title: "one"))
        try store.save(vault, now: now) // backs up 0-cred vault -> base filename
        vault.add(CredentialDraft(title: "two"))
        try store.save(vault, now: now) // backs up 1-cred vault -> -01
        vault.add(CredentialDraft(title: "three"))
        try store.save(vault, now: now) // backs up 2-cred vault -> -02

        let backups = try store.backups()
        #expect(backups.map(\.lastPathComponent) == [
            "vault-20270115T080000.000Z-02.vaultkeep",
            "vault-20270115T080000.000Z-01.vaultkeep",
            "vault-20270115T080000.000Z.vaultkeep",
        ])
        #expect(try store.newestBackupDate() == now)

        // Verify numeric sequence order (-100 > -10 > -02 > -01 > base)
        let extra10 = store.backupsURL.appending(path: "vault-20270115T080000.000Z-10.vaultkeep")
        let extra100 = store.backupsURL.appending(path: "vault-20270115T080000.000Z-100.vaultkeep")
        try Data().write(to: extra10)
        try Data().write(to: extra100)
        let ordered = try store.backups().map(\.lastPathComponent)
        #expect(ordered == [
            "vault-20270115T080000.000Z-100.vaultkeep",
            "vault-20270115T080000.000Z-10.vaultkeep",
            "vault-20270115T080000.000Z-02.vaultkeep",
            "vault-20270115T080000.000Z-01.vaultkeep",
            "vault-20270115T080000.000Z.vaultkeep",
        ])
    }

    // MARK: - POSIX 0700 / 0600 Permissions

    @Test func enforcesPrivatePOSIXPermissions() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Pre-create directory with loose 0755 permissions to verify tightening to 0700.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(chmod(VaultStore.normalizedPath(dir), 0o755) == 0)

        var store = VaultStore(directory: dir)
        store.backupInterval = 0
        let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        try store.save(vault, now: t0)
        vault.add(CredentialDraft(title: "Item"))
        try store.save(vault, now: t0.addingTimeInterval(1))

        #expect(try modeOf(store.directory) == 0o700)
        #expect(try modeOf(store.backupsURL) == 0o700)
        #expect(try modeOf(store.vaultURL) == 0o600)
        #expect(try modeOf(store.lockURL) == 0o600)

        let backup = try #require(try store.backups().first)
        #expect(try modeOf(backup) == 0o600)

        // Loosen vault.vaultkeep then quarantine; quarantined file must be tightened to 0600.
        #expect(chmod(VaultStore.normalizedPath(store.vaultURL), 0o644) == 0)
        let quarantined = try #require(try store.quarantineCorruptedVault(now: t0.addingTimeInterval(2)))
        #expect(try modeOf(quarantined) == 0o600)
    }

    // MARK: - Symlink & Path-Normalization Hardening

    @Test func normalizedPathStripsTrailingSlashesWhilePreservingRoot() {
        #expect(VaultStore.normalizedPath(URL(fileURLWithPath: "/")) == "/")
        #expect(VaultStore.normalizedPath(URL(fileURLWithPath: "/tmp/vault/")) == "/tmp/vault")
        #expect(VaultStore.normalizedPath(URL(fileURLWithPath: "/tmp/vault///")) == "/tmp/vault")
    }

    @Test func rejectsSymlinksOnAllStorePathsIncludingDanglingAndTrailingSlash() throws {
        let root = tempDirectory()
        let outside = tempDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())
        let key = vault.identity.vaultKey

        // 1. Directory itself is a symlink (tested WITH trailing slash).
        let linkedDir = root.appending(path: "dir-link")
        try FileManager.default.createSymbolicLink(at: linkedDir, withDestinationURL: outside)
        let linkedDirTrailing = URL(fileURLWithPath: VaultStore.normalizedPath(linkedDir) + "/")
        let dirLinkStore = VaultStore(directory: linkedDirTrailing)
        #expect(!dirLinkStore.exists)
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(linkedDir))) {
            try dirLinkStore.save(vault)
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(linkedDir))) {
            _ = try dirLinkStore.load()
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(linkedDir))) {
            _ = try dirLinkStore.backups()
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(linkedDir))) {
            _ = try dirLinkStore.quarantineCorruptedVault()
        }

        // 2. Dangling directory symlink.
        let danglingDir = root.appending(path: "dangling-dir")
        try FileManager.default.createSymbolicLink(
            atPath: VaultStore.normalizedPath(danglingDir),
            withDestinationPath: VaultStore.normalizedPath(outside.appending(path: "does-not-exist"))
        )
        let danglingDirStore = VaultStore(directory: danglingDir)
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(danglingDir))) {
            try danglingDirStore.save(vault)
        }

        // 3. vaultURL is a dangling symlink (FileManager.fileExists returns false, but save/load/quarantine must reject!).
        let vaultLinkDir = root.appending(path: "vault-link-store")
        try FileManager.default.createDirectory(at: vaultLinkDir, withIntermediateDirectories: true)
        let vaultLinkStore = VaultStore(directory: vaultLinkDir)
        try FileManager.default.createSymbolicLink(
            atPath: VaultStore.normalizedPath(vaultLinkStore.vaultURL),
            withDestinationPath: VaultStore.normalizedPath(outside.appending(path: "missing-target"))
        )
        #expect(!vaultLinkStore.exists)
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(vaultLinkStore.vaultURL))) {
            try vaultLinkStore.save(vault)
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(vaultLinkStore.vaultURL))) {
            _ = try vaultLinkStore.load()
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(vaultLinkStore.vaultURL))) {
            _ = try vaultLinkStore.quarantineCorruptedVault()
        }

        // 4. lockURL is a symlink (regular target).
        let lockLinkDir = root.appending(path: "lock-link-store")
        try FileManager.default.createDirectory(at: lockLinkDir, withIntermediateDirectories: true)
        let lockTarget = outside.appending(path: "lock-target")
        try Data().write(to: lockTarget)
        let lockLinkStore = VaultStore(directory: lockLinkDir)
        try FileManager.default.createSymbolicLink(at: lockLinkStore.lockURL, withDestinationURL: lockTarget)
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(lockLinkStore.lockURL))) {
            try lockLinkStore.save(vault)
        }

        // 5. Backups directory is a symlink (note backupsURL carries a directory trailing slash).
        let backupsLinkDir = root.appending(path: "backups-link-store")
        try FileManager.default.createDirectory(at: backupsLinkDir, withIntermediateDirectories: true)
        var backupsLinkStore = VaultStore(directory: backupsLinkDir)
        backupsLinkStore.backupInterval = 0
        try backupsLinkStore.save(vault)
        try FileManager.default.createSymbolicLink(at: backupsLinkStore.backupsURL, withDestinationURL: outside)
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(backupsLinkStore.backupsURL))) {
            _ = try backupsLinkStore.backups()
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(backupsLinkStore.backupsURL))) {
            try backupsLinkStore.save(vault)
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(backupsLinkStore.backupsURL))) {
            _ = try backupsLinkStore.latestValidBackup(vaultKey: key)
        }

        // 6. Individual backup file inside Backups is a symlink (tested with and without trailing slash).
        let backupFileStoreDir = root.appending(path: "backup-file-link-store")
        let backupFileStore = VaultStore(directory: backupFileStoreDir)
        try backupFileStore.save(vault)
        try FileManager.default.createDirectory(at: backupFileStore.backupsURL, withIntermediateDirectories: true)
        let targetBackup = outside.appending(path: "real.vaultkeep")
        try vault.serialized().write(to: targetBackup)
        let symlinkBackup = backupFileStore.backupsURL.appending(path: "vault-20270115T080000.000Z.vaultkeep")
        try FileManager.default.createSymbolicLink(at: symlinkBackup, withDestinationURL: targetBackup)
        let symlinkBackupTrailing = URL(fileURLWithPath: VaultStore.normalizedPath(symlinkBackup) + "/")

        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(symlinkBackup))) {
            _ = try backupFileStore.verifyBackup(at: symlinkBackup, vaultKey: key)
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(symlinkBackup))) {
            _ = try backupFileStore.verifyBackup(at: symlinkBackupTrailing, vaultKey: key)
        }
        #expect(throws: VaultStoreError.symlinkNotAllowed(path: VaultStore.normalizedPath(symlinkBackup))) {
            _ = try backupFileStore.restoreBackup(at: symlinkBackup, vaultKey: key)
        }
    }

    @Test func rejectsNonRegularFileAtVaultPath() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VaultStore(directory: dir)
        try FileManager.default.createDirectory(at: store.vaultURL, withIntermediateDirectories: true)
        let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())

        #expect(!store.exists)
        #expect(throws: VaultStoreError.notRegularFile(path: VaultStore.normalizedPath(store.vaultURL))) {
            _ = try store.load()
        }
        #expect(throws: VaultStoreError.notRegularFile(path: VaultStore.normalizedPath(store.vaultURL))) {
            try store.save(vault)
        }
    }

    // MARK: - backupLimit <= 0 Safety

    @Test func nonPositiveBackupLimitSkipsBackupsWithoutTrapping() throws {
        for limit in [0, -5] {
            let dir = tempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            var store = VaultStore(directory: dir)
            store.backupLimit = limit
            store.backupInterval = 0

            let vault = try UnlockedVault.create(password: "p", kdf: fastKDF())
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            try store.save(vault, now: t0)
            vault.add(CredentialDraft(title: "first"))
            try store.save(vault, now: t0.addingTimeInterval(60))
            vault.add(CredentialDraft(title: "second"))
            try store.save(vault, now: t0.addingTimeInterval(120))

            #expect(try store.backups().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: VaultStore.normalizedPath(store.backupsURL)))
            let reopened = try UnlockedVault.open(store.load(), password: "p")
            #expect(reopened.credentials.count == 2)
        }
    }

    // MARK: - Verify, Latest Valid Backup, Quarantine & Restore

    @Test func verifyAndLatestValidBackupAndRestoreEndToEnd() throws {
        let dir = tempDirectory()
        let outside = tempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: outside)
        }

        var store = VaultStore(directory: dir)
        store.backupInterval = 0

        let vault = try UnlockedVault.create(password: "master", kdf: fastKDF())
        let key = vault.identity.vaultKey
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Quarantine when directory does not exist returns nil without creating directory.
        #expect(try store.quarantineCorruptedVault(now: t0) == nil)
        #expect(!FileManager.default.fileExists(atPath: VaultStore.normalizedPath(dir)))

        vault.add(CredentialDraft(title: "Alpha"))
        try store.save(vault, now: t0) // live has 1 cred
        vault.add(CredentialDraft(title: "Beta"))
        try store.save(vault, now: t0.addingTimeInterval(60)) // backup[1] has 1 cred, live has 2
        vault.add(CredentialDraft(title: "Gamma"))
        try store.save(vault, now: t0.addingTimeInterval(120)) // backup[0] has 2 creds, live has 3

        let backups = try store.backups()
        #expect(backups.count == 2)
        #expect(try store.verifyBackup(at: backups[0], vaultKey: key) == 2)
        #expect(try store.verifyBackup(at: backups[1], vaultKey: key) == 1)

        // Confinement checks: reject outside paths, parent traversal, and subdirectories.
        let outsideFile = outside.appending(path: "vault-20270115T080000.000Z.vaultkeep")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try vault.serialized().write(to: outsideFile)
        #expect(throws: VaultStoreError.invalidBackupLocation) {
            _ = try store.verifyBackup(at: outsideFile, vaultKey: key)
        }
        #expect(throws: VaultStoreError.invalidBackupLocation) {
            _ = try store.verifyBackup(at: store.backupsURL.appending(path: "../vault.vaultkeep"), vaultKey: key)
        }
        let nestedDir = store.backupsURL.appending(path: "nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedFile = nestedDir.appending(path: "vault-20270115T080000.000Z.vaultkeep")
        try vault.serialized().write(to: nestedFile)
        #expect(throws: VaultStoreError.invalidBackupLocation) {
            _ = try store.verifyBackup(at: nestedFile, vaultKey: key)
        }

        // Wrong key or wrong key length -> corruptedBackup.
        #expect(throws: VaultStoreError.corruptedBackup) {
            _ = try store.verifyBackup(at: backups[0], vaultKey: Data(repeating: 0xAA, count: 32))
        }
        #expect(throws: VaultStoreError.corruptedBackup) {
            _ = try store.verifyBackup(at: backups[0], vaultKey: Data(repeating: 0xAA, count: 16))
        }

        // Corrupt the newest backup (backups[0]); latestValidBackup must skip it and return backups[1].
        try Data("corrupted-backup".utf8).write(to: backups[0])
        #expect(throws: VaultStoreError.corruptedBackup) {
            _ = try store.verifyBackup(at: backups[0], vaultKey: key)
        }
        let latestValid = try store.latestValidBackup(vaultKey: key)
        #expect(latestValid?.lastPathComponent == backups[1].lastPathComponent)

        // Attempting to restore a corrupted backup must fail WITHOUT quarantining the live vault!
        let liveBeforeBadRestore = try store.load()
        #expect(throws: VaultStoreError.corruptedBackup) {
            _ = try store.restoreBackup(at: backups[0], vaultKey: key, now: t0.addingTimeInterval(180))
        }
        #expect(try store.load() == liveBeforeBadRestore)

        // Now corrupt the live vault and restore from latestValid (must not deadlock on flock!).
        let corruptPayload = Data("truncated-live-vault".utf8)
        try corruptPayload.write(to: store.vaultURL)
        let restoreTime = t0.addingTimeInterval(240)
        let validBackupURL = try #require(latestValid)
        let quarantined = try #require(
            try store.restoreBackup(at: validBackupURL, vaultKey: key, now: restoreTime)
        )

        #expect(quarantined.lastPathComponent == "vault.corrupted-\(VaultStore.formatTimestamp(restoreTime)).vaultkeep")
        #expect(try Data(contentsOf: quarantined) == corruptPayload)
        #expect(try modeOf(quarantined) == 0o600)
        #expect(try modeOf(store.vaultURL) == 0o600)

        let restored = try UnlockedVault.open(store.load(), vaultKey: key)
        #expect(restored.credentials.count == 1)
        #expect(restored.credentials.first?.title.value == "Alpha")

        // Quarantine again at the same timestamp to verify collision suffixing.
        let secondQuarantine = try #require(try store.quarantineCorruptedVault(now: restoreTime))
        #expect(secondQuarantine.lastPathComponent == "vault.corrupted-\(VaultStore.formatTimestamp(restoreTime))-01.vaultkeep")
        #expect(!store.exists)

        // Restoring when no live vault exists succeeds and returns nil for quarantined URL.
        let restoredWithoutExisting = try store.restoreBackup(at: validBackupURL, vaultKey: key, now: restoreTime)
        #expect(restoredWithoutExisting == nil)
        #expect(store.exists)
        #expect(try UnlockedVault.open(store.load(), vaultKey: key).credentials.count == 1)
    }

    // MARK: - Concurrent TaskGroup flock Stress Test

    @Test func concurrentSavesAndLoadsPreserveAllCredentials() async throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var store = VaultStore(directory: dir)
        store.backupInterval = 0
        store.backupLimit = 10

        let seed = try UnlockedVault.create(password: "concurrent-pass", kdf: fastKDF())
        let vaultKey = seed.identity.vaultKey
        let seedTime = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(seed, now: seedTime)

        let writerCount = 12
        let snapshotStore = store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<writerCount {
                group.addTask {
                    let local = try UnlockedVault.open(snapshotStore.load(), vaultKey: vaultKey)
                    local.add(CredentialDraft(title: "Worker-\(i)", username: "user-\(i)", password: "pw-\(i)"))
                    try snapshotStore.save(local, now: seedTime.addingTimeInterval(Double(i)))
                }
            }
            for _ in 0..<6 {
                group.addTask {
                    for _ in 0..<4 {
                        let data = try snapshotStore.load()
                        _ = try UnlockedVault.open(data, vaultKey: vaultKey)
                    }
                }
            }
            try await group.waitForAll()
        }

        let finalVault = try UnlockedVault.open(store.load(), vaultKey: vaultKey)
        let titles = Set(finalVault.credentials.map(\.title.value))
        let expected = Set((0..<writerCount).map { "Worker-\($0)" })
        #expect(titles == expected)
        #expect(try store.backups().count <= store.backupLimit)
        #expect(try modeOf(store.vaultURL) == 0o600)
        #expect(try modeOf(store.directory) == 0o700)
    }
}
