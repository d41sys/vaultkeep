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

extension ItemEdits {
    /// Said once they are made.
    var message: String {
        guard !ids.isEmpty else {
            return if case .addTag(let tag) = change { "All of them have “\(tag)” already" } else { "Nothing to change" }
        }
        let items = "\(ids.count) item\(ids.count == 1 ? "" : "s")"
        return switch change {
        case .setFavorite(true): "Added \(items) to favorites"
        case .setFavorite(false): "Removed \(items) from favorites"
        case .setArchived(true): "Moved \(items) to the archive"
        case .setArchived(false): "Took \(items) out of the archive"
        case .setDeleted(true): "Moved \(items) to Recently Deleted"
        case .setDeleted(false): "Put back \(items)"
        case .addTag(let tag): "Added “\(tag)” to \(items)"
        case .removeTag(let tag): "Removed “\(tag)” from \(items)"
        case .renameTag(let old, let new): "Renamed “\(old)” to “\(new)” in \(items)"
        }
    }
}
