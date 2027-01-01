import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// All data is made up. The system's dialog and the save panel are stood in for.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ItemExporterTests {
    @MainActor
    private final class App {
        let folder = TemporaryVaultFolder()
        let downloads = FileManager.default.temporaryDirectory.appending(path: "ItemExporterTests-\(UUID().uuidString)")
        let dialog: Dialog
        let session: VaultSession
        /// What the save panel does. It answers with `file` unless a test says otherwise.
        var panel: @MainActor () async -> URL?
        private(set) var panelsShown = 0
        lazy var exporter = ItemExporter(session: session, authentication: DeviceOwnerAuthentication { [dialog] in dialog }) {
            [unowned self] _ in
            panelsShown += 1
            return await panel()
        }

        var file: URL { downloads.appending(path: "export.csv") }

        init(_ behaviour: Dialog.Behaviour = .confirms) async throws {
            dialog = Dialog(behaviour)
            try folder.saveExampleVault()
            session = folder.session()
            try await session.unlock(password: TemporaryVaultFolder.password)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            let file = downloads.appending(path: "export.csv")
            panel = { file }
        }

        deinit {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: downloads.path(percentEncoded: false))
            try? FileManager.default.removeItem(at: downloads)
        }

        func filesInDownloads() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: downloads.path(percentEncoded: false))
        }

        func mode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int
        }
    }

    private func isIdle(_ exporter: ItemExporter) -> Bool { if case .idle = exporter.phase { true } else { false } }
    private func isWarning(_ exporter: ItemExporter) -> Bool { if case .warning = exporter.phase { true } else { false } }

    @Test func afterTheConfirmationTheFileIsWrittenForTheUserAlone() async throws {
        let app = try await App()
        // Of a file that is replaced, the new one does not take over who may read it.
        try Data("old".utf8).write(to: app.file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: app.file.path(percentEncoded: false))

        app.exporter.start(.csv)
        #expect(isWarning(app.exporter))
        #expect(app.dialog.reasons.isEmpty)
        await app.exporter.export()

        #expect(app.dialog.reasons.count == 1)
        if case .saved(let url, refusal: nil) = app.exporter.phase { #expect(url == app.file) } else { Issue.record("not saved") }
        #expect(try app.mode() == 0o600)
        #expect(try LoginImport(Data(contentsOf: app.file)).preview(against: []).added.map(\.draft.title) == ["Example"])
        #expect(try app.filesInDownloads() == ["export.csv"])
    }

    @Test func aKeePassFileOpensWithThePasswordItWasGiven() async throws {
        let app = try await App()
        app.exporter.start(.keePass)
        // Nothing is asked for a file that nothing would protect.
        await app.exporter.export()
        #expect(isWarning(app.exporter) && app.dialog.reasons.isEmpty)
        await app.exporter.export(password: "for-the-file")

        #expect(app.dialog.reasons.count == 1)
        if case .saved(let url, refusal: nil) = app.exporter.phase { #expect(url == app.file) } else { Issue.record("not saved") }
        #expect(try app.mode() == 0o600)
        let file = try KeePassFile(Data(contentsOf: app.file))
        let logins = try file.logins(password: "for-the-file", keyFile: nil, CancellationFlag())
        #expect(logins.preview(against: []).added.map(\.draft.title) == ["Example"])
        #expect(throws: KeePassFileError.wrongKey) {
            try file.logins(password: TemporaryVaultFolder.password, keyFile: nil, CancellationFlag())
        }
    }

    private func refusal(_ exporter: ItemExporter) -> ImportError? {
        if case .saved(_, let refusal) = exporter.phase { refusal as? ImportError } else { nil }
    }

    @Test func aFileWithANULCharacterIsSavedAndSaidToBeOneThatCannotBeImported() async throws {
        let app = try await App()
        app.session.vault?.add(CredentialDraft(title: "Nul", password: "a\0b"))

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(refusal(app.exporter) == .notText)
        #expect(try Data(contentsOf: app.file).contains(0))
    }

    @Test func aFileWithTooManyLoginsIsSavedAndSaidToBeOneThatCannotBeImported() async throws {
        let app = try await App()
        let drafts = (0..<LoginImport.rowLimit).map { CredentialDraft(title: "\($0)", password: "p") }
        app.session.vault?.apply(LoginBatch(added: drafts))

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(refusal(app.exporter) == .tooManyRows)
        #expect(try app.filesInDownloads() == ["export.csv"])
    }

    @Test func withoutTheConfirmationThereIsNoPanelAndNoFile() async throws {
        let app = try await App(.refuses)

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(isWarning(app.exporter))
        #expect(app.panelsShown == 0)
        #expect(try app.filesInDownloads().isEmpty)
    }

    @Test func cancellingThePanelWritesNothing() async throws {
        let app = try await App()
        app.panel = { nil }

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(isIdle(app.exporter))
        #expect(try app.filesInDownloads().isEmpty)
    }

    @Test func aLockedVaultCannotBeExported() async throws {
        let app = try await App()
        app.session.lock()

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(isIdle(app.exporter))
        #expect(app.dialog.reasons.isEmpty)
    }

    @Test func aLockTakesTheConfirmationDownAndCancels() async throws {
        let app = try await App(.staysOpen)
        app.exporter.start(.csv)
        let export = Task { await app.exporter.export() }
        while app.dialog.reasons.isEmpty { await Task.yield() }

        app.session.lock()
        await export.value

        #expect(app.dialog.wasTakenDown)
        #expect(isIdle(app.exporter))
        #expect(app.panelsShown == 0)
        #expect(try app.filesInDownloads().isEmpty)
    }

    @Test(arguments: [false, true])
    func aLockWhileThePlaceIsChosenCancels(unlockedAgain: Bool) async throws {
        let app = try await App()
        app.panel = { [unowned app] in
            app.session.lock()
            if unlockedAgain { try? await app.session.unlock(password: TemporaryVaultFolder.password) }
            return app.file
        }

        app.exporter.start(.csv)
        await app.exporter.export()

        #expect(isIdle(app.exporter))
        #expect(try app.filesInDownloads().isEmpty)
    }

    @Test func aFailureLeavesNoPartOfAFileAndKeepsTheOldOne() async throws {
        let app = try await App()
        try Data("old".utf8).write(to: app.file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: app.downloads.path(percentEncoded: false))

        app.exporter.start(.csv)
        await app.exporter.export()

        if case .failed = app.exporter.phase {} else { Issue.record("not failed") }
        #expect(try app.filesInDownloads() == ["export.csv"])
        #expect(try Data(contentsOf: app.file) == Data("old".utf8))
    }
}
