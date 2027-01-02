import Foundation
import VaultCore
import VaultPlatform

/// What the open editor holds and the vault does not have yet. A lock closes the editor, and nobody can be asked then: what
/// was typed is sealed with the key of the vault, and the next unlock opens the editor with it again. Never on disk.
@MainActor
final class UnsavedForm {
    struct Contents: Codable, Equatable {
        /// Nil for a new item.
        var itemID: UUID?
        /// What the form opened with.
        var original: CredentialDraft
        var draft: CredentialDraft
        /// A tag that is typed and not added yet.
        var newTag = ""
        var savedFields: [CustomField] = []
        var isCopy = false
        var leftBehind: String?
    }

    /// Of the open editor. Nil if nothing is lost when it closes.
    var contents: Contents?
    private var sealed: Data?
    private let session: VaultSession
    private static let purpose = "unsaved-form"

    init(session: VaultSession) {
        self.session = session
        session.onDiscard { [weak self] in self?.seal() }
    }

    /// Whether quitting now would lose something.
    var isHolding: Bool { contents != nil || sealed != nil }

    /// What the last lock closed, once. Nil also for what was typed into another vault.
    func takeBack() -> Contents? {
        guard let sealed, let vault = session.vault else { return nil }
        self.sealed = nil
        guard let data = vault.open(sealed, for: Self.purpose),
              var contents = try? JSONDecoder().decode(Contents.self, from: data) else { return nil }
        // Gone meanwhile, by sync or with a backup that was put back: what was typed is a new item then.
        if let id = contents.itemID, vault[id] == nil { contents.itemID = nil }
        return contents
    }

    private func seal() {
        guard let contents else { return }
        self.contents = nil
        sealed = try? session.vault?.seal(JSONEncoder().encode(contents), for: Self.purpose)
    }
}
