import Foundation

/// A search the user gave a name, to choose it again.
public struct KeptSearch: Codable, Hashable, Identifiable, Sendable, UserNamed {
    /// How many can be kept.
    public static let limit = 20

    public let id: UUID
    public var name: String
    /// What was typed, as `ItemSearch` reads it.
    public var text: String

    public init(id: UUID = UUID(), name: String, text: String) {
        self.id = id; self.name = name; self.text = text
    }

    /// Those of `items` that it finds: outside the archive, unless its words ask for what is archived.
    public func items(among items: [Credential]) -> [Credential] {
        let search = ItemSearch(text), inArchive = search.looksInArchive
        return items.filter { $0.archived.value == inArchive && $0.matches(search) }
    }
}

/// Why searches cannot be kept like this.
public enum KeptSearchProblem: Error, Equatable, Sendable {
    case tooMany, noName, nameTaken
    /// Nothing to look for, which would find every item.
    case noWords
}

extension [KeptSearch] {
    /// The first thing that stands in the way of keeping these, if anything does.
    public var problem: KeptSearchProblem? {
        if count > KeptSearch.limit { return .tooMany }
        if contains(where: { $0.name.allSatisfy(\.isWhitespace) }) { return .noName }
        if !haveOwnNames { return .nameTaken }
        return contains { ItemSearch($0.text).isEmpty } ? .noWords : nil
    }
}
