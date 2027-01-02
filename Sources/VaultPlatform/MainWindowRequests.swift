import Observation
import VaultCore

/// A menu command that the main window carries out.
public enum MainWindowRequest: Equatable, Sendable {
    case newLogin, newNote, newCard, newWithFields(FieldTemplate), findItems, paste, importFile, importCodes, exportFile(ItemExporter.Format), saveCopy, emergencySheet, manageTags
}

/// Holds a menu command until the main window takes it, because that window may have to be opened first. The last
/// one asked for wins, it is handed out once, and a lock drops it.
@MainActor
@Observable
public final class MainWindowRequests {
    private struct Pending: Equatable {
        let request: MainWindowRequest
        /// `VaultSession.lockCount` when it was asked for.
        let lockCount: Int
    }

    /// How many requests were accepted, so that the same one twice is told apart.
    public private(set) var count = 0
    private var pending: Pending?

    @ObservationIgnored private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
    }

    /// Ignored while the vault is locked.
    public func make(_ request: MainWindowRequest) {
        guard session.vault != nil else { return }
        pending = Pending(request: request, lockCount: session.lockCount)
        count &+= 1
    }

    /// The request that waits, if any and if the vault was not locked since it was made.
    public func take() -> MainWindowRequest? {
        guard let waiting = pending else { return nil }
        pending = nil
        return waiting.lockCount == session.lockCount ? waiting.request : nil
    }
}
