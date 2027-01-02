import Foundation
import Observation
import VaultCore

/// The searches the user keeps under a name on this device. Like `RecentItems` they are no part of the vault, so they are
/// never synced, exported or in a backup of it. The words say something about the vault, so they are encrypted with its key.
@MainActor @Observable
public final class KeptSearches {
    /// What `renameTag` changed, to take it back.
    public struct TagRename {
        fileprivate let old, new: String
        fileprivate var texts: [UUID: (before: String, after: String)] = [:]
    }

    /// Read only when it is asked for: nothing of it is in memory while the vault is locked.
    private var sealed: Data? {
        didSet { defaults.set(sealed, forKey: Self.key) }
    }

    @ObservationIgnored private let session: VaultSession
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "VaultKeepKeptSearches", purpose = "kept-searches"

    public init(session: VaultSession, defaults: UserDefaults) {
        self.session = session
        self.defaults = defaults
        sealed = defaults.data(forKey: Self.key)
    }

    /// The first one kept first. None while the vault is locked, or if they cannot be read.
    public var all: [KeptSearch] {
        guard let sealed, let data = session.vault?.open(sealed, for: Self.purpose) else { return [] }
        return (try? JSONDecoder().decode([KeptSearch].self, from: data)) ?? []
    }

    /// Throws a `KeptSearchProblem` if it cannot be kept beside the others.
    public func keep(_ text: String, as name: String) throws {
        try replaceAll(with: all + [KeptSearch(name: name, text: text)])
    }

    /// All of `searches` or, with an error, none of them.
    public func replaceAll(with searches: [KeptSearch]) throws {
        if let problem = searches.problem { throw problem }
        try save(searches.map { search in
            var search = search
            search.name = search.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return search
        })
    }

    /// Call when the tag was renamed in the whole vault.
    public func renameTag(_ old: String, to new: String) throws -> TagRename {
        var rename = TagRename(old: old, new: new), searches = all
        for index in searches.indices {
            let before = searches[index].text, after = ItemSearch.renamingTag(old, to: new, in: before)
            guard after != before else { continue }
            searches[index].text = after
            rename.texts[searches[index].id] = (before, after)
        }
        if !rename.texts.isEmpty { try save(searches) }
        return rename
    }

    /// Only in the searches that were changed: another one may have had the new name before.
    public func undo(_ rename: TagRename) throws {
        guard !rename.texts.isEmpty else { return }
        var searches = all
        for index in searches.indices {
            guard let text = rename.texts[searches[index].id] else { continue }
            // Exactly as it was, unless the user has changed the words since.
            searches[index].text = searches[index].text == text.after
                ? text.before : ItemSearch.renamingTag(rename.new, to: rename.old, in: searches[index].text)
        }
        try save(searches)
    }

    private func save(_ searches: [KeptSearch]) throws {
        guard let vault = session.vault else { throw VaultSession.SessionError.locked }
        sealed = searches.isEmpty ? nil : try vault.seal(JSONEncoder().encode(searches), for: Self.purpose)
    }
}
