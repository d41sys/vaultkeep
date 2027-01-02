import Foundation

/// Decides which saved logins may be offered for a page or app. Conservative on purpose (phishing protection):
/// a login saved for `example.com` fills on `example.com` and its subdomains, never on `example.com.evil.io`,
/// a login saved for an https URL never fills on plain http, and never on another port of the same host.
public enum URLMatcher {
    public struct Site: Equatable, Sendable {
        public var host: String
        public var isSecure: Bool
        /// An explicit port other than the scheme's default (443 / 80); nil for the default.
        public var port: Int?

        /// "https://example.com", or "https://example.com:8443" for a non-default port.
        public var origin: String {
            "\(isSecure ? "https" : "http")://\(place)"
        }

        /// "example.com", or "example.com:8443" for a non-default port.
        public var place: String { host + (port.map { ":\($0)" } ?? "") }
    }

    /// Parses "https://www.Example.com/login", "example.com" or "example.com:8443".
    public static func site(_ string: String) -> Site? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme), var host = comps.host?.lowercased(), !host.isEmpty,
              let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !isTooLong(host) else { return nil }
        host = withoutWWW(host)
        let isSecure = scheme == "https"
        return Site(host: host, isSecure: isSecure, port: comps.port == (isSecure ? 443 : 80) ? nil : comps.port)
    }

    /// More than the 253 characters a host name can have. Only a file made to cost time has one, in which each part is
    /// looked at again and again.
    private static func isTooLong(_ host: String) -> Bool { host.unicodeScalars.count > 253 }

    /// Whether `host` names whatever device has it on the network this Mac is in, and another one elsewhere: an address
    /// for private networks, or a name that the Internet does not give out. This Mac itself is not meant.
    public static func isLocal(_ host: String) -> Bool {
        let numbers = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        if numbers.count == 4, let a = numbers[0], let b = numbers[1], numbers[2] != nil, numbers[3] != nil {
            return a == 10 || (a == 172 && 16...31 ~= b) || (a == 192 && b == 168) || (a == 169 && b == 254)
        }
        if host.contains(":") {
            // fc00::/7 and fe80::/10
            let start = host.trimmingCharacters(in: ["[", "]"]).prefix { $0 != ":" }
            guard let first = UInt16(start, radix: 16) else { return false }
            return first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80
        }
        guard let last = host.split(separator: ".").last else { return false }
        return last == host ? host != "localhost" : ["local", "lan", "home", "internal"].contains(last) || host.hasSuffix(".home.arpa")
    }

    /// Names under which a country's sites are registered, as in "co.uk".
    static let secondLevelNames: Set<Substring> = ["co", "com", "net", "org", "gov", "edu", "ac"]

    /// `host` without "www." in front, as far as what remains is still a site of its own: "com" and "co.uk" are not,
    /// and a login saved for one would fill on every site under it.
    static func withoutWWW(_ host: String) -> String {
        guard !isTooLong(host) else { return host }
        var rest = Substring(host)
        while rest.hasPrefix("www.") {
            let shorter = rest.dropFirst(4), labels = shorter.split(separator: ".")
            guard labels.count > 1,
                  !(labels.count == 2 && labels[1].count == 2 && secondLevelNames.contains(labels[0]))
            else { break }
            rest = shorter
        }
        return String(rest)
    }

    /// The domains `host` is a subdomain of: "a.b.c" has "b.c" and "c".
    static func parents(of host: String) -> [String] {
        var labels = host.split(separator: ".")[...], parents: [String] = []
        while labels.count > 1 {
            labels.removeFirst()
            parents.append(labels.joined(separator: "."))
        }
        return parents
    }

    public enum Match: Int, Comparable, Sendable {
        case subdomain = 1, exact = 2
        public static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
    }

    public static func match(saved: String, requested: String) -> Match? {
        guard let s = site(saved), let r = site(requested), !s.isSecure || r.isSecure else { return nil }
        return place(of: r, under: s)
    }

    /// `match` whatever the schemes, for what does not fill anything: an https login is also the one of the http page.
    fileprivate static func matchOfPlace(saved: String, requested: String) -> Match? {
        guard let s = site(saved), let r = site(requested) else { return nil }
        return place(of: r, under: s)
    }

    private static func place(of requested: Site, under saved: Site) -> Match? {
        guard saved.port == requested.port else { return nil }
        if requested.host == saved.host { return .exact }
        return requested.host.hasSuffix("." + saved.host) ? .subdomain : nil
    }
}

// Where a login may be offered and filled. The browser and system AutoFill both ask here.

extension Credential {
    /// The closest way a saved address covers the page at `url`; nil where none does.
    fileprivate func match(for url: String) -> URLMatcher.Match? {
        urls.value.compactMap { URLMatcher.match(saved: $0, requested: url) }.max()
    }

    /// Whether this login is for the page at `url`: it may be suggested and filled there.
    public func fills(on url: String) -> Bool { match(for: url) != nil }

    /// How closely this login belongs to the site of the page at `url`, by host and port; nil if it is another site's.
    /// An https login belongs to its site's http page too, where it does not fill.
    public func belongs(to url: String) -> URLMatcher.Match? {
        urls.value.compactMap { URLMatcher.matchOfPlace(saved: $0, requested: url) }.max()
    }

    /// Whether the user may pick this login by hand for the page at `url`, also one it is not saved for. A login with
    /// an https address is never offered on a plain http page that no address of it covers: the network can read and
    /// rewrite such a page.
    func mayBePicked(on url: String) -> Bool {
        guard URLMatcher.site(url)?.isSecure == false else { return true }
        return fills(on: url) || !urls.value.contains { URLMatcher.site($0)?.isSecure == true }
    }
}

extension CredentialDraft {
    /// Adds `address`, the site of a page the user used this login on, unless a saved address covers it already. A login
    /// with an https address never gains an http one: it would start filling on pages the network can read and rewrite.
    public mutating func remember(_ address: String) {
        guard URLMatcher.site(address) != nil, !covers(address), !mustNotRemember(address) else { return }
        urls.append(address)
    }

    /// Whether `remember` turns `address` down: an http one that no saved address covers, for a login with an https one.
    public func mustNotRemember(_ address: String) -> Bool {
        URLMatcher.site(address)?.isSecure == false && !covers(address)
            && urls.contains { URLMatcher.site($0)?.isSecure == true }
    }

    private func covers(_ address: String) -> Bool {
        urls.contains { URLMatcher.match(saved: $0, requested: address) != nil }
    }
}

extension UnlockedVault {
    /// The login of a suggestion the system was given for `address`, if it still exists and still has that address.
    /// The system does not say which page asked, so this is all that can be checked.
    public func login(_ id: UUID, suggestedFor address: String) -> Credential? {
        guard let site = URLMatcher.site(address), let login = self[id], login.isLoginInUse,
              login.urls.value.contains(where: { URLMatcher.site($0) == site })
        else { return nil }
        return login
    }

    /// The list for a request from `pages`: the logins saved for them, in the order of the pages, then those the user
    /// may still pick by hand. `leftOut` are those a plain http page is not offered.
    public func logins(offeredOn pages: [String]) -> (matching: [Credential], others: [Credential], leftOut: [Credential]) {
        var seen = Set<UUID>()
        let offered = { (login: Credential) in pages.allSatisfy { login.mayBePicked(on: $0) } }
        let matching = pages.flatMap { credentials(matching: $0) }.filter { offered($0) && seen.insert($0.id).inserted }
        var others: [Credential] = [], leftOut: [Credential] = []
        for login in credentials where !seen.contains(login.id) {
            if offered(login) { others.append(login) } else { leftOut.append(login) }
        }
        return (matching, others, leftOut)
    }

    /// Logins to offer for `url`, exact host matches first, then favorites, then by title.
    public func credentials(matching url: String) -> [Credential] {
        credentials.compactMap { c -> (Credential, URLMatcher.Match)? in
            c.match(for: url).map { (c, $0) }
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.favorite.value != b.0.favorite.value { return a.0.favorite.value }
            return a.0.precedes(b.0)
        }
        .map(\.0)
    }

    /// Existing logins a new draft would duplicate: same username (whatever its case and the spaces around it) on an
    /// overlapping site. Of a draft without a site the title counts instead: it is the login's title, its host or a
    /// part of the host ("GitHub" for github.com), but not the last part. A login with all the same values is one too.
    /// An update goes to the first one if nobody chooses, so those with the closest username come first. Logins in the
    /// archive count, or each of them would be added a second time.
    public func duplicates(of draft: CredentialDraft) -> [Credential] {
        Self.byCloseness(Self.duplicates(of: (try? draft.cleaned()) ?? draft, among: items), to: draft.username)
            .flatMap(\.self)
    }

    /// The logins that `draft`, submitted on the page at `url`, may be a change to: its duplicates, and if the page did
    /// not say whose password it is, also those that fill there. Which one it is, `onlyLogin(for:on:)` or the user says.
    public func logins(changedBy draft: CredentialDraft, on url: String) -> [Credential] {
        let duplicates = duplicates(of: draft)
        guard draft.username.usernameKey.isEmpty else { return duplicates }
        let known = Set(duplicates.map(\.id))
        return duplicates + credentials(matching: url).filter { !known.contains($0.id) }
    }

    /// `duplicates(of:)` for a draft read from pasted text. Whether the user confirmed its code makes no difference, nor
    /// whether they did when the login was saved.
    public func duplicates(ofPasted draft: CredentialDraft) -> [Credential] {
        var found: [Credential] = []
        for draft in ((try? draft.cleaned()) ?? draft).pastedEitherWay {
            let known = Set(found.map(\.id))
            found += Self.duplicates(of: draft, among: items).filter { !known.contains($0.id) }
        }
        return Self.byCloseness(found, to: draft.username).flatMap(\.self)
    }

    /// The logins that version 0.1 made of a secure note or card, which is `draft` as such a login: they have all its
    /// values. A tag or favorite mark can have been taken off since.
    public func logins(madeOf draft: CredentialDraft) -> [Credential] {
        let draft = (try? draft.cleaned()) ?? draft
        return duplicates(of: draft).filter {
            FilledLogin($0).lacks(draft).allSatisfy { $0 == .tags || $0 == .favorite }
        }
    }

    /// `duplicates` in groups: those with this very username, those that differ only in the spaces around it, and the
    /// others, in another case or Unicode spelling. In each, those in the archive come last. No group is empty.
    static func byCloseness(_ duplicates: [Credential], to username: String) -> [[Credential]] {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        var exact: [Credential] = [], spaced: [Credential] = [], others: [Credential] = []
        for login in duplicates {
            let saved = login.username.value
            if saved.hasSameBytes(as: username) {
                exact.append(login)
            } else if saved.trimmingCharacters(in: .whitespacesAndNewlines).hasSameBytes(as: trimmed) {
                spaced.append(login)
            } else {
                others.append(login)
            }
        }
        return [exact, spaced, others].filter { !$0.isEmpty }
            .map { group in group.filter { !$0.archived.value } + group.filter(\.archived.value) }
    }

    /// The indices of the drafts that adding them all in order, as `pastedAsNew()`, would save: they can be saved, and
    /// duplicate neither a login of the vault nor one of the drafts before them.
    public func newLogins(among drafts: [CredentialDraft]) -> [Int] {
        let byUser = Dictionary(grouping: items) { $0.username.value.usernameKey }
        var added: [String: [CredentialDraft]] = [:]
        return drafts.indices.filter { i in
            guard let eitherWay = try? drafts[i].cleaned().pastedEitherWay, let draft = eitherWay.last else { return false }
            let user = draft.username.usernameKey, hosts = Self.hosts(of: draft.urls)
            guard eitherWay.allSatisfy({ Self.duplicates(of: $0, among: byUser[user] ?? []).isEmpty }),
                  !added[user, default: []].contains(where: {
                      Self.hasSameValues($0, draft)
                          || $0.kind == draft.kind && Self.isSame(draft, at: hosts, title: $0.title, username: $0.username, urls: $0.urls,
                                                              notes: $0.notes, card: $0.card)
                  })
            else { return false }
            added[user, default: []].append(draft)
            return true
        }
    }

    /// Ids of the items in `others`, e.g. from a backup, that this vault still has outside Recently Deleted: the same
    /// record, or one that adding it would duplicate.
    public func stillHas(_ others: [Credential]) -> Set<UUID> {
        let byUser = Dictionary(grouping: items) { $0.username.value.usernameKey }
        return Set(others.filter { other in
            if self[other.id] != nil { return true }
            var candidates = byUser[other.username.value.usernameKey] ?? []
            // A login must not count as still here because a part of another one's website has its title.
            if Self.hosts(of: other.urls.value).isEmpty { candidates = candidates.filter { Self.hosts(of: $0.urls.value).isEmpty } }
            return !Self.duplicates(of: CredentialDraft(other), among: candidates).isEmpty
        }.map(\.id))
    }

    static func duplicates(of draft: CredentialDraft, among credentials: [Credential]) -> [Credential] {
        let hosts = hosts(of: draft.urls)
        return credentials.filter {
            guard $0.kind == draft.kind else { return false }
            if isSame(draft, at: hosts, title: $0.title.value, username: $0.username.value, urls: $0.urls.value,
                      notes: $0.notes.value, card: $0.card?.details ?? CardDetails()) { return true }
            return $0.username.value.usernameKey == draft.username.usernameKey && hasSameValues(CredentialDraft($0), draft)
        }
    }

    /// Whether all values are the same, but for the case of the username, the spaces around it and the archive.
    private static func hasSameValues(_ a: CredentialDraft, _ b: CredentialDraft) -> Bool {
        guard a.username.usernameKey == b.username.usernameKey else { return false }
        var a = a
        a.username = b.username
        a.archived = b.archived
        return a == b
    }

    private static func hosts(of urls: [String]) -> Set<String> { Set(urls.addresses.compactMap { URLMatcher.site($0)?.host }) }

    /// Whether `draft`, whose websites have the hosts `draftHosts`, is the item of its kind with this title, username,
    /// websites and card. Of two cards with a number each, the number tells; a secure note goes by its title, and by its
    /// text if the title only says that it has none.
    private static func isSame(_ draft: CredentialDraft, at draftHosts: Set<String>, title: String, username: String,
                               urls: [String], notes: String, card: CardDetails) -> Bool {
        guard username.usernameKey == draft.username.usernameKey else { return false }
        if draft.kind == .card, !draft.card.number.isEmpty, !card.number.isEmpty {
            return CardNumber(draft.card.number) == CardNumber(card.number)
        }
        let hosts = hosts(of: urls)
        guard draftHosts.isEmpty else {
            return hosts.contains { h in draftHosts.contains { $0 == h || $0.hasSuffix("." + h) || h.hasSuffix("." + $0) } }
        }
        let name = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return false }
        if draft.kind == .note, name == CredentialDraft.untitledNote.lowercased() {
            return name == title.lowercased() && notes == draft.notes
        }
        // `hosts` lost their "www." the same way.
        let host = URLMatcher.withoutWWW(name)
        return name == title.lowercased()
            || hosts.contains { $0 == host || $0.split(separator: ".").dropLast().contains { $0 == name } }
    }

    /// Remembers that the user picked this login for `url` (self-learning AutoFill), where `CredentialDraft.remember`
    /// allows it.
    public func learn(url: String, for id: UUID) throws {
        guard let c = self[id] else { throw VaultError.unknownRecord(id) }
        guard let site = URLMatcher.site(url) else { return }
        var draft = CredentialDraft(c)
        draft.remember(site.origin)
        guard draft.urls != c.urls.value else { return }
        try update(id, to: draft)
    }
}

extension [Credential] {
    /// The login among `logins(changedBy:on:)` that may be changed without asking which: the only one, with the draft's
    /// username and saved for the very host and port of the page at `url`. Any other choice is the user's to make.
    public func onlyLogin(for draft: CredentialDraft, on url: String) -> Credential? {
        guard count == 1, self[0].username.value.usernameKey == draft.username.usernameKey, self[0].belongs(to: url) == .exact
        else { return nil }
        return self[0]
    }
}

extension String {
    /// What tells whether two usernames are of one account: neither case nor surrounding spaces do. Only for comparing:
    /// what is stored and filled stays as it is, as a website gets the bytes.
    var usernameKey: String { trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}
