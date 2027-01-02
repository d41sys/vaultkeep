import Foundation
import Observation
import VaultCore

/// One export of all items but those in Recently Deleted to a file: what the file will be, the system's confirmation,
/// the choice of a place, the file. A lock ends it, and nothing is written.
@MainActor
@Observable
public final class ItemExporter {
    public enum Format: Equatable, Sendable {
        /// Plain text.
        case csv
        /// Encrypted, with a password of its own.
        case keePass
    }

    public enum Phase {
        case idle
        case warning
        /// The system's confirmation or the choice of a place is up, or the file is made.
        case exporting
        /// `refusal` is why VaultKeep cannot import the file it wrote.
        case saved(URL, refusal: (any Error)?)
        case failed(any Error)
    }

    public private(set) var phase = Phase.idle
    public private(set) var format = Format.csv

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let authentication: DeviceOwnerAuthentication
    /// Asks where the file goes; nil if the user cancels. Cancelling the task takes the question down.
    @ObservationIgnored private let chooseDestination: @MainActor (Format) async -> URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(session: VaultSession, authentication: DeviceOwnerAuthentication = DeviceOwnerAuthentication(),
                chooseDestination: @escaping @MainActor (Format) async -> URL?) {
        self.session = session
        self.authentication = authentication
        self.chooseDestination = chooseDestination
        session.onLock { [weak self] in self?.close() }
    }

    /// Shows what the file will be. Does nothing while the vault is locked.
    public func start(_ format: Format) {
        if case .exporting = phase { return }
        guard session.vault != nil else { return }
        self.format = format
        phase = .warning
    }

    /// The user is typing in the sheet, which a lock for being idle would close.
    public func noteActivity() { session.noteActivity() }

    public func close() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    /// The user's yes to the warning. A click is not enough to get every password, so the system asks who they are.
    /// `password` is what opens the file, if it is encrypted.
    public func export(password: String = "") async {
        guard case .warning = phase, format == .csv || !password.isEmpty else { return }
        phase = .exporting
        session.noteActivity()
        let task = Task { await run(password: password) }
        self.task = task
        await task.value
    }

    /// The task is cancelled once the export is closed, also by a lock: nothing may happen after that.
    private func run(password: String) async {
        let confirmed = await authentication.confirm(
            "export all your passwords, secure notes and cards to \(format == .csv ? "a plain-text" : "an encrypted") file")
        guard !Task.isCancelled else { return }
        guard confirmed else {
            phase = .warning
            return
        }
        session.noteActivity()
        let url = await chooseDestination(format)
        guard !Task.isCancelled, let vault = session.vault else { return }
        guard let url else {
            phase = .idle
            return
        }
        session.noteActivity()
        do {
            let items = vault.items
            let (data, refusal) = switch format {
            case .csv: try await Self.csvFile(of: items)
            case .keePass: try await Self.keePassFile(of: items, password: password)
            }
            guard !Task.isCancelled else { return }
            // On the main actor, so a slow disk pauses the window: off it, quitting could leave the passwords behind.
            try UserFile.write(data, to: url)
            phase = .saved(url, refusal: refusal)
        } catch {
            if !Task.isCancelled { phase = .failed(error) }
        }
    }

    /// The file, and why VaultKeep could not import it, found by reading it: the user may rely on getting it back.
    private nonisolated static func csvFile(of items: [Credential]) async throws -> (Data, (any Error)?) {
        let data = try CSVExport.data(items)
        do {
            _ = try LoginImport(data)
            return (data, nil)
        } catch {
            return (data, error)
        }
    }

    private nonisolated static func keePassFile(of items: [Credential], password: String) async throws -> (Data, (any Error)?) {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            let data = try KeePassExport.data(items, password: password, cancellation)
            do {
                try KeePassExport.check(data, password: password, cancellation)
                return (data, nil)
            } catch let error as KeePassFileError {
                return (data, error)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
