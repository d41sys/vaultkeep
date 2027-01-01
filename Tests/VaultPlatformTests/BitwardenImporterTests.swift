import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// The files are written by hand with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct BitwardenImporterTests {
    let folder = TemporaryVaultFolder()

    private let export = """
        {
          "encrypted": false,
          "folders": [],
          "items": [
            {"type": 1, "name": "New", "login": {"uris": [{"uri": "https://new.example"}], "username": "bob", "password": "pw"}},
            {"type": 3, "name": "Visa", "card": {"number": "4111111111111111"}}
          ]
        }
        """

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = folder.downloads.appending(path: name)
        try FileManager.default.createDirectory(at: folder.downloads, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func session() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    @Test(arguments: ["bitwarden_export.json", "export.txt", "export"])
    func theFileIsImportedWhateverItsNameAndThenDeleted(name: String) async throws {
        let session = try await session(), importer = LoginImporter(session: session)
        let before = try #require(session.vault).items.count, url = try write(export, name)

        await importer.open(url)
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview: \(importer.phase)") }
        #expect(preview.itemSource == .bitwarden && preview.added.count == 2)
        await importer.importLogins()

        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.added == 2 && report.itemSource == .bitwarden)
        #expect(session.vault?.items.count == before + 2)
        await importer.deleteFile()
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func aBrokenOrEncryptedFileIsRefusedAndChangesNothing() async throws {
        let session = try await session(), importer = LoginImporter(session: session)
        let before = try #require(session.vault).items.count

        for (text, expected) in [(String(export.dropLast(20)), BitwardenFileError.damaged),
                                 (#"{"encrypted": true, "data": "2.x"}"#, .encrypted)] {
            await importer.open(try write(text, "bitwarden.json"))
            guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
            #expect(error as? BitwardenFileError == expected)
        }
        #expect(session.vault?.items.count == before)
    }
}
