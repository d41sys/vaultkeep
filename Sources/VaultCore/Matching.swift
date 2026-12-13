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
            let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return "\(isSecure ? "https" : "http")://\(formattedHost)\(port.map { ":\($0)" } ?? "")"
        }
    }

    /// Parses "https://www.Example.com/login", "example.com" or "example.com:8443".
    public static func site(_ string: String) -> Site? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme),
              comps.user == nil, comps.password == nil,
              let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = comps.host?.lowercased(), !host.isEmpty
        else { return nil }
        if let port = comps.port, !(1...65535).contains(port) { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains(".."),
              let decodedHost = host.removingPercentEncoding,
              !decodedHost.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              })
        else { return nil }
        if host.hasPrefix("www."), host.dropFirst(4).contains(".") {
            host.removeFirst(4)
        }
        let isSecure = scheme == "https"
        return Site(host: host, isSecure: isSecure, port: comps.port == (isSecure ? 443 : 80) ? nil : comps.port)
    }

    /// True when `child` is a proper subdomain of `parent` for hosts that can legitimately have subdomains.
    /// Rejects single-label hosts (`localhost`, bare TLDs), IPv6 addresses, and hosts whose last label is
    /// all ASCII digits (IPv4 addresses, shorthand numeric IPs like `10.1` or `0x7f.1`, and numeric TLDs).
    public static func isSubdomain(_ child: String, of parent: String) -> Bool {
        let childHost = child.lowercased()
        let parentHost = parent.lowercased()
        guard isSubdomainEligible(childHost), isSubdomainEligible(parentHost) else { return false }
        return childHost.hasSuffix("." + parentHost)
    }

    private static func isSubdomainEligible(_ host: String) -> Bool {
        guard !host.isEmpty,
              host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains(".."),
              !host.contains(":")
        else { return false }
        guard let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last,
              !lastLabel.isEmpty
        else { return false }
        if lastLabel.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) {
            return false
        }
        return true
    }

    public enum Match: Int, Comparable, Sendable {
        case subdomain = 1, exact = 2
        public static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
    }

    public static func match(saved: String, requested: String) -> Match? {
        guard let s = site(saved), let r = site(requested) else { return nil }
        if s.isSecure && !r.isSecure { return nil }
        guard s.port == r.port else { return nil }
        if r.host == s.host { return .exact }
        if isSubdomain(r.host, of: s.host) { return .subdomain }
        return nil
    }
}

extension UnlockedVault {
    /// Logins to offer for `url`, exact host matches first, then favorites, then by title.
    public func credentials(matching url: String) -> [Credential] {
        credentials.compactMap { c -> (Credential, URLMatcher.Match)? in
            c.urls.value.compactMap { URLMatcher.match(saved: $0, requested: url) }.max().map { (c, $0) }
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.favorite.value != b.0.favorite.value { return a.0.favorite.value }
            return a.0.title.value.localizedStandardCompare(b.0.title.value) == .orderedAscending
        }
        .map(\.0)
    }

    /// Existing logins a new draft would duplicate: same username (case-insensitive) on an overlapping site,
    /// or, when neither has a site, the same username and title.
    public func duplicates(of draft: CredentialDraft) -> [Credential] {
        let user = draft.username.lowercased()
        let draftHosts = Set(draft.urls.compactMap { URLMatcher.site($0)?.host })
        return credentials.filter { c in
            guard c.username.value.lowercased() == user else { return false }
            let hosts = Set(c.urls.value.compactMap { URLMatcher.site($0)?.host })
            if draftHosts.isEmpty && hosts.isEmpty {
                return !draft.title.isEmpty && c.title.value.caseInsensitiveCompare(draft.title) == .orderedSame
            }
            return hosts.contains { h in
                draftHosts.contains { $0 == h || URLMatcher.isSubdomain($0, of: h) || URLMatcher.isSubdomain(h, of: $0) }
            }
        }
    }

    /// Remembers that the user picked this login for `url` (self-learning AutoFill). No-op if it already matches.
    public func learn(url: String, for id: UUID) throws {
        guard let c = self[id] else { throw VaultError.unknownRecord(id) }
        guard let site = URLMatcher.site(url) else { return }
        guard !c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: url) != nil }) else { return }
        var draft = CredentialDraft(c)
        draft.urls.append(site.origin)
        try update(id, to: draft)
    }
}
