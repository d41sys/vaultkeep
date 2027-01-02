import Observation
import VaultCore

/// A menu command, or an action of Shortcuts, that the main window carries out.
public enum MainWindowRequest: Equatable, Sendable {
    case newLogin, newNote, newCard, newWithFields(FieldTemplate), findItems, paste, importFile, importCodes, exportFile(ItemExporter.Format), saveCopy, emergencySheet, manageTags
    /// Puts the words in the search field.
    case search(String)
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

    /// How often the window was asked for, so that the same request twice is told apart.
    public private(set) var count = 0
    private var pending: Pending?
    @ObservationIgnored private var isWindowWanted = false

    @ObservationIgnored private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
    }

    /// Ignored while the vault is locked.
    public func make(_ request: MainWindowRequest) {
        guard session.vault != nil else { return }
        pending = Pending(request: request, lockCount: session.lockCount)
        showWindow()
    }

    /// Asks for the window alone, also while the vault is locked: that is where it is unlocked.
    public func showWindow() {
        isWindowWanted = true
        count &+= 1
    }

    /// Whether the window was asked for since the last call. What opens it may only come to life after that, when an
    /// action of Shortcuts has started the app.
    public func takeWindow() -> Bool {
        defer { isWindowWanted = false }
        return isWindowWanted
    }

    /// The request that waits, if any and if the vault was not locked since it was made.
    public func take() -> MainWindowRequest? {
        guard let waiting = pending else { return nil }
        pending = nil
        return waiting.lockCount == session.lockCount ? waiting.request : nil
    }
}
