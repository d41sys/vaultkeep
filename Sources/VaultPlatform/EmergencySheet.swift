#if os(macOS)
import Foundation
import Observation
import PDFKit
import VaultCore

/// "Emergency Sheet": a page to print that says how to open the vault. It has no secret of its own. Items come on it
/// only after the master password was typed. A lock closes it.
@MainActor
@Observable
public final class EmergencySheet {
    public static let maxItems = 10

    public private(set) var isOpen = false
    /// Whether the master password was typed since the sheet was opened.
    public private(set) var showsItems = false
    public private(set) var isChecking = false
    public private(set) var problem: (any Error)?
    /// The chosen items, in the order of the choice.
    public private(set) var chosen: [UUID] = []
    /// What is printed.
    public private(set) var document: PDFDocument?

    @ObservationIgnored private var page: EmergencyPage?
    @ObservationIgnored private var paper = CGSize.zero
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private let session: VaultSession

    public init(session: VaultSession) {
        self.session = session
        session.onLock { [weak self] in self?.close() }
        session.onVaultChange { [weak self] in self?.draw() }
    }

    public func open(computer: String, folder: String?, paper: CGSize) {
        guard session.vault != nil else { return }
        close()
        self.paper = paper
        page = EmergencyPage(computer: computer, vault: session.store.vaultURL.path(percentEncoded: false),
                             backups: session.store.backupsURL.path(percentEncoded: false), folder: folder)
        isOpen = true
        draw()
    }

    public func close() {
        task?.cancel()
        task = nil
        isOpen = false
        showsItems = false
        isChecking = false
        problem = nil
        chosen = []
        page = nil
        document = nil
    }

    /// Lets the user choose items if this is the master password.
    public func check(_ password: String) {
        guard isOpen, !isChecking else { return }
        isChecking = true
        problem = nil
        task = Task {
            do {
                try await session.checkMasterPassword(password)
                guard !Task.isCancelled else { return }
                showsItems = true
            } catch {
                guard !Task.isCancelled else { return }
                problem = error
            }
            isChecking = false
        }
    }

    /// Puts an item on the page, or takes it off again.
    public func toggle(_ id: UUID) {
        guard showsItems else { return }
        session.noteActivity()
        if let index = chosen.firstIndex(of: id) {
            chosen.remove(at: index)
        } else if chosen.count < Self.maxItems {
            chosen.append(id)
        }
        draw()
    }

    private func draw() {
        guard isOpen, var page, let vault = session.vault else { return }
        page.items = chosen.compactMap { vault[$0] }.filter { !$0.isInTrash && !$0.isRemoved }
        chosen = page.items.map(\.id)
        document = PDFDocument(data: page.pdf(paper: paper))
    }
}
#endif
