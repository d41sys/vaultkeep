#if os(macOS)
import Foundation

/// The items of the main list that are chosen together. Empty while fewer than two are: then there is only the
/// selected row, which also stays the one the next Shift-arrow starts from.
struct ItemChoice: Equatable {
    private(set) var ids: Set<UUID> = []
    /// Where a range starts.
    private var anchor: UUID?

    init() {}

    init(_ ids: some Sequence<UUID>) {
        set(Set(ids))
    }

    private mutating func set(_ ids: Set<UUID>) {
        self.ids = ids.count > 1 ? ids : []
    }

    /// Command-click: adds `id` to what is chosen or takes it out. Returns what to select.
    mutating func toggle(_ id: UUID, selected: UUID?) -> UUID {
        var chosen = ids.isEmpty ? Set([selected].compactMap(\.self)) : ids
        if chosen.remove(id) == nil { chosen.insert(id) }
        anchor = id
        set(chosen)
        return chosen.count == 1 ? chosen.first ?? id : id
    }

    /// Shift-click and Shift-arrow: everything in `list` from where the choice began to `id`.
    mutating func extend(to id: UUID, selected: UUID?, in list: [UUID]) {
        if ids.isEmpty { anchor = selected }
        guard let end = list.firstIndex(of: id) else { return }
        let start = anchor.flatMap(list.firstIndex) ?? end
        anchor = list[start]
        set(Set(list[min(start, end)...max(start, end)]))
    }

    /// Lets go of what the list no longer shows. Returns the item to select if it is the only one left.
    mutating func keep(_ visible: some Sequence<UUID>) -> UUID? {
        guard !ids.isEmpty else { return nil }
        let left = ids.intersection(visible)
        set(left)
        return left.count == 1 ? left.first : nil
    }

    /// What to select in `list` once `gone` has left it: the one after the last of them, or else the one before.
    static func neighbor(of gone: Set<UUID>, in list: [UUID]) -> UUID? {
        guard let last = list.lastIndex(where: gone.contains) else { return nil }
        return list[(last + 1)...].first ?? list[..<last].last { !gone.contains($0) }
    }
}
#endif
