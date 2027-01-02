import Foundation
import Observation
import VaultCore

/// One import of a CSV, 1Password, Bitwarden, Proton Pass, Dashlane or KeePass file, from the picked file to the
/// question whether to delete it. A lock ends it.
@MainActor
@Observable
public final class LoginImporter {
    public enum Phase {
        case idle
        case reading
        /// The file cannot be imported.
        case refused(any Error)
        /// A KeePass file, which needs its password or key file, or is being opened with them.
        case locked(isOpening: Bool)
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
        public var sourceName: String?
        public var itemSource: ItemSource?
        public var isFromOnePassword: Bool { itemSource == .onePassword }
        /// How a file of 1Password 7 was picked, and whether its folder holds files that deleting it leaves there.
        public var onePif: OnePifPick?
        public var leavesFiles = false

        public var skipped: [Int] { numbers(of: .skipped).sorted() }
        public var unreadable: [Int] { numbers(of: .unreadable) + numbers(of: .wrongKind) }
        public var trashed: Int {
            notImported.count { omission in
                if case .folder(_, trashed: true) = omission.what { true } else { omission.what == .trashed }
            }
        }
        public var attachments: Int { notImported.attachedFiles }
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
    /// The key file chosen for a KeePass file. Only its key is kept, until the file is open.
    public private(set) var keyFileName: String?
    /// Why the KeePass file did not open, or the key file cannot be used.
    public private(set) var unlockError: (any Error)?
    /// Why the last attempt to save failed. Nothing was imported then.
    public private(set) var saveError: (any Error)?
    /// While the logins are being saved.
    public private(set) var isSaving = false
    /// The last try to import saved nothing, because the vault had changed: the preview is a new one.
    public private(set) var vaultChanged = false
    /// By row number; a match without one is treated as its `defaultChoice`.
    public var choices: [Int: ConflictChoice] = [:] {
        didSet { if choices != oldValue { listOmissions() } }
    }
    /// All that the vault would not get with these choices. There can be hundreds of thousands, so the list is made off
    /// the main actor, and for a moment after a choice it is the one before.
    public private(set) var notImported: [Omission] = []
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
    @ObservationIgnored private var keePass: KeePassFile?
    @ObservationIgnored private var keyFile: KeePassKeyFile?
    /// Ends the opening of a KeePass file, or the comparison with the vault, also the one right before the save. Each can
    /// take a minute.
    @ObservationIgnored private(set) var work: CancellationFlag?
    /// Makes the flag of an import. Tests put one here that holds the comparison.
    @ObservationIgnored var importFlag: () -> CancellationFlag = { CancellationFlag() }
    /// Runs off the main actor before the file is read to be deleted. Tests hold the deletion here.
    @ObservationIgnored var beforeDeletion: @Sendable () -> Void = {}
    /// Counts the lists of `notImported`, so that only the newest is shown.
    @ObservationIgnored private var listing = 0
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
        listing += 1
        work?.cancel()
        phase = .idle
        notImported = []
        (keePass, keyFile, keyFileName, unlockError, work) = (nil, nil, nil, nil, nil)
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
            case .keePass(let file):
                keePass = file
                phase = .locked(isOpening: false)
                return
            case .logins(let contents):
                self.contents = contents
            }
            await compare()
        } catch {
            if generation == self.generation { phase = .refused(error) }
        }
    }

    /// Takes the key file that the KeePass file needs besides its password or instead of it.
    public func chooseKeyFile(_ url: URL) async {
        guard case .locked(isOpening: false) = phase else { return }
        let generation = generation
        do {
            let key = try await Self.readKeyFile(url)
            guard generation == self.generation, case .locked(isOpening: false) = phase else { return }
            (keyFile, keyFileName, unlockError) = (key, url.lastPathComponent, nil)
        } catch {
            if generation == self.generation { unlockError = error }
        }
    }

    /// The user's choice of a key file came to nothing.
    public func keyFileFailed(_ error: any Error) {
        if case .locked(isOpening: false) = phase { unlockError = error }
    }

    public func removeKeyFile() {
        guard case .locked(isOpening: false) = phase else { return }
        (keyFile, keyFileName, unlockError) = (nil, nil, nil)
    }

    /// Opens the KeePass file and makes the preview. With a wrong password or key file it stays as it is, for another
    /// try.
    public func unlock(password: String) async {
        guard case .locked(isOpening: false) = phase, let keePass else { return }
        let generation = generation, keyFile = keyFile, opening = CancellationFlag()
        work = opening
        unlockError = nil
        phase = .locked(isOpening: true)
        do {
            let contents = try await Self.onOwnThread {
                try keePass.logins(password: password, keyFile: keyFile, opening)
            }
            guard generation == self.generation else { return }
            self.contents = contents
            (self.keePass, self.keyFile, keyFileName, work) = (nil, nil, nil, nil)
            await compare()
        } catch {
            guard generation == self.generation else { return }
            work = nil
            if case KeePassFileError.wrongKey = error {
                unlockError = error
                phase = .locked(isOpening: false)
            } else {
                (self.keePass, self.keyFile, keyFileName) = (nil, nil, nil)
                phase = .refused(error)
            }
        }
    }

    /// Not one of Swift's own threads: making the key keeps one busy for as long as the file wants.
    private nonisolated static func onOwnThread<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try body() }) }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private nonisolated static func readKeyFile(_ url: URL) async throws -> KeePassKeyFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Looked at first, so that nothing without an end is read into memory.
        let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        guard values.fileSize ?? 0 <= KeePassKeyFile.maxBytes else { throw KeePassFileError.keyFileTooLarge }
        return try KeePassKeyFile(Data(contentsOf: url))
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
        work?.cancel()
        (contents, saveError, vaultChanged, choices) = (nil, nil, false, [:])
        phase = .assigning(table)
    }

    /// Makes the preview, and again when the vault changed since the last one.
    public func compare() async {
        let generation = generation
        while generation == self.generation, !isSaving, let contents, let vault = session.vault {
            if case .preview = phase, revision == session.revision { return }
            let revision = session.revision, choices = choices, flag = CancellationFlag(), items = vault.items
            // One that is still running compares with an older vault.
            work?.cancel()
            work = flag
            let made = try? await Self.onOwnThread {
                let preview = try contents.preview(against: items, flag)
                return (preview, preview.notImported(choices: choices))
            }
            // Ended by a newer one, which shows its own, or by a close.
            guard let (preview, omitted) = made else { return }
            guard generation == self.generation, revision == session.revision else { continue }
            // A choice was made for one login. It does not carry over to another, or to a row that can no longer do it.
            if case .preview(let shown) = phase {
                func logins(_ preview: ImportPreview) -> [Int: String] {
                    Dictionary(uniqueKeysWithValues: (preview.completions + preview.conflicts).map {
                        ($0.number, "\($0.existing.id) \($0.completes)")
                    })
                }
                let before = logins(shown), now = logins(preview)
                var valid = self.choices.filter { before[$0.key] == now[$0.key] }
                for match in preview.completions + preview.conflicts {
                    valid[match.number] = valid[match.number].map(match.allowed)
                }
                self.choices = valid
            }
            self.revision = revision
            listing += 1
            notImported = omitted
            phase = .preview(preview)
            if self.choices != choices { listOmissions() }
        }
    }

    private func listOmissions() {
        guard case .preview(let preview) = phase else { return }
        listing += 1
        let listing = listing, choices = choices
        Task {
            let omitted = await Self.omissions(of: preview, choices)
            if listing == self.listing { notImported = omitted }
        }
    }

    private nonisolated static func omissions(of preview: ImportPreview, _ choices: [Int: ConflictChoice]) async -> [Omission] {
        preview.notImported(choices: choices)
    }

    /// Saves what the preview shows, in one batch. Saves nothing if the vault now calls for another preview, which is
    /// shown instead, or if `close` or a lock comes before the batch is made.
    public func importLogins() async {
        guard case .preview(let shown) = phase, !isSaving, let contents, revision == session.revision else { return }
        let generation = generation, choices = choices, flag = importFlag()
        work = flag
        isSaving = true
        (saveError, vaultChanged) = (nil, false)
        do {
            // Compared again with what the file holds: another process may have saved some of these logins.
            let done = try await session.apply { vault -> (LoginBatch, Counts)? in
                let preview = try contents.preview(against: vault.items, flag)
                guard preview.saysTheSame(as: shown) else { return nil }
                let batch = preview.batch(choices: choices)
                let completed = preview.completions.count {
                    $0.allowed(choices[$0.number] ?? $0.defaultChoice) == .update
                }
                try flag.finish()
                return (batch, Counts(added: batch.added.count, completed: completed,
                                      updated: batch.updated.count - completed))
            }
            let omitted = done == nil ? [] : await Self.omissions(of: shown, choices)
            // A lock, or another file, meanwhile.
            guard generation == self.generation else { return }
            isSaving = false
            if let done {
                let others = done.added.count - done.result.added
                // A row that repeats a skipped one is not in the vault either.
                let repeats = Set(shown.repeats.values.joined())
                let skippedRepeats = omitted.count { $0.what == .skipped && $0.number.map(repeats.contains) == true }
                phase = .imported(Report(
                    added: done.added.count, completed: done.result.completed, updated: done.result.updated - others,
                    alreadySaved: shown.alreadySaved.count - skippedRepeats, notImported: omitted,
                    names: shown.names, usernames: shown.usernames, alikeItems: shown.alikeItems,
                    sourceName: shown.sourceName, itemSource: shown.itemSource, onePif: shown.onePif, leavesFiles: shown.leavesFiles))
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

    /// Deletes the imported file, not to the Trash, if it still holds what was imported. Never a KeePass file: that is
    /// no export, but the user's other vault.
    public func deleteFile() async {
        guard case .imported(let report) = phase, report.itemSource != .keePass, let file, let picked else { return }
        if case .deleting = fileState { return }
        fileState = .deleting
        let generation = generation
        let state = await Self.delete(file, in: picked, holding: digest, after: beforeDeletion)
        if generation == self.generation { fileState = state }
    }

    /// Off the main actor: the file is read whole, and can be gigabytes.
    private nonisolated static func delete(_ file: URL, in picked: URL, holding digest: Data?,
                                                 after wait: @Sendable () -> Void) async -> FileState {
        wait()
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
        /// Its password has to be asked for first.
        case keePass(KeePassFile)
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
        let head = isFolder ? Data() : try handle.read(upToCount: 1000) ?? Data()
        if !isFolder, KeePassFile.isKeePass(head) || ["kdbx", "kdb"].contains(url.pathExtension.lowercased()) {
            guard values.fileSize ?? 0 <= KeePassFile.maxBytes else { throw KeePassFileError.tooLarge }
            // Not mapped: KeePass may save over the file while its password is being typed.
            return (.keePass(try KeePassFile(try Data(contentsOf: url))), Data(), url)
        }
        let isArchive = head.starts(with: [0x50, 0x4B, 0x03, 0x04])
        // Before its size is looked at: how to get another file helps more.
        if !isFolder, !isArchive, LoginImport.isDashlaneSecuredExport(head) || url.pathExtension.lowercased() == "dash" {
            throw DashlaneFileError.encrypted
        }
        var isPif = isFolder || !isArchive && url.pathExtension.lowercased() == "1pif"
        // Under another name, its first line tells a `.1pif` file.
        if !isArchive, !isPif, values.fileSize ?? 0 <= LoginImport.onePasswordDataLimit {
            isPif = LoginImport.isOnePif(try Data(contentsOf: url, options: .mappedIfSafe))
        }
        guard isArchive || isPif || url.pathExtension.lowercased() != "1pux" else {
            throw OnePasswordFileError.damagedArchive
        }
        let isJSON = !isArchive && !isPif
            && (url.pathExtension.lowercased() == "json" || LoginImport.startsAsJSON(head))
        let limit = isArchive ? Int(UInt32.max) : isPif ? LoginImport.onePasswordDataLimit
            : isJSON ? LoginImport.bitwardenDataLimit : LoginImport.byteLimit
        guard values.fileSize ?? 0 <= limit else {
            if isArchive { throw OnePasswordFileError.fileTooLarge }
            if isPif { throw OnePasswordFileError.tooLarge }
            if isJSON { throw BitwardenFileError.tooLarge }
            throw ImportError.tooLarge
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let file: File
        if isArchive {
            file = .logins(try LoginImport(archive: data))
        } else if isPif {
            let found = isFolder ? try folderFiles(picked) : nil
            file = .logins(try LoginImport(onePif: data, attached: found?.attached, beside: found?.beside ?? []))
        } else if isJSON {
            file = .logins(try LoginImport(json: data))
        } else if LoginImport.isPGPMessage(data) {
            throw ProtonPassFileError.encrypted
        } else {
            let table = try CSVTable(data)
            if let contents = LoginImport(dashlane: table) {
                file = .logins(contents)
            } else {
                file = table.source == nil ? .columns(table) : .logins(try LoginImport(table))
            }
        }
        return (file, VaultSession.digest(data), url)
    }

    /// The names of what an export's folder holds besides its data file: the files in `attachments`, by the folder of
    /// the item each is in, and the rest. No file is opened.
    private nonisolated static func folderFiles(_ folder: URL) throws
        -> (attached: [String: [String]], beside: [String]) {
        /// Without what the system writes on its own: `.DS_Store`, and the `._` file that goes with another one.
        func entries(_ url: URL) throws -> [(name: String, url: URL, isFolder: Bool)] {
            let found = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])
            let names = Set(found.map(\.lastPathComponent))
            return try found.filter {
                let name = $0.lastPathComponent
                return name != ".DS_Store" && !(name.hasPrefix("._") && names.contains(String(name.dropFirst(2))))
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { ($0.lastPathComponent, $0, try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true) }
        }
        /// The files of a folder, those of the folders in it by their paths. An empty folder is told as itself.
        func files(_ url: URL) throws -> [String] {
            try entries(url).flatMap { entry in
                guard entry.isFolder else { return [entry.name] }
                let inside = try files(entry.url).map { "\(entry.name)/\($0)" }
                return inside.isEmpty ? ["\(entry.name)/"] : inside
            }
        }
        var attached: [String: [String]] = [:], beside: [String] = []
        for entry in try entries(folder) where entry.name != "data.1pif" {
            guard entry.name == "attachments", entry.isFolder else {
                beside.append(entry.isFolder ? "\(entry.name)/" : entry.name)
                continue
            }
            for item in try entries(entry.url) {
                if item.isFolder {
                    let names = try files(item.url)
                    if !names.isEmpty { attached[item.name] = names }
                } else {
                    attached["", default: []].append(item.name)
                }
            }
        }
        return (attached, beside)
    }

    private nonisolated static func build(_ table: CSVTable,
                                          _ assignment: ColumnAssignment) async throws -> LoginImport {
        try LoginImport(table, assignment: assignment)
    }

}
