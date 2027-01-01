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
        /// An item that has the new one too keeps that one only.
        case renameTag(String, to: String)

        /// Tags also change in Recently Deleted: an item put back must not bring an old one with it.
        fileprivate var isOfTags: Bool {
            switch self {
            case .addTag, .removeTag, .renameTag: true
            case .setFavorite, .setArchived, .setDeleted: false
            }
        }
    }

    public let change: Change
    public let ids: [UUID]
    /// Where the tag stood in the items that lost it, so that it goes back there.
    fileprivate var tagPlaces: [UUID: Int] = [:]
    fileprivate var isUndo = false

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
        case .renameTag(let old, let new): .renameTag(new, to: old)
        }
        var undo = ItemEdits(opposite, of: ids)
        undo.tagPlaces = tagPlaces
        undo.isUndo = true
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
        case .renameTag(let old, let new):
            if isUndo, let place = tagPlaces[id] {
                // It had both.
                if !draft.tags.contains(new) { draft.tags.insert(new, at: min(place, draft.tags.count)) }
            } else if let place = draft.tags.firstIndex(of: old) {
                if draft.tags.contains(new) { draft.tags.remove(at: place) } else { draft.tags[place] = new }
            }
        }
    }
}

extension UnlockedVault {
    /// The part of `edits` that would change something now: without items that are gone or already as wanted.
    public func effective(_ edits: ItemEdits) -> ItemEdits {
        var effective = ItemEdits(edits.change, of: edits.ids.filter { edited($0, by: edits, stamp: nil) != nil })
        effective.tagPlaces = edits.tagPlaces
        effective.isUndo = edits.isUndo
        guard !edits.isUndo else { return effective }
        for id in effective.ids {
            guard let tags = (self[id] ?? deletedItem(id))?.tags.value else { continue }
            switch edits.change {
            case .removeTag(let tag): effective.tagPlaces[id] = tags.firstIndex(of: tag)
            case .renameTag(let old, let new) where tags.contains(new): effective.tagPlaces[id] = tags.firstIndex(of: old)
            default: break
            }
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
        guard var item = self[id] ?? (edits.change.isOfTags ? deletedItem(id) : nil) else { return nil }
        var draft = CredentialDraft(item)
        edits.edit(&draft, of: id)
        if item.isInTrash {
            guard draft.tags != item.tags.value else { return nil }
            item.setTagsInTrash(draft.tags, node: (stamp ?? item.lastModified).node)
            return item
        }
        return item.apply(draft, stamp: stamp ?? item.lastModified) ? item : nil
    }
}
