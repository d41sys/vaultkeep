import Foundation

/// One change to several items, made in one save.
public struct ItemEdits: Sendable, Equatable {
    public enum Change: Sendable, Equatable {
        case setFavorite(Bool)
        case setArchived(Bool)
        /// Into Recently Deleted, or back out of it.
        case setDeleted(Bool)
        case addTag(String)
        case removeTag(String)
    }

    public let change: Change
    public let ids: [UUID]
    /// Where the tag stood in the items that had it, so that it goes back there.
    fileprivate var tagPlaces: [UUID: Int] = [:]

    public init(_ change: Change, of ids: [UUID]) {
        self.change = change
        self.ids = ids
    }

    /// Takes this back, as `UnlockedVault.effective` returned it: an item that was as wanted before stays so. What else
    /// changed in the items since is kept.
    public var undo: ItemEdits {
        let opposite: Change = switch change {
        case .setFavorite(let value): .setFavorite(!value)
        case .setArchived(let value): .setArchived(!value)
        case .setDeleted(let value): .setDeleted(!value)
        case .addTag(let tag): .removeTag(tag)
        case .removeTag(let tag): .addTag(tag)
        }
        var undo = ItemEdits(opposite, of: ids)
        undo.tagPlaces = tagPlaces
        return undo
    }

    /// Makes the change in `draft`. Deleting is no value of a draft.
    fileprivate func edit(_ draft: inout CredentialDraft, of id: UUID) {
        switch change {
        case .setFavorite(let value): draft.favorite = value
        case .setArchived(let value): draft.archived = value
        case .setDeleted: break
        case .addTag(let tag):
            if !draft.tags.contains(tag) {
                draft.tags.insert(tag, at: min(tagPlaces[id] ?? draft.tags.count, draft.tags.count))
            }
        case .removeTag(let tag): draft.tags.removeAll { $0 == tag }
        }
    }
}

extension UnlockedVault {
    /// The part of `edits` that would change something now: without items that are gone or already as wanted.
    public func effective(_ edits: ItemEdits) -> ItemEdits {
        var effective = ItemEdits(edits.change, of: edits.ids.filter { edited($0, by: edits, stamp: nil) != nil })
        effective.tagPlaces = edits.tagPlaces
        if case .removeTag(let tag) = edits.change {
            for id in effective.ids { effective.tagPlaces[id] = self[id]?.tags.value.firstIndex(of: tag) }
        }
        return effective
    }

    /// The item as `edits` leave it, or nil if they change nothing in it. Without a stamp only to know whether they do.
    func edited(_ id: UUID, by edits: ItemEdits, stamp: Stamp?) -> Credential? {
        if case .setDeleted(let isDeleted) = edits.change {
            guard var item = isDeleted ? self[id] : deletedItem(id) else { return nil }
            if let stamp { item.setInTrash(isDeleted, stamp: stamp) }
            return item
        }
        guard var item = self[id] else { return nil }
        var draft = CredentialDraft(item)
        edits.edit(&draft, of: id)
        return item.apply(draft, stamp: stamp ?? item.lastModified) ? item : nil
    }
}
