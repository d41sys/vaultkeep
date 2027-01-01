import Foundation
import Observation
import VaultCore

/// One export of all items but those in Recently Deleted to a CSV file: the warning, the system's confirmation, the choice of a place, the file.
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
        let confirmed = await authentication.confirm("export all your passwords, secure notes and cards to a plain-text file")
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
        do {
            let (data, refusal) = try await Self.file(of: vault.items)
            guard !Task.isCancelled else { return }
            // On the main actor, so a slow disk pauses the window: off it, quitting could leave the passwords behind.
            try UserFile.write(data, to: url)
            phase = .saved(url, refusal: refusal)
        } catch {
            if !Task.isCancelled { phase = .failed(error) }
        }
    }

    /// The file, and why VaultKeep could not import it, found by reading it: the user may rely on getting it back.
    private nonisolated static func file(of items: [Credential]) async throws -> (Data, ImportError?) {
        let data = try CSVExport.data(items)
        do {
            _ = try LoginImport(data)
            return (data, nil)
        } catch {
            return (data, error)
        }
    }
}
