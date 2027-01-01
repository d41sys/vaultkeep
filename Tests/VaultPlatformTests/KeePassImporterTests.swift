import CryptoKit
import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

/// The files are those of `Tests/KeePass`, with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct KeePassImporterTests {
    let folder = TemporaryVaultFolder()

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "KeePass/\(name)"))
    }

    /// A copy the test may do anything with.
    private func file(_ name: String, as newName: String? = nil, _ data: Data? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: folder.downloads, withIntermediateDirectories: true)
        let url = folder.downloads.appending(path: newName ?? name)
        try (data ?? fixture(name)).write(to: url)
        return url
    }

    private func unlocked() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    private func isWaiting(_ importer: LoginImporter) -> Bool {
        if case .locked(isOpening: false) = importer.phase { true } else { false }
    }

    private func isIdle(_ importer: LoginImporter) -> Bool {
        if case .idle = importer.phase { true } else { false }
    }

    /// The name says nothing: the file is known by how it starts.
    @Test func aFileIsOpenedImportedAndNeverDeleted() async throws {
        let session = try await unlocked(), importer = LoginImporter(session: session)
        let url = try file("full-41.kdbx", as: "passwords.csv")

        await importer.open(url)
        #expect(isWaiting(importer) && importer.fileName == "passwords.csv")
        // A file can have an empty password, so it is tried.
        await importer.unlock(password: "")
        #expect(isWaiting(importer) && importer.unlockError as? KeePassFileError == .wrongKey)
        await importer.unlock(password: "wrong")
        #expect(isWaiting(importer))
        #expect(importer.unlockError as? KeePassFileError == .wrongKey)

        await importer.unlock(password: "mật-khẩu thử 1")
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview") }
        #expect(importer.unlockError == nil)
        #expect(preview.itemSource == .keePass && preview.added.count == 12)
        await importer.importLogins()
        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.added == 12 && report.trashed == 1 && report.attachments == 1 && report.itemSource == .keePass)
        #expect(try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password).credentials.count == 13)

        await importer.deleteFile()
        #expect(try Data(contentsOf: url) == fixture("full-41.kdbx"))
        if case .kept = importer.fileState {} else { #expect(Bool(false), "the file is not kept") }

        await importer.open(url)
        await importer.unlock(password: "mật-khẩu thử 1")
        guard case .preview(let again) = importer.phase else { return #expect(Bool(false), "no second preview") }
        #expect(again.added.isEmpty && again.completions.isEmpty && again.conflicts.isEmpty && again.alreadySaved.count == 12)
    }

    @Test func aKeyFileOpensAFileWithAndWithoutAPassword() async throws {
        let session = try await unlocked(), importer = LoginImporter(session: session)
        await importer.open(try file("keyfile.kdbx"))
        await importer.chooseKeyFile(try file("only.keyx"))
        #expect(importer.keyFileName == "only.keyx")
        await importer.unlock(password: "")
        guard case .preview = importer.phase else { return #expect(Bool(false), "no preview") }
        #expect(importer.keyFileName == nil)

        await importer.open(try file("both.kdbx"))
        await importer.chooseKeyFile(try file("only.keyx"))
        await importer.unlock(password: "both")
        #expect(importer.unlockError as? KeePassFileError == .wrongKey && importer.keyFileName == "only.keyx")
        importer.removeKeyFile()
        #expect(importer.keyFileName == nil && importer.unlockError == nil)
        await importer.chooseKeyFile(try file("both.keyx"))
        await importer.unlock(password: "both")
        guard case .preview = importer.phase else { return #expect(Bool(false), "no preview") }
    }

    @Test func aKeyFileThatCannotBeReadIsSaidAndTheOldOneStays() async throws {
        let importer = LoginImporter(session: try await unlocked())
        await importer.open(try file("both.kdbx"))
        await importer.chooseKeyFile(try file("both.keyx"))
        await importer.chooseKeyFile(folder.downloads.appending(path: "missing"))
        #expect(importer.unlockError != nil && importer.keyFileName == "both.keyx" && isWaiting(importer))
        let damaged = Data("<KeyFile><Meta><Version>2.0</Version></Meta><Key><Data Hash=\"00\">00</Data></Key></KeyFile>".utf8)
        await importer.chooseKeyFile(try file("", as: "damaged.keyx", damaged))
        #expect(importer.unlockError as? KeePassFileError == .damagedKeyFile && importer.keyFileName == "both.keyx")
        await importer.chooseKeyFile(folder.downloads)
        #expect(importer.unlockError is CocoaError)
        // An older error gives way to a newer one.
        importer.keyFileFailed(KeePassFileError.damagedKeyFile)
        #expect(importer.unlockError as? KeePassFileError == .damagedKeyFile)
        await importer.unlock(password: "wrong")
        #expect(importer.unlockError as? KeePassFileError == .wrongKey)
    }

    @Test func whatIsNotImportedFollowsTheChoices() async throws {
        let importer = LoginImporter(session: try await unlocked())
        await importer.open(try file("full-41.kdbx"))
        await importer.unlock(password: "mật-khẩu thử 1")
        await importer.importLogins()
        // The same logins with another password.
        let csv = Data("name,url,username,password,note\nNorthwind Mail,https://mail.northwind.example,mai.tran@example.com,other,\n".utf8)
        await importer.open(try file("", as: "other.csv", csv))
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview") }
        let match = try #require(preview.conflicts.first)
        #expect(importer.notImported == preview.notImported(choices: [:]))
        for choice in [ConflictChoice.skip, .update, .skip] {
            importer.choices[match.number] = choice
            let expected = preview.notImported(choices: importer.choices)
            while importer.notImported != expected { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(importer.notImported.contains { $0.what == .skipped })
        importer.close()
        #expect(importer.notImported.isEmpty)
    }

    @Test func aFileThatNoPasswordOpensIsRefusedBeforeOneIsAskedFor() async throws {
        let importer = LoginImporter(session: try await unlocked())
        for (name, data, expected) in [
            ("cut.kdbx", try fixture("full-41.kdbx").prefix(2000), KeePassFileError.damaged),
            ("empty.kdbx", Data(), .damaged), ("text.kdbx", Data("a,b".utf8), .damaged),
            ("old.kdb", Data([0x03, 0xD9, 0xA2, 0x9A, 0x65, 0xFB, 0x4B, 0xB5]), .keePass1),
        ] {
            await importer.open(try file("", as: name, data))
            guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "\(name) was not refused") }
            #expect(error as? KeePassFileError == expected)
        }
    }

    /// A file whose key takes more than a minute to make in a debug build.
    private func slowFile() throws -> Data {
        var data = try fixture("full-chacha-argon2id.kdbx")
        func little(_ number: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: number >> (8 * UInt64($0))) } }
        let end = try #require((0..<data.count - 32).first { Data(SHA256.hash(data: data.prefix($0))) == data[$0..<$0 + 32] })
        for (name, value) in [("M", UInt64(8 << 20)), ("I", 8192)] {
            let mark = Data([0x05, 1, 0, 0, 0] + Array(name.utf8) + [8, 0, 0, 0])
            let place = try #require(data.range(of: mark)).upperBound
            data.replaceSubrange(place..<place + 8, with: little(value))
        }
        data.replaceSubrange(end..<end + 32, with: Data(SHA256.hash(data: data.prefix(end))))
        return data
    }

    @Test(arguments: [true, false]) func aLockAndCancelEndTheOpening(byLock: Bool) async throws {
        let session = try await unlocked(), importer = LoginImporter(session: session)
        await importer.open(try file("", as: "slow.kdbx", slowFile()))
        #expect(isWaiting(importer))
        let opening = Task { await importer.unlock(password: "any") }
        while isWaiting(importer) { await Task.yield() }
        if byLock { session.lock() } else { importer.close() }
        #expect(isIdle(importer) && importer.fileName.isEmpty)
        // Comes back only once the work has ended, which takes a moment and not as long as the file wants.
        let time = await ContinuousClock().measure { await opening.value }
        #expect(time < .seconds(20))
        #expect(isIdle(importer) && importer.unlockError == nil)
    }
}
