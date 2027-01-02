import VaultCore

/// Which items the list shows and the search looks through. Only `archive`, and a kept search that asks for it, show what
/// is in the archive.
enum VaultFilter: Hashable {
    case all, favorites
    case kind(ItemKind)
    case archive
    case tag(String)
    case kept(KeptSearch)

    /// Every filter but the tags and the kept searches, in the order of the menu.
    static let fixed: [VaultFilter] = [.all, .favorites] + ItemKind.allCases.map(VaultFilter.kind) + [.archive]

    var title: String {
        switch self {
        case .all: "All Items"
        case .favorites: "Favorites"
        case .kind(let kind): kind.pluralTitle
        case .archive: "Archive"
        case .tag(let tag): tag
        case .kept(let search): search.name
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.stack"
        case .favorites: "star"
        case .kind(let kind): kind.systemImage
        case .archive: "archivebox"
        case .tag: "tag"
        case .kept: "bookmark"
        }
    }

    /// Those of `items` that the list shows. For all at once, so that the words of a kept search are read only once.
    func shown(of items: [Credential]) -> [Credential] {
        switch self {
        case .all: items.filter { !$0.archived.value }
        case .favorites: items.filter { !$0.archived.value && $0.favorite.value }
        case .kind(let kind): items.filter { !$0.archived.value && $0.kind == kind }
        case .archive: items.filter(\.archived.value)
        case .tag(let tag): items.filter { !$0.archived.value && $0.tags.value.contains(tag) }
        case .kept(let search): search.items(among: items)
        }
    }

    /// `typed` with what the filter asks for in words, so that it finds without the filter what it finds with it.
    func words(with typed: String) -> String {
        let words = switch self {
        case .all: ""
        case .favorites: "is:favorite"
        case .kind(let kind): "kind:\(kind.rawValue)"
        case .archive: "is:archived"
        // A name that cannot be written in a search is left out.
        case .tag(let tag): ItemSearch.term(forTag: tag) ?? ""
        case .kept(let search): search.text
        }
        return ItemSearch.joining(words, typed)
    }

    /// The filter to change to so that the list shows `item`.
    func showing(_ item: Credential) -> VaultFilter {
        !shown(of: [item]).isEmpty ? self : item.archived.value ? .archive : .all
    }

    /// The tags to choose from: those of the items outside the archive.
    static func tags(of items: [Credential]) -> [String] {
        Set(items.lazy.filter { !$0.archived.value }.flatMap(\.tags.value))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Said where the filter leaves nothing of `items` to show.
    func emptyTitle(for items: [Credential]) -> String {
        switch self {
        case .favorites: "No favorites yet"
        case .archive: "Nothing in the archive"
        case .kind(let kind): "No \(kind.name)s yet"
        case .all, .tag: "No items yet"
        case .kept(let search):
            // Renamed or removed on another device, for example.
            if let tag = ItemSearch(search.text).missingTag(in: items) {
                "No item has the tag “\(tag)” any more"
            } else {
                "No item fits this search now"
            }
        }
    }
}
