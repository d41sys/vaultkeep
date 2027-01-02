import Foundation

/// An address of a login that is saved with http, on the open internet. Such a page can be read and rewritten on the way.
public struct InsecureWebsite: Sendable, Hashable {
    public let login: UUID
    /// As it is saved.
    public let address: String
    /// The same with https.
    public let secure: String
    /// A server with a port of its own seldom has https on the same one, so this is not changed along with others.
    public let hasPort: Bool

    /// Those of `login`, each once.
    public static func all(of login: Credential) -> [InsecureWebsite] {
        var found: [InsecureWebsite] = []
        for address in login.urls.value.addresses {
            guard let site = URLMatcher.site(address), !site.isSecure, !isAtHome(site.host),
                  !found.contains(where: { $0.address.hasSameBytes(as: address) }), let secure = secure(address) else { continue }
            found.append(InsecureWebsite(login: login.id, address: address, secure: secure, hasPort: site.port != nil))
        }
        return found
    }

    private static func secure(_ address: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = address.range(of: "http://", options: [.caseInsensitive, .anchored]) else { return nil }
        var rest = address[scheme.upperBound...]
        // The port of http, which nobody needs to write. With https it would be a wrong one.
        let end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        if rest[..<end].hasSuffix(":80") { rest.removeSubrange(rest.index(end, offsetBy: -3)..<end) }
        return "https://\(rest)"
    }

    /// A device on a network of one's own, this Mac, or a name for tests. No certificate is given out for them.
    private static func isAtHome(_ host: String) -> Bool {
        if URLMatcher.isLocal(host) || host.trimmingCharacters(in: ["[", "]"]) == "::1" { return true }
        let labels = host.split(separator: ".")
        if labels.count == 4, labels.allSatisfy({ UInt8($0) != nil }) { return labels[0] == "127" }
        return ["localhost", "test"].contains(labels.last ?? "")
    }
}

/// What a change to https did, so that it can be taken back.
public struct SecuredWebsites: Sendable, Equatable {
    fileprivate struct Change: Sendable, Equatable {
        let login: UUID
        let before: [String]
        let after: [String]
    }

    fileprivate var changes: [Change] = []
    /// How many addresses were changed.
    public fileprivate(set) var count = 0

    public init() {}
}

extension UnlockedVault {
    /// Changes these addresses to https, as far as the logins still have them. An address that a login has with https
    /// already is not kept twice.
    public func secure(_ websites: [InsecureWebsite]) -> (LoginBatch, SecuredWebsites) {
        var batch = LoginBatch(), done = SecuredWebsites()
        for (id, wanted) in Dictionary(grouping: websites, by: \.login) {
            guard let login = self[id] else { continue }
            var draft = CredentialDraft(login), urls: [String] = [], count = 0
            for address in draft.urls.addresses {
                let change = wanted.first { $0.address.hasSameBytes(as: address) }
                if change != nil { count += 1 }
                let address = change?.secure ?? address
                if change == nil || !urls.contains(address) && !draft.urls.addresses.contains(address) { urls.append(address) }
            }
            guard count > 0 else { continue }
            done.changes.append(.init(login: id, before: draft.urls, after: urls))
            done.count += count
            draft.urls = urls
            batch.updated.append(.init(id: id, draft: draft))
        }
        return (batch, done)
    }

    /// Brings the addresses back in the logins whose addresses nobody changed since.
    public func undo(_ done: SecuredWebsites) -> LoginBatch {
        var batch = LoginBatch()
        for change in done.changes {
            guard let login = self[change.login], login.urls.value.hasSameBytes(as: change.after) else { continue }
            var draft = CredentialDraft(login)
            draft.urls = change.before
            batch.updated.append(.init(id: change.login, draft: draft))
        }
        return batch
    }
}
