import Foundation
import VaultCore
import VaultPlatform

/// A change to an item that is made without asking, because it can be undone at once.
enum ItemChange: Equatable {
    case delete(UUID)
    case setArchived(UUID, Bool)

    var id: UUID {
        switch self {
        case .delete(let id), .setArchived(let id, _): id
        }
    }

    /// Said once it is made.
    var message: String {
        switch self {
        case .delete: "Moved to Recently Deleted"
        case .setArchived(_, true): "Moved to the archive"
        case .setArchived(_, false): "Taken out of the archive"
        }
    }

    @MainActor
    func make(in session: VaultSession) throws {
        switch self {
        case .delete(let id): try session.delete(id)
        case .setArchived(let id, let isArchived): try Self.setArchived(id, isArchived, in: session)
        }
    }

    @MainActor
    func undo(in session: VaultSession) throws {
        switch self {
        case .delete(let id):
            // A synced edit from another device may have brought it back already.
            if session.vault?[id] == nil { try session.restore(id) }
        case .setArchived(let id, let isArchived): try Self.setArchived(id, !isArchived, in: session)
        }
    }

    /// On top of what the item holds now: it may have changed since.
    @MainActor
    private static func setArchived(_ id: UUID, _ isArchived: Bool, in session: VaultSession) throws {
        guard let item = session.vault?[id] else { throw VaultError.unknownRecord(id) }
        var draft = CredentialDraft(item)
        draft.archived = isArchived
        try session.update(id, to: draft)
    }
}
