import Foundation
import Observation
import VaultCore

/// One import of a CSV file, from the picked file to the question whether to delete it. A lock ends it.
@MainActor
@Observable
public final class CSVImporter {
    public enum Phase {
        case idle
        case reading
        /// The file cannot be imported.
        case refused(any Error)
        case preview(ImportPreview)
        case imported(Report)
    }

    /// What an import did, without any value of the file.
    public struct Report: Sendable {
        public let added: Int
        public let updated: Int
        public let alreadySaved: Int
        /// The numbers of the rows the user skipped, and of those that could not be read.
        public let skipped: [Int]
        public let unreadable: [Int]
    }

    /// What became of the file after the import.
    public enum FileState {
        case kept
        case deleted
        /// It was no longer there.
        case gone
        /// It no longer holds what was imported, so it was left alone.
        case changed
        case notDeleted(any Error)
    }

    public private(set) var phase = Phase.idle
    public private(set) var fileName = ""
    public private(set) var fileState = FileState.kept
    /// Why the last attempt to save failed. Nothing was imported then.
    public private(set) var saveError: (any Error)?
    /// While the logins are being saved, which blocks the window.
    public private(set) var isSaving = false
    /// By row number; a conflict without one is added as new.
    public var choices: [Int: ConflictChoice] = [:]

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var digest = Data()
    @ObservationIgnored private var contents: CSVImport?
    /// The `session.revision` the preview was made from.
    @ObservationIgnored private var revision = 0
    /// Raised by `close`, so that what is still reading comes to nothing.
    @ObservationIgnored private var generation = 0

    public init(session: VaultSession) {
        self.session = session
        session.onLock { [weak self] in self?.close() }
    }

    /// Forgets the file and everything read from it.
    public func close() {
        generation += 1
        phase = .idle
        (file, contents, saveError, isSaving) = (nil, nil, nil, false)
        (fileName, fileState, choices, digest) = ("", .kept, [:], Data())
    }

    public func open(_ url: URL) async {
        guard session.vault != nil else { return }
        close()
        let generation = generation
        // Deleting a link would leave the file with the passwords.
        let url = url.resolvingSymlinksInPath()
        (phase, file, fileName) = (.reading, url, url.lastPathComponent)
        do {
            let (contents, digest) = try await Self.read(url)
            guard generation == self.generation else { return }
            (self.contents, self.digest) = (contents, digest)
            await compare()
        } catch {
            if generation == self.generation { phase = .refused(error) }
        }
    }

    /// Makes the preview, and again when the vault changed since the last one.
    public func compare() async {
        let generation = generation
        while generation == self.generation, let contents, let vault = session.vault {
            if case .preview = phase, revision == session.revision { return }
            let revision = session.revision
            let preview = await Self.preview(contents, against: vault.credentials)
            guard generation == self.generation, revision == session.revision else { continue }
            // A choice was made for one login. It does not carry over to another.
            if case .preview(let shown) = phase {
                let before = Dictionary(uniqueKeysWithValues: shown.conflicts.map { ($0.number, $0.existing.id) })
                let now = Dictionary(uniqueKeysWithValues: preview.conflicts.map { ($0.number, $0.existing.id) })
                choices = choices.filter { before[$0.key] == now[$0.key] }
            }
            self.revision = revision
            phase = .preview(preview)
        }
    }

    /// Saves what the preview shows, in one batch. Saves nothing if the preview is behind the vault: `compare` then
    /// shows what the import would do now.
    public func importLogins() async {
        guard case .preview = phase, !isSaving else { return }
        let generation = generation
        isSaving = true
        // The save blocks the window, which first gets a moment to show that it is saving.
        try? await Task.sleep(for: .milliseconds(50))
        // A lock, or another file, in that moment: nothing of this one is saved.
        guard generation == self.generation, case .preview(let preview) = phase else { return }
        defer { isSaving = false }
        saveError = nil
        do {
            // Another process may have saved some of these logins meanwhile.
            try session.ensureSaved()
            guard revision == session.revision else { return }
            let batch = preview.batch(choices: choices)
            let added = batch.added.isEmpty && batch.updated.isEmpty ? 0 : try session.apply(batch).count
            phase = .imported(Report(
                added: added, updated: batch.added.count + batch.updated.count - added,
                alreadySaved: preview.alreadySaved.count,
                skipped: preview.conflicts.map(\.number).filter { choices[$0] == .skip },
                unreadable: preview.unreadable))
            contents = nil
        } catch {
            saveError = error
        }
    }

    /// Deletes the imported file, not to the Trash, if it still holds what was imported.
    public func deleteFile() {
        guard case .imported = phase, let file else { return }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
            guard VaultSession.digest(try Data(contentsOf: file)) == digest else {
                fileState = .changed
                return
            }
            try FileManager.default.removeItem(at: file)
            fileState = .deleted
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            fileState = .gone
        } catch {
            fileState = .notDeleted(error)
        }
    }

    private nonisolated static func read(_ url: URL) async throws -> (CSVImport, Data) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Looked at first, so that a huge file is not read into memory, nor anything without an end.
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        guard values.fileSize ?? 0 <= CSVImport.byteLimit else { throw ImportError.tooLarge }
        let data = try Data(contentsOf: url)
        return (try CSVImport(data), VaultSession.digest(data))
    }

    private nonisolated static func preview(_ contents: CSVImport,
                                            against logins: [Credential]) async -> ImportPreview {
        contents.preview(against: logins)
    }
}
