import Foundation
import Observation
import VaultCore

/// One import of a CSV or 1Password file, from the picked file to the question whether to delete it. A lock ends it.
@MainActor
@Observable
public final class LoginImporter {
    public enum Phase {
        case idle
        case reading
        /// The file cannot be imported.
        case refused(any Error)
        /// The file is of no known source: `assignment` says what its columns hold.
        case assigning(CSVTable)
        case preview(ImportPreview)
        case imported(Report)
    }

    /// What an import did.
    public struct Report: Sendable {
        public let added: Int
        /// The saved logins that rows of the file added to, and those the user let a row update.
        public let completed: Int
        public let updated: Int
        public let alreadySaved: Int
        /// All that the file holds and the vault did not get, and what each item is called, by its number. Names are
        /// empty where rows are told apart by their numbers.
        public let notImported: [Omission]
        public var names: [Int: String] = [:], usernames: [Int: String] = [:]
        public var alikeItems: Set<Int> = []
        public var isFromOnePassword = false

        public var skipped: [Int] { numbers(of: .skipped).sorted() }
        public var unreadable: [Int] { numbers(of: .unreadable) }
        public var trashed: Int { numbers(of: .trashed).count }
        public var attachments: Int {
            notImported.count { if case .attachment = $0.what { true } else { false } }
        }
        /// The columns of the file that were left out.
        public var leftOut: [String] {
            notImported.compactMap { if case .column(let name) = $0.what { name } else { nil } }
        }

        private func numbers(of what: Omission.What) -> [Int] {
            notImported.compactMap { $0.what == what ? $0.number : nil }
        }
    }

    /// What became of the file after the import.
    public enum FileState: Sendable {
        case kept
        /// The file is being read, to see that it is still the one that was imported.
        case deleting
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
    /// While the logins are being saved.
    public private(set) var isSaving = false
    /// The last try to import saved nothing, because the vault had changed: the preview is a new one.
    public private(set) var vaultChanged = false
    /// By row number; a match without one is treated as its `defaultChoice`.
    public var choices: [Int: ConflictChoice] = [:]
    /// What the user says the columns of a file of no known source hold.
    public var assignment = ColumnAssignment()

    @ObservationIgnored private let session: VaultSession
    /// The file that was read, and what the user picked, which is what the access is to: the file or its folder.
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var picked: URL?
    @ObservationIgnored private var digest = Data()
    @ObservationIgnored private var contents: LoginImport?
    /// The file, if its columns are assigned by hand.
    @ObservationIgnored private var table: CSVTable?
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
        (file, picked, contents, table, saveError, isSaving, vaultChanged) = (nil, nil, nil, nil, nil, false, false)
        (fileName, fileState, choices, assignment, digest) = ("", .kept, [:], ColumnAssignment(), Data())
    }

    public func open(_ url: URL) async {
        guard session.vault != nil else { return }
        close()
        let generation = generation
        // Deleting a link would leave the file with the passwords.
        let url = url.resolvingSymlinksInPath()
        (phase, picked, fileName) = (.reading, url, url.lastPathComponent)
        do {
            let (file, digest, source) = try await Self.read(url)
            guard generation == self.generation else { return }
            (self.file, self.digest) = (source, digest)
            if source != url { fileName += "/\(source.lastPathComponent)" }
            switch file {
            case .columns(let table):
                (self.table, assignment) = (table, ColumnAssignment(suggestedFor: table.columns))
                phase = .assigning(table)
                return
            case .logins(let contents):
                self.contents = contents
            }
            await compare()
        } catch {
            if generation == self.generation { phase = .refused(error) }
        }
    }

    /// Makes the preview from the columns as they are assigned, if that can be imported.
    public func assign() async {
        guard case .assigning(let table) = phase, assignment.problem == nil else { return }
        let generation = generation
        phase = .reading
        do {
            let contents = try await Self.build(table, assignment)
            guard generation == self.generation else { return }
            self.contents = contents
            await compare()
        } catch {
            if generation == self.generation { phase = .assigning(table) }
        }
    }

    /// The user says that the first row is a login: the file has no column names and is refused.
    public func refuseFirstRow() {
        guard case .assigning = phase else { return }
        table = nil
        phase = .refused(ImportError.noHeader)
    }

    /// From the preview back to the columns. Choices made for rows are forgotten with the rows.
    public func back() {
        guard case .preview(let preview) = phase, preview.sourceName == nil, !isSaving, let table else { return }
        // A comparison that is still running must not bring the preview back.
        generation += 1
        (contents, saveError, vaultChanged, choices) = (nil, nil, false, [:])
        phase = .assigning(table)
    }

    /// Makes the preview, and again when the vault changed since the last one.
    public func compare() async {
        let generation = generation
        while generation == self.generation, !isSaving, let contents, let vault = session.vault {
            if case .preview = phase, revision == session.revision { return }
            let revision = session.revision
            let preview = await Self.preview(contents, against: vault.credentials)
            guard generation == self.generation, revision == session.revision else { continue }
            // A choice was made for one login. It does not carry over to another, or to a row that can no longer do it.
            if case .preview(let shown) = phase {
                func logins(_ preview: ImportPreview) -> [Int: String] {
                    Dictionary(uniqueKeysWithValues: (preview.completions + preview.conflicts).map {
                        ($0.number, "\($0.existing.id) \($0.completes)")
                    })
                }
                let before = logins(shown), now = logins(preview)
                choices = choices.filter { before[$0.key] == now[$0.key] }
                for match in preview.completions + preview.conflicts {
                    choices[match.number] = choices[match.number].map(match.allowed)
                }
            }
            self.revision = revision
            phase = .preview(preview)
        }
    }

    /// Saves what the preview shows, in one batch. Saves nothing if the vault now calls for another preview, which is
    /// shown instead.
    public func importLogins() async {
        guard case .preview(let shown) = phase, !isSaving, let contents, revision == session.revision else { return }
        let generation = generation, choices = choices
        isSaving = true
        (saveError, vaultChanged) = (nil, false)
        do {
            // Compared again with what the file holds: another process may have saved some of these logins.
            let done = try await session.apply { vault -> (LoginBatch, Counts)? in
                let preview = contents.preview(against: vault.credentials)
                guard preview.saysTheSame(as: shown) else { return nil }
                let batch = preview.batch(choices: choices)
                let completed = preview.completions.count {
                    $0.allowed(choices[$0.number] ?? $0.defaultChoice) == .update
                }
                return (batch, Counts(added: batch.added.count, completed: completed,
                                      updated: batch.updated.count - completed))
            }
            // A lock, or another file, meanwhile.
            guard generation == self.generation else { return }
            isSaving = false
            if let done {
                let others = done.added.count - done.result.added
                let omitted = shown.notImported(choices: choices)
                // A row that repeats a skipped one is not in the vault either.
                let repeats = Set(shown.repeats.values.joined())
                let skippedRepeats = omitted.count { $0.what == .skipped && $0.number.map(repeats.contains) == true }
                phase = .imported(Report(
                    added: done.added.count, completed: done.result.completed, updated: done.result.updated - others,
                    alreadySaved: shown.alreadySaved.count - skippedRepeats, notImported: omitted,
                    names: shown.names, usernames: shown.usernames, alikeItems: shown.alikeItems,
                    isFromOnePassword: shown.isFromOnePassword))
                (self.contents, table) = (nil, nil)
            } else {
                try session.reloadFromDisk()
                revision = -1
                await compare()
                // Not if the user has gone back to the columns meanwhile.
                if generation == self.generation { vaultChanged = true }
            }
        } catch {
            guard generation == self.generation else { return }
            isSaving = false
            saveError = error
            // `compare` holds back while saving, and the vault may have changed meanwhile.
            await compare()
        }
    }

    /// Deletes the imported file, not to the Trash, if it still holds what was imported.
    public func deleteFile() async {
        guard case .imported = phase, let file, let picked else { return }
        if case .deleting = fileState { return }
        fileState = .deleting
        let generation = generation
        let state = await Self.delete(file, in: picked, holding: digest)
        if generation == self.generation { fileState = state }
    }

    /// Off the main actor: the file is read whole, and can be gigabytes.
    private nonisolated static func delete(_ file: URL, in picked: URL, holding digest: Data?) async -> FileState {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            guard VaultSession.digest(try Data(contentsOf: file, options: .mappedIfSafe)) == digest else { return .changed }
            try FileManager.default.removeItem(at: file)
            return .deleted
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .gone
        } catch {
            return .notDeleted(error)
        }
    }

    private struct Counts: Sendable { let added, completed, updated: Int }

    private enum File: Sendable {
        /// A CSV file of no known source, whose columns have to be assigned first.
        case columns(CSVTable)
        case logins(LoginImport)
    }

    /// Also tells which file was read: the one picked, or the data file of a picked folder.
    private nonisolated static func read(_ picked: URL) async throws -> (File, Data, URL) {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        // 1Password 7 can export a folder, with the data in it and the attached files beside.
        let isFolder = try picked.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        var url = picked
        if isFolder {
            url = picked.appending(path: "data.1pif", directoryHint: .notDirectory).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw OnePasswordFileError.noDataFile
            }
        }
        // Looked at first, so that a huge file is not read into memory, nor anything without an end.
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        // A 1Password export holds the attached files too, which are not read: it is mapped, not copied into memory.
        // What the file is counts, not its name: an export can have been renamed.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 64) ?? Data()
        let isArchive = !isFolder && head.starts(with: [0x50, 0x4B, 0x03, 0x04])
        // A line of a `.1pif` file is a JSON object, which no list of column names starts like.
        let first = head.drop { [0xEF, 0xBB, 0xBF, 0x20, 0x09, 0x0D, 0x0A].contains($0) }.first
        let isPif = isFolder || !isArchive && (first == UInt8(ascii: "{") || url.pathExtension.lowercased() == "1pif")
        guard isArchive || isPif || url.pathExtension.lowercased() != "1pux" else {
            throw OnePasswordFileError.damagedArchive
        }
        let limit = isArchive ? Int(UInt32.max) : isPif ? LoginImport.onePasswordDataLimit : LoginImport.byteLimit
        guard values.fileSize ?? 0 <= limit else {
            if isArchive { throw OnePasswordFileError.fileTooLarge }
            if isPif { throw OnePasswordFileError.tooLarge }
            throw ImportError.tooLarge
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let file: File
        if isArchive {
            file = .logins(try LoginImport(onePux: data))
        } else if isPif {
            file = .logins(try LoginImport(onePif: data, attached: isFolder ? try attachedFiles(in: picked) : nil))
        } else {
            let table = try CSVTable(data)
            file = table.source == nil ? .columns(table) : .logins(try LoginImport(table))
        }
        return (file, VaultSession.digest(data), url)
    }

    /// The names of the files in the `attachments` folder of an export, by the folder of the item each is in. No file is
    /// opened.
    private nonisolated static func attachedFiles(in folder: URL) throws -> [String: [String]] {
        func entries(_ url: URL) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                        options: .skipsHiddenFiles)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        var files: [String: [String]] = [:]
        do {
            for entry in try entries(folder.appending(path: "attachments", directoryHint: .isDirectory)) {
                if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    files[entry.lastPathComponent] = try entries(entry).map(\.lastPathComponent)
                } else {
                    files["", default: []].append(entry.lastPathComponent)
                }
            }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {}
        return files
    }

    private nonisolated static func build(_ table: CSVTable,
                                          _ assignment: ColumnAssignment) async throws -> LoginImport {
        try LoginImport(table, assignment: assignment)
    }

    private nonisolated static func preview(_ contents: LoginImport,
                                            against logins: [Credential]) async -> ImportPreview {
        contents.preview(against: logins)
    }
}
