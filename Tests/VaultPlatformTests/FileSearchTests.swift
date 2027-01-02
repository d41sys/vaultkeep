#if os(macOS)
import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

@MainActor
@Suite struct FileSearchTests {
    private let folder = TemporaryVaultFolder()
    private let session: VaultSession
    private let search: FileSearch

    init() async throws {
        try folder.saveExampleVault()
        session = folder.session()
        search = FileSearch(session: session)
        try await session.unlock(password: TemporaryVaultFolder.password)
        try session.add(CredentialDraft(title: "Mail", password: "blue-Kettle-7"))
    }

    private func write(_ text: String, _ path: String) throws {
        let url = folder.downloads.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func look() async {
        search.search(folder.downloads)
        await search.task?.value
    }

    @Test func onlyTheFilesWithPasswordsAreFound() async throws {
        try write("name,url,username,password,note\nA,https://a.example,ada,pw1,\n", "Chrome Passwords.csv")
        try write("remember: blue-Kettle-7", "notes/mine.txt")
        try write("API_TOKEN=abcdefghijkl", "work/app/.env")
        try write("nothing here", "letter.txt")
        try write("blue-Kettle-7", "work/node_modules/a.js")
        try write("blue-Kettle-7", "work/.git/config")
        try FileManager.default.createSymbolicLink(at: folder.downloads.appending(path: "link.txt"),
                                                   withDestinationURL: folder.downloads.appending(path: "notes/mine.txt"))
        await look()
        #expect(search.phase == .done && search.looked == 4 && search.unreadable == 0)
        #expect(Dictionary(uniqueKeysWithValues: search.found.map { ($0.name, $0.place) })
                == ["Chrome Passwords.csv": "", "mine.txt": "notes", ".env": "work/app"])
        #expect(search.found.first { $0.name == "mine.txt" }?.secrets == FileSecrets(vaultPasswords: 1))
    }

    @Test func aFileIsDeletedOnlyIfItIsStillTheSame() async throws {
        try write("blue-Kettle-7", "a.txt")
        try write("blue-Kettle-7", "b.txt")
        await look()
        let a = try #require(search.found.first { $0.name == "a.txt" }), b = try #require(search.found.first { $0.name == "b.txt" })
        try write("something else entirely", "a.txt")
        #expect(throws: FileSearch.DeleteError.changed) { try search.delete(a) }
        #expect(try search.delete(b))
        #expect(search.found == [a])
        #expect(FileManager.default.fileExists(atPath: a.url.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: b.url.path(percentEncoded: false)))
        // Moved: it is not deleted, and nobody is told that it was.
        let moved = a.url.appendingPathExtension("bak")
        try FileManager.default.moveItem(at: a.url, to: moved)
        #expect(try !search.delete(a))
        #expect(search.found.isEmpty && FileManager.default.fileExists(atPath: moved.path(percentEncoded: false)))
    }

    @Test func aFileThatCannotBeReadIsCounted() async throws {
        try write("blue-Kettle-7", "closed.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.downloads.appending(path: "closed.txt").path(percentEncoded: false))
        await look()
        #expect(search.found.isEmpty && search.unreadable == 1)
    }

    @Test func stoppingAndLockingEndIt() async throws {
        for number in 0..<2000 { try write("blue-Kettle-7", "many/\(number).txt") }
        search.search(folder.downloads)
        search.stop()
        await search.task?.value
        #expect(search.phase == .stopped && search.looked < 2000)
        await look()
        #expect(search.found.count == 2000)
        session.lock()
        #expect(search.phase == .idle && search.found.isEmpty && search.folder == nil)
        search.search(folder.downloads)
        #expect(search.phase == .idle)
    }
}
#endif
