import VaultCore

/// Which items the list shows and the search looks through. Only `archive` shows what is in the archive.
enum VaultFilter: Hashable {
    case all, favorites
    case kind(ItemKind)
    case archive
    case tag(String)

    /// Every filter but the tags, in the order of the menu.
    static let fixed: [VaultFilter] = [.all, .favorites] + ItemKind.allCases.map(VaultFilter.kind) + [.archive]

    var title: String {
        switch self {
        case .all: "All Items"
        case .favorites: "Favorites"
        case .kind(let kind): kind.pluralTitle
        case .archive: "Archive"
        case .tag(let tag): tag
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.stack"
        case .favorites: "star"
        case .kind(let kind): kind.systemImage
        case .archive: "archivebox"
        case .tag: "tag"
        }
    }

    func includes(_ item: Credential) -> Bool {
        guard self != .archive else { return item.archived.value }
        guard !item.archived.value else { return false }
        return switch self {
        case .all, .archive: true
        case .favorites: item.favorite.value
        case .kind(let kind): item.kind == kind
        case .tag(let tag): item.tags.value.contains(tag)
        }
    }

    /// The filter to change to so that the list shows `item`.
    func showing(_ item: Credential) -> VaultFilter {
        includes(item) ? self : item.archived.value ? .archive : .all
    }

    /// The tags to choose from: those of the items outside the archive.
    static func tags(of items: [Credential]) -> [String] {
        Set(items.lazy.filter { !$0.archived.value }.flatMap(\.tags.value))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Said where the filter leaves nothing to show.
    var emptyTitle: String {
        switch self {
        case .favorites: "No favorites yet"
        case .archive: "Nothing in the archive"
        case .kind(let kind): "No \(kind.name)s yet"
        case .all, .tag: "No items yet"
        }
    }
}
