import Foundation
import Observation
import VaultCore

/// One export of the logins to a CSV file: the warning, the system's confirmation, the choice of a place, the file.
/// A lock ends it, and nothing is written.
@MainActor
@Observable
public final class CSVExporter {
    public enum Phase {
        case idle
        case warning
        /// The system's confirmation or the choice of a place is up.
        case exporting
        /// `refusal` is why VaultKeep cannot import the file it wrote.
        case saved(URL, refusal: ImportError?)
        case failed(any Error)
    }

    public private(set) var phase = Phase.idle

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let authentication: DeviceOwnerAuthentication
    /// Asks where the file goes; nil if the user cancels. Cancelling the task takes the question down.
    @ObservationIgnored private let chooseDestination: @MainActor () async -> URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(session: VaultSession, authentication: DeviceOwnerAuthentication = DeviceOwnerAuthentication(),
                chooseDestination: @escaping @MainActor () async -> URL?) {
        self.session = session
        self.authentication = authentication
        self.chooseDestination = chooseDestination
        session.onLock { [weak self] in self?.close() }
    }

    /// Shows the warning. Does nothing while the vault is locked.
    public func start() {
        if case .exporting = phase { return }
        guard session.vault != nil else { return }
        phase = .warning
    }

    public func close() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    /// The user's yes to the warning. A click is not enough to get every password, so the system asks who they are.
    public func export() async {
        guard case .warning = phase else { return }
        phase = .exporting
        session.noteActivity()
        let task = Task { await run() }
        self.task = task
        await task.value
    }

    /// The task is cancelled once the export is closed, also by a lock: nothing may happen after that.
    private func run() async {
        let confirmed = await authentication.confirm("export all your passwords to a plain-text file")
        guard !Task.isCancelled else { return }
        guard confirmed else {
            phase = .warning
            return
        }
        session.noteActivity()
        let url = await chooseDestination()
        guard !Task.isCancelled, let vault = session.vault else { return }
        guard let url else {
            phase = .idle
            return
        }
        session.noteActivity()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let (data, refusal) = try await Self.file(of: vault.credentials)
            guard !Task.isCancelled else { return }
            let file = try await Self.write(data, for: url)
            defer { Self.discard(file) }
            // Looked at right before the file gets its name, with nothing to wait for in between.
            guard !Task.isCancelled else { return }
            // Not `replaceItemAt`, which would give the new file the permissions of the one it replaces.
            guard rename(file.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
                throw Self.posixError()
            }
            phase = .saved(url, refusal: refusal)
        } catch {
            if !Task.isCancelled { phase = .failed(error) }
        }
    }

    /// The file, and why VaultKeep could not import it, found by reading it: the user may rely on getting it back.
    private nonisolated static func file(of logins: [Credential]) async throws -> (Data, ImportError?) {
        let data = try CSVExport.data(logins)
        do {
            _ = try CSVImport(data)
            return (data, nil)
        } catch {
            return (data, error)
        }
    }

    /// Writes a new file that only the user can read, to be moved to `url`. Off the main actor: a slow disk must not
    /// freeze the window.
    private nonisolated static func write(_ data: Data, for url: URL) async throws -> URL {
        // On the volume of `url`, and a place the sandbox lets the app write to.
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: url, create: true)
        let file = folder.appending(path: url.lastPathComponent)
        do {
            let descriptor = open(file.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw posixError() }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            discard(file)
            throw error
        }
        return file
    }

    /// Removes what `write` made, whether or not the file is still in it.
    private nonisolated static func discard(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private nonisolated static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
