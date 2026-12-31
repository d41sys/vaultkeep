import CryptoKit
import Foundation
import Testing
@testable import VaultCore

/// The backup made before a version of VaultKeep first changes the vault.
@Suite final class UpdateBackupTests {
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "UpdateBackupTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let vault: UnlockedVault
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        vault = try UnlockedVault.create(password: BackupTests.password, kdf: BackupTests.kdf)
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Far apart enough that no ordinary backup gets in the way.
    private func store(_ version: String, interval: TimeInterval = 1_000_000_000) -> VaultStore {
        var store = VaultStore(directory: folder)
        store.version = version
        store.backupInterval = interval
        return store
    }

    private var vaultFile: Data { get throws { try store("").load() } }
    private var recordURL: URL { store("").lastWriteURL }

    /// The versions the backups are marked with, newest first; nil for an ordinary one.
    private func marks() throws -> [String?] { try store("").datedBackups().map(\.beforeVersion) }

    private func contents() throws -> [Data] { try store("").datedBackups().map { try Data(contentsOf: $0.url) } }

    private func save(_ version: String, minute: Double) throws {
        vault.add(CredentialDraft(title: "Login at \(minute)"))
        try store(version).save(vault, now: start.addingTimeInterval(minute * 60))
    }

    @Test func theRecordBesideTheVaultHasTheVersionAndAChecksumAndNoSecret() throws {
        vault.add(CredentialDraft(title: "Bank", username: "mai", password: "hunter2hunter2"))
        try store("1.0").save(vault)

        let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: String])

        #expect(record == ["version": "1.0", "checksum": Data(SHA256.hash(data: try vaultFile)).base64EncodedString()])
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        #expect(try mode(recordURL) == mode(store("1.0").vaultURL))
        // The vault file is as it was without a record.
        #expect(try UnlockedVault.open(vaultFile, password: BackupTests.password).credentials.map(\.title.value) == ["Bank"])
    }

    @Test func theSameVersionMakesNoBackupOfItsOwnFile() throws {
        try save("1.0", minute: 0)
        try save("1.0", minute: 1)
        try save("1.0", minute: 2)

        #expect(try marks() == [nil])
    }

    /// A backup's name keeps milliseconds only.
    @Test func theCopyMadeJustNowPutsOffTheOrdinaryOne() throws {
        try save("1.0", minute: 0)

        vault.add(CredentialDraft(title: "New"))
        try store("2.0", interval: 15 * 60).save(vault, now: start.addingTimeInterval(60.0007))

        #expect(try marks() == ["2.0"])
    }

    @Test(arguments: ["2.0", "0.9"])
    func aNewerOrOlderVersionBacksUpBeforeItsFirstWriteOnly(other: String) throws {
        try save("1.0", minute: 0)
        let before = try vaultFile

        try save(other, minute: 1)
        try save(other, minute: 2)

        #expect(try marks() == [other])
        #expect(try contents() == [before])
    }

    @Test func aMissingOrUnreadableRecordMakesABackup() throws {
        try save("1.0", minute: 0)
        try FileManager.default.removeItem(at: recordURL)
        try save("1.0", minute: 1)
        #expect(try marks() == ["1.0"])

        try Data("{".utf8).write(to: recordURL)
        try save("1.0", minute: 2)
        #expect(try marks() == ["1.0", "1.0"])
    }

    /// A version that keeps no record, or another program, wrote the file.
    @Test func aFileThatDoesNotMatchTheChecksumMakesABackup() throws {
        try save("1.0", minute: 0)
        let other = try #require(try vault.openCopy(vaultFile))
        other.add(CredentialDraft(title: "Written elsewhere"))
        let theirs = try other.serialized()
        try theirs.write(to: store("1.0").vaultURL)

        try save("1.0", minute: 1)

        #expect(try marks() == ["1.0"])
        #expect(try contents() == [theirs])
    }

    /// Stopped between writing the vault and writing the record.
    @Test func aRecordLeftBehindTheVaultMakesOneMoreBackup() throws {
        try save("1.0", minute: 0)
        try save("2.0", minute: 1)
        let old = try Data(contentsOf: recordURL)
        try save("2.0", minute: 2)
        try old.write(to: recordURL)
        let onDisk = try vaultFile

        try save("2.0", minute: 3)
        try save("2.0", minute: 4)

        #expect(try marks() == ["2.0", "2.0"])
        #expect(try contents().first == onDisk)
    }

    @Test func ifTheBackupFailsTheVaultIsNotWritten() throws {
        try save("1.0", minute: 0)
        let before = try vaultFile
        // Nothing can be put into a folder that is a file.
        try Data().write(to: store("2.0").backupsURL)
        let record = try Data(contentsOf: recordURL)

        #expect(throws: (any Error).self) { try save("2.0", minute: 1) }

        #expect(try vaultFile == before)
        #expect(try Data(contentsOf: recordURL) == record)
        #expect(vault.hasUnsavedChanges)
    }

    @Test func aWriteThatKeepsFailingMakesOneBackup() throws {
        try save("1.0", minute: 0)
        try FileManager.default.createDirectory(at: store("2.0").backupsURL, withIntermediateDirectories: true)
        // The vault file cannot be replaced, and backups can still be made.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)

        for minute in 1...4 {
            #expect(throws: (any Error).self) {
                try store("2.0", interval: 30).save(vault, now: start.addingTimeInterval(Double(minute) * 60))
            }
        }

        #expect(try marks() == ["2.0"])
    }

    @Test func ordinaryPruningSkipsThemAndTheNewestThreeStay() throws {
        var minute = 0.0
        func save(_ version: String) throws {
            var store = store(version, interval: 0)
            store.backupLimit = 2
            vault.add(CredentialDraft(title: "Login at \(minute)"))
            try store.save(vault, now: start.addingTimeInterval(minute * 60))
            minute += 1
        }
        try save("1")
        for version in ["2", "3"] {
            try save(version)
            for _ in 0..<4 { try save(version) }
        }
        #expect(try marks() == [nil, nil, "3", "2"])

        for version in ["4", "5"] {
            try save(version)
            for _ in 0..<3 { try save(version) }
        }
        #expect(try marks() == [nil, nil, "5", "4", "3"])
    }

    /// A folder of that name, or a file locked in Finder: every save finds no record.
    @Test func aRecordThatCanNeverBeWrittenPushesOutNoFirstCopyAndStopsNoOrdinaryBackup() throws {
        var minute = 0.0
        func save(_ version: String, times: Int) throws {
            for _ in 0..<times {
                vault.add(CredentialDraft(title: "Login at \(minute)"))
                try store(version, interval: 15 * 60).save(vault, now: start.addingTimeInterval(minute * 60))
                minute += 10
            }
        }
        try save("1", times: 2)
        let beforeTwo = try vaultFile
        try save("2", times: 1)
        try FileManager.default.removeItem(at: recordURL)
        try FileManager.default.createDirectory(at: recordURL, withIntermediateDirectories: false)
        try save("2", times: 1)
        let beforeThree = try vaultFile
        try save("3", times: 8)

        let marked = try store("3").datedBackups().filter { $0.beforeVersion != nil }
        #expect(marked.map(\.beforeVersion) == ["3", "3", "2"])
        #expect(try marked.dropFirst().map { try Data(contentsOf: $0.url) } == [beforeThree, beforeTwo])
        // One every other save, ten minutes apart, up to the last.
        let ordinary = try store("3").datedBackups().filter { $0.beforeVersion == nil }.map(\.date)
        #expect(ordinary.count >= 4)
        #expect(ordinary.first.map { start.addingTimeInterval((minute - 30) * 60) <= $0 } == true)
    }

    @Test func aFailedBackupStopsAReplacementBeforeAnythingElseChanges() throws {
        try save("1.0", minute: 0)
        let before = try vaultFile
        let restored = try #require(try vault.openCopy(before))
        try Data().write(to: store("2.0").backupsURL)
        var began = false

        #expect(throws: (any Error).self) {
            try store("2.0").replaceVault(with: restored, now: start, beforeWriting: { began = true })
        }

        #expect(!began)
        #expect(try vaultFile == before)
    }

    /// The app and its extension saving at the same time.
    @Test func writersAtOnceMakeOneBackup() throws {
        try save("1.0", minute: 0)
        let before = try vaultFile
        let writers = try (0..<8).map { _ in try #require(try vault.openCopy(before)) }
        nonisolated(unsafe) let copies = writers
        let store = store("2.0")

        DispatchQueue.concurrentPerform(iterations: copies.count) { i in
            copies[i].add(CredentialDraft(title: "Writer \(i)"))
            #expect(throws: Never.self) { try store.save(copies[i]) }
        }

        #expect(try marks() == ["2.0"])
        #expect(try contents() == [before])
    }

    @Test func replacingTheVaultFileWithABackupBacksItUpFirstToo() throws {
        try save("1.0", minute: 0)
        let before = try vaultFile
        let restored = try #require(try vault.openCopy(before))

        try store("2.0").replaceVault(with: restored, now: start)

        #expect(try store("2.0").backups().map { try Data(contentsOf: $0) } == [before])
        #expect(try marks().contains("2.0"))
        try save("2.0", minute: 1)
        #expect(try store("2.0").backups().count == 1)
    }
}
