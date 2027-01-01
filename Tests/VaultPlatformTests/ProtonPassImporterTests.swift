import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// The files are written by hand with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ProtonPassImporterTests {
    let folder = TemporaryVaultFolder()

    private let export = """
        {"version": "1.31.0", "vaults": {"s": {"name": "Personal", "items": [
          {"state": 1, "data": {"type": "login", "metadata": {"name": "New", "note": ""}, "extraFields": [],
           "content": {"itemUsername": "bob", "password": "pw", "urls": ["https://new.example"]}}},
          {"state": 1, "data": {"type": "note", "metadata": {"name": "Door", "note": "the code"}, "extraFields": [], "content": {}}}
        ]}}}
        """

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
        let json = Data(export.utf8)
        let (importer, session, url) = try await open(
            isArchive ? StoredZip.archive(name: "Proton Pass/data.json", json) : json, isArchive ? "export.zip" : "data.json")
        let before = try #require(session.vault).items.count
        guard case .preview(let preview) = importer.phase else { return #expect(Bool(false), "no preview: \(importer.phase)") }
        #expect(preview.itemSource == .protonPass && preview.added.count == 2)

        await importer.importLogins()
        guard case .imported(let report) = importer.phase else { return #expect(Bool(false), "not imported") }
        #expect(report.added == 2 && session.vault?.items.count == before + 2)
        await importer.deleteFile()
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test(arguments: [true, false]) func anEncryptedFileIsRefused(isArchive: Bool) async throws {
        let message = Data("-----BEGIN PGP MESSAGE-----\n\nmade up\n".utf8)
        let (importer, _, _) = try await open(
            isArchive ? StoredZip.archive(name: "Proton Pass/data.pgp", message) : message, isArchive ? "export.zip" : "export.pgp")
        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? ProtonPassFileError == .encrypted)
    }
}
