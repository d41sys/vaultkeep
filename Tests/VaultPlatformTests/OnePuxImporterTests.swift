import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// The files are written by hand with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct OnePuxImporterTests {
    let folder = TemporaryVaultFolder()
    var downloads: URL { folder.downloads }

    private func file(_ archive: Data) throws -> URL {
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let url = downloads.appending(path: "export.1pux")
        try archive.write(to: url)
        return url
    }

    private func unlocked() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    private func loginsOnDisk() throws -> [Credential] {
        try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password).credentials
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    /// A `.1pux` with these items in one vault, with `export.data` stored.
    private func archive(_ items: [String]) -> Data {
        let json = #"{"accounts":[{"vaults":[{"attrs":{"name":"P"},"items":[\#(items.joined(separator: ","))]}]}]}"#
        return StoredZip.archive(name: "export.data", Data(json.utf8))
    }

    private let item = """
    {"categoryUuid":"001","state":"active","overview":{"title":"New","url":"https://new.example"},
    "details":{"loginFields":[{"value":"pw","designation":"password"}],
    "passwordHistory":[{"value":"before","time":1500000000}],
    "sections":[{"title":"","fields":[{"title":"scan","value":{"file":{"fileName":"scan.pdf"}}}]}]}}
    """
    private let trashed = #"{"trashed":true,"overview":{"title":"Gone"},"details":{}}"#

    @Test func aFileIsImportedAfterABackupAndThenDeleted() async throws {
        let session = try await unlocked()
        let importer = LoginImporter(session: session)
        let url = try file(archive([item, trashed]))

        await importer.open(url)
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview") }
        #expect(preview.sourceName == "1Password" && preview.isFromOnePassword)
        #expect(preview.added.count == 1 && preview.trashed == 1 && preview.attachments.count == 1)
        #expect(try loginsOnDisk().map(\.title.value) == ["Example"])

        await importer.importLogins()

        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.added == 1 && report.completed == 0 && report.trashed == 1 && report.attachments == 1)
        #expect(report.isFromOnePassword)
        let saved = try #require(try loginsOnDisk().first { $0.title.value == "New" })
        #expect(saved.passwordHistory.map(\.password) == ["before"])
        #expect(try folder.store.backups().count == 1)
        await importer.deleteFile()
        #expect(!exists(url))

        // The same items again: nothing to add.
        await importer.open(try file(archive([item, trashed])))
        guard case .preview(let again) = importer.phase else { return #expect(Bool(false), "no second preview") }
        #expect(again.added.isEmpty && again.completions.isEmpty && again.conflicts.isEmpty)
        #expect(again.alreadySaved == [1])
    }

    @Test func aCompletionIsCountedApartFromAnUpdate() async throws {
        let session = try await unlocked()
        try session.add(CredentialDraft(title: "New", urls: ["https://new.example"], password: "pw"))
        let importer = LoginImporter(session: session)
        await importer.open(try file(archive([item])))

        await importer.importLogins()

        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.completed == 1 && report.updated == 0 && report.added == 0)
        #expect(try loginsOnDisk().count == 2)
    }

    @Test func aDeletionIsShownWhileItRunsAndDoesNotSwallowTheNextOne() async throws {
        let importer = LoginImporter(session: try await unlocked())
        let slow = try file(archive([item]))
        await importer.open(slow)
        await importer.importLogins()
        let hold = DispatchSemaphore(value: 0)
        importer.beforeDeletion = { hold.wait() }
        let first = Task { await importer.deleteFile() }
        while case .kept = importer.fileState { await Task.yield() }
        guard case .deleting = importer.fileState else { return #expect(Bool(false), "not shown as deleting") }

        // Closed, and another file imported, before the first is done.
        importer.beforeDeletion = {}
        importer.close()
        let url = downloads.appending(path: "second.1pux")
        try archive([item]).write(to: url)
        await importer.open(url)
        await importer.importLogins()
        await importer.deleteFile()
        #expect(exists(slow))
        hold.signal()
        await first.value

        #expect(!exists(url))
        guard case .deleted = importer.fileState else { return #expect(Bool(false), "not reported as deleted") }
    }

    /// The size is looked at before anything is read: the file of the test is a hole.
    @Test func aFileOverFourGigabytesIsRefusedAsSuch() async throws {
        let importer = LoginImporter(session: try await unlocked())
        let url = try file(Data("PK\u{3}\u{4}".utf8))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 5 << 30)
        try handle.close()

        await importer.open(url)

        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? OnePasswordFileError == .fileTooLarge)
    }

    /// The name does not say what a file is: attached files make an export larger than a CSV file can be.
    @Test(arguments: ["export.zip", "export"])
    func aRenamedExportHasTheLimitOfAnExport(name: String) async throws {
        let importer = LoginImporter(session: try await unlocked())
        let url = downloads.appending(path: name)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let json = #"{"accounts":[{"vaults":[{"items":[\#(item)]}]}],"filler":"\#(String(repeating: "x", count: LoginImport.byteLimit))"}"#
        try StoredZip.archive(name: "export.data", Data(json.utf8)).write(to: url)

        await importer.open(url)

        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "not read") }
        #expect(preview.added.count == 1)
    }

    @Test(arguments: [
        (Data("PK\u{3}\u{4}cut short".utf8), OnePasswordFileError.damagedArchive),
        (StoredZip.archive(name: "export.data", Data("{".utf8)), OnePasswordFileError.damagedData),
        (StoredZip.archive(name: "photo.png", Data("x".utf8)), OnePasswordFileError.notAnExport),
    ])
    func aFileThatCannotBeImportedIsRefusedAndChangesNothing(data: Data, error: OnePasswordFileError) async throws {
        let session = try await unlocked()
        let before = try Data(contentsOf: folder.store.vaultURL)
        let importer = LoginImporter(session: session)

        await importer.open(try file(data))

        guard case .refused(let refusal) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(refusal as? OnePasswordFileError == error)
        #expect(try Data(contentsOf: folder.store.vaultURL) == before)
        #expect(try folder.store.backups().isEmpty)
    }

    /// The window stays responsive: the main actor runs while the file is read and compared.
    ///
    /// Other tests hold the main actor too, for seconds on a busy machine. The import holds it for at most the longest
    /// wait measured, so one import without a long wait is proof. Measured shares of the whole import: about 0.5% as it
    /// is, at least 20% with only the reading on the main actor, at least 59% with only the comparing.
    @Test func theMainActorStaysFreeWhileTwentyThousandItemsAreRead() async throws {
        let session = try await unlocked()
        let items = (0..<LoginImport.rowLimit).map { item.replacingOccurrences(of: "new.example", with: "s\($0).example") }
        let url = try file(archive(items))

        var measured: [(longest: Duration, total: Duration)] = []
        for _ in 0..<5 {
            let importer = LoginImporter(session: session)
            let probe = MainThreadProbe(), start = ContinuousClock.now
            await importer.open(url)
            let total = ContinuousClock.now - start, longest = probe.stop()
            guard case .preview = importer.phase else { return #expect(Bool(false), "not read") }
            measured.append((longest, total))
            if longest * 20 < total { return }
        }
        Issue.record("the main actor was held in every import: \(measured)")
    }
}

/// Measures how long the main thread keeps others waiting, from a thread of its own. A task cannot: on a machine with
/// few cores the work it watches can have all of Swift's threads, and the task then wakes up late on a free main thread.
private final class MainThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var longest = Duration.zero, last = ContinuousClock.now, isStopped = false

    init() {
        Thread.detachNewThread { [self] in
            let answered = DispatchSemaphore(value: 0)
            while !lock.withLock({ isStopped }) {
                DispatchQueue.main.async { [self] in
                    note()
                    answered.signal()
                }
                answered.wait()
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    /// Called on the main thread. The time between two answers counts whole, so that no hold is missed or split.
    private func note() {
        let now = ContinuousClock.now
        lock.withLock {
            guard !isStopped else { return }
            longest = max(longest, now - last)
            last = now
        }
    }

    /// The longest wait, with the one that has not ended yet.
    func stop() -> Duration {
        note()
        return lock.withLock {
            isStopped = true
            return longest
        }
    }
}

/// A ZIP file with one stored file, written by hand.
private enum StoredZip {
    static func archive(name: String, _ data: Data) -> Data {
        func bytes(_ values: [(Int, Int)]) -> Data {
            Data(values.flatMap { value, count in (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } })
        }
        let file = Data(name.utf8), crc = ZipArchive.checksum(data)
        let sizes = [(crc, 4), (data.count, 4), (data.count, 4), (file.count, 2), (0, 2)]
        let local = bytes([(0x0403_4b50, 4), (20, 2), (0, 2), (0, 2), (0, 4)] + sizes) + file + data
        let directory = bytes([(0x0201_4b50, 4), (20, 2), (20, 2), (0, 2), (0, 2), (0, 4)] + sizes
            + [(0, 2), (0, 2), (0, 2), (0, 4), (0, 4)]) + file
        let end = bytes([(0x0605_4b50, 4), (0, 2), (0, 2), (1, 2), (1, 2), (directory.count, 4), (local.count, 4), (0, 2)])
        return local + directory + end
    }
}
