import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// The files are written by hand with made-up data.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct OnePifImporterTests {
    let folder = TemporaryVaultFolder()
    let downloads = FileManager.default.temporaryDirectory.appending(path: "OnePifImporterTests-\(UUID().uuidString)")

    private let item = #"{"uuid":"A1","typeName":"webforms.WebForm","title":"New","location":"https://new.example","#
        + #""secureContents":{"password":"pw"}}"# + "\n***5642bee8-a5ff-11dc-8314-0800200c9a66***\n"

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = downloads.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func importer() async throws -> LoginImporter {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return LoginImporter(session: session)
    }

    private func preview(_ importer: LoginImporter) throws -> ImportPreview {
        guard case .preview(let preview) = importer.phase else {
            if case .refused(let error) = importer.phase { throw error }
            throw CocoaError(.fileReadUnknown)
        }
        return preview
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    @Test(arguments: ["export.1pif", "data.txt", "export"])
    func theFileIsReadWhateverItsName(name: String) async throws {
        let importer = try await importer()

        await importer.open(try write(item, name))

        let preview = try preview(importer)
        #expect(preview.added.map(\.draft.title) == ["New"] && preview.onePif == .file)
    }

    @Test func theFolderIsReadAndOnlyItsDataFileIsDeleted() async throws {
        let importer = try await importer()
        let data = try write(item, "Vault.1pif/data.1pif")
        let attached = try write("made up", "Vault.1pif/attachments/A1/scan.pdf")
        _ = try write("", "Vault.1pif/attachments/A1/.DS_Store")
        let picked = downloads.appending(path: "Vault.1pif", directoryHint: .isDirectory)
        // Never opened, so it need not be readable.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: attached.path(percentEncoded: false))

        await importer.open(picked)

        let preview = try preview(importer)
        #expect(preview.onePif == .folder)
        #expect(preview.attachments == [.init(number: 1, file: "scan.pdf")])
        #expect(importer.fileName == "Vault.1pif/data.1pif")

        await importer.importLogins()
        await importer.deleteFile()

        guard case .deleted = importer.fileState else { return #expect(Bool(false), "not deleted") }
        #expect(!exists(data) && exists(attached))
    }

    @Test func everyFileInTheFolderIsNamed() async throws {
        let importer = try await importer()
        _ = try write(item, "Vault.1pif/data.1pif")
        for name in ["attachments/A1/.env", "attachments/A1/scan.pdf", "attachments/A1/._scan.pdf",
                     "attachments/A1/.DS_Store", "attachments/A1/keys/id", "attachments/loose.txt", "notes.txt",
                     ".hidden", ".DS_Store"] {
            _ = try write("made up", "Vault.1pif/\(name)")
        }

        await importer.open(downloads.appending(path: "Vault.1pif", directoryHint: .isDirectory))

        let preview = try preview(importer)
        #expect(preview.attachments.map(\.file) == [".env", "keys/id", "scan.pdf"])
        let others = preview.notImported(choices: [:]).filter { $0.number == nil }.map { "\($0.what)" }
        #expect(others.count == 3)
        for name in ["loose.txt", "notes.txt", ".hidden"] { #expect(others.contains { $0.contains(name) }, "\(name)") }
    }

    /// Another program's JSON is not called a `.1pif` file, and keeps the message it had.
    @Test(arguments: ["export.json", "export.1pux"])
    func otherJSONIsNotTakenForThisFormat(name: String) async throws {
        let importer = try await importer()

        await importer.open(try write(#"{"encrypted":false,"items":[]}"#, name))

        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? OnePasswordFileError != .noItems)
    }

    @Test func aFolderWithoutTheDataFileIsRefused() async throws {
        let importer = try await importer()
        _ = try write("x", "Other/notes.txt")

        await importer.open(downloads.appending(path: "Other", directoryHint: .isDirectory))

        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? OnePasswordFileError == .noDataFile)
    }

    /// The limit is that of a 1Password export, not of a CSV file.
    @Test func aFileOverTheLimitOfACSVFileIsRead() async throws {
        let importer = try await importer()

        await importer.open(try write(item + String(repeating: " ", count: LoginImport.byteLimit), "big"))

        #expect(try preview(importer).added.count == 1)
    }

    @Test func aFileOverTheDataLimitIsRefused() async throws {
        let importer = try await importer()
        let url = try write("{", "huge.1pif")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(LoginImport.onePasswordDataLimit) + 1)
        try handle.close()

        await importer.open(url)

        guard case .refused(let error) = importer.phase else { return #expect(Bool(false), "not refused") }
        #expect(error as? OnePasswordFileError == .tooLarge)
        try FileManager.default.removeItem(at: url)
    }
}
