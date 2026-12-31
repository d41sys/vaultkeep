import Foundation
import VaultCore

/// Saving the vault as one encrypted file, and starting from such a file, or from any backup, where there is no vault.
extension VaultSession {
    /// Far above what a vault file gets to, and small enough to read into memory.
    nonisolated static let openedFileByteLimit = 200 * 1_048_576

    /// A vault file that was opened, and is not in place yet.
    public struct OpenedFile {
        public let summary: VaultSummary
        let vault: UnlockedVault
    }

    /// Writes the vault file to `url`, byte for byte, once everything is saved. It throws, and writes nothing, if that
    /// cannot be done or if `url` is in the vault's own folder.
    public func saveEncryptedCopy(to url: URL) throws {
        guard let vault else { throw SessionError.locked }
        noteActivity()
        guard !isInVaultFolder(url) else { throw SessionError.inVaultFolder }
        try ensureSaved()
        let data = try store.load()
        // Saying that there is a copy must mean that it opens: the file may be one a newer version wrote meanwhile.
        guard try vault.openCopy(data) != nil else { throw VaultError.otherVault }
        try UserFile.write(data, to: url)
    }

    /// By the folders themselves, so that another spelling of a name or a link to the folder counts too.
    private func isInVaultFolder(_ url: URL) -> Bool {
        func identity(_ folder: URL) -> NSObject? {
            try? folder.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        }
        guard let own = identity(store.directory.resolvingSymlinksInPath()) else { return false }
        var folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
        while folder.pathComponents.count > 1 {
            if identity(folder)?.isEqual(own) == true { return true }
            folder.deleteLastPathComponent()
        }
        return false
    }

    /// Opens a vault file with its master password, for `openedFile`, only while there is no vault and no backup.
    /// Reading and key derivation run off the main actor. Throws `SessionError.locked` if `lock()` or `closeBackup()`
    /// was called meanwhile.
    public func openFile(_ url: URL, password: String) async throws {
        try expectNoVaultToReplace()
        backupRequest += 1
        let request = backupRequest, lockCountAtStart = lockCount
        let opened = try await Self.open(contentsOf: url, password: password)
        guard lockCount == lockCountAtStart, backupRequest == request else { throw SessionError.locked }
        openedFile = OpenedFile(summary: opened.summary, vault: opened)
        noteActivity()
        scheduleAutoLock()
    }

    /// Puts `openedFile` in place, once the user confirmed it, and unlocks it. If a vault or a backup is there by now,
    /// this throws `SessionError.vaultExists` and changes nothing.
    public func startFromOpenedFile() throws {
        guard let openedFile, vault == nil else { throw SessionError.locked }
        noteActivity()
        let lockCountAtStart = lockCount, store = store
        do {
            try store.replaceVault(with: openedFile.vault, beforeWriting: { willReplaceVaultFile?() },
                                   checkCurrent: { current in
                guard current == nil, try store.datedBackups().isEmpty else { throw SessionError.vaultExists }
            })
        } catch SessionError.vaultExists {
            try? reloadFromDisk()
            throw SessionError.vaultExists
        }
        _ = finishUnlock(openedFile.vault, lockCountAtStart: lockCountAtStart)
        publishAutoFill(openedFile.vault)
    }

    private nonisolated static func open(contentsOf url: URL,
                                         password: String) async throws -> sending UnlockedVault {
        try UnlockedVault.open(vaultFileData(at: url), password: password)
    }

    /// What a file the user picked holds, if it can be a vault file at all.
    nonisolated static func vaultFileData(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Looked at first, so that a huge file is not read into memory, nor anything without an end.
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, values.fileSize ?? 0 <= openedFileByteLimit else {
            throw SessionError.notAVaultFile
        }
        // From the disk, not from what the system remembers of it: a check is about what is there.
        return try Data(contentsOf: url, options: .uncached)
    }
}

/// One "Save an Encrypted Copy": the choice of a place, then the file. A lock ends it, and nothing is written.
@MainActor
public final class EncryptedCopySaver {
    private let session: VaultSession
    /// Asks where the file goes; nil if the user cancels. Cancelling the task takes the question down.
    private let chooseDestination: @MainActor () async -> URL?
    private var task: Task<URL?, any Error>?
    /// Whether the question where the file goes is up.
    public private(set) var isChoosing = false

    public init(session: VaultSession, chooseDestination: @escaping @MainActor () async -> URL?) {
        self.session = session
        self.chooseDestination = chooseDestination
        session.onLock { [weak self] in self?.task?.cancel() }
    }

    /// Returns where the copy is, or nil if none was asked for in the end. Throws if it could not be written.
    public func save() async throws -> URL? {
        guard !isChoosing, session.vault != nil else { return nil }
        isChoosing = true
        session.noteActivity()
        let task = Task { () throws -> URL? in
            defer { isChoosing = false }
            guard let url = await chooseDestination(), !Task.isCancelled else { return nil }
            try session.saveEncryptedCopy(to: url)
            return url
        }
        self.task = task
        return try await task.value
    }
}
