import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// The files are written by hand with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct DashlaneImporterTests {
    let folder = TemporaryVaultFolder()

    private let logins = Data("""
        username,username2,username3,title,password,note,url,category,otpUrl
        bob,bob2,,New,"a ""b"", c
        d",,https://new.example,Work,
        ann,,,Other,blue-Kettle-7,,https://other.example,,

        """.utf8)

    private func open(_ data: Data, _ name: String) async throws -> (LoginImporter, VaultSession, URL) {
        try folder.saveExampleVault()
        let session = folder.session(), url = folder.downloads.appending(path: name)
        try FileManager.default.createDirectory(at: folder.downloads, withIntermediateDirectories: true)
        try data.write(to: url)
        try await session.unlock(password: TemporaryVaultFolder.password)
        let importer = LoginImporter(session: session)
        await importer.open(url)
        return (importer, session, url)
    }

    @Test(arguments: [true, false]) func theFileIsImportedAndThenDeleted(isArchive: Bool) async throws {
        let (importer, session, url) = try await open(
            isArchive ? StoredZip.archive(name: "credentials.csv", logins) : logins, isArchive ? "export.zip" : "renamed.csv")
        let before = try #require(session.vault).items.count
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview: \(importer.phase)") }
        #expect(preview.itemSource == .dashlane && preview.addedKinds == [.login: 2])

        await importer.importLogins()
        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.added == 2 && session.vault?.items.count == before + 2)
        #expect(session.vault?.items.first { $0.title.value == "New" }?.password.value == "a \"b\", c\nd")

        await importer.open(url)
        guard case .preview(let again) = importer.phase else { return #expect(Bool(false), "no second preview") }
        #expect(again.importCount(choices: [:]) == 0 && again.alreadySaved.count == 2)
        await importer.importLogins()
        #expect(session.vault?.items.count == before + 2)
        await importer.deleteFile()
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    /// Known by its first line under any name, and by its name whatever is in it.
    @Test(arguments: [("---------- Dashlane Secured Export ----------\n---------- Data BEGIN ----------\nbWFkZSB1cA==\n", "export.txt"),
                      ("made up", "export.dash")])
    func anEncryptedFileIsRefused(text: String, name: String) async throws {
        let (importer, _, _) = try await open(Data(text.utf8), name)
        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? DashlaneFileError == .encrypted)
    }
}
