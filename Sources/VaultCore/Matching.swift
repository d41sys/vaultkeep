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
            "\(isSecure ? "https" : "http")://\(host)\(port.map { ":\($0)" } ?? "")"
        }
    }

    private static let twoLabelPublicSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "com.au", "net.au", "org.au",
        "co.jp", "ne.jp", "or.jp",
        "com.br", "com.cn", "co.nz", "co.in", "com.mx",
        "co.kr", "com.tw", "com.sg", "com.hk", "co.za",
        "co.il", "com.ar", "com.tr", "com.ua", "com.vn",
        "co.id", "co.th",
    ]

    /// Parses "https://www.Example.com/login", "example.com" or "example.com:8443".
    public static func site(_ string: String) -> Site? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme), var host = comps.host?.lowercased(), !host.isEmpty,
              let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return nil }
        guard !host.contains("..") else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !host.isEmpty, !labels.contains(where: \.isEmpty) else { return nil }
        if host.hasPrefix("www.") {
            let stripped = String(host.dropFirst(4))
            let strippedLabels = stripped.split(separator: ".", omittingEmptySubsequences: false)
            if strippedLabels.count >= 2, !twoLabelPublicSuffixes.contains(stripped) {
                host = stripped
            }
        }
        let isSecure = scheme == "https"
        return Site(host: host, isSecure: isSecure, port: comps.port == (isSecure ? 443 : 80) ? nil : comps.port)
    }

    /// True when two normalized hosts are identical or one is a subdomain of the other.
    public static func hostsOverlap(_ a: String, _ b: String) -> Bool {
        a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    /// True when appending `site` to a login that already has `existingURLs` would downgrade an HTTPS URL
    /// for an overlapping host to plain HTTP.
    public static func isInsecureDowngrade(adding site: Site, to existingURLs: [String]) -> Bool {
        guard !site.isSecure else { return false }
        return existingURLs.compactMap(Self.site).contains { saved in
            saved.isSecure && hostsOverlap(saved.host, site.host)
        }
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
        if r.host.hasSuffix("." + s.host) { return .subdomain }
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
            return hosts.contains { h in draftHosts.contains { $0 == h || $0.hasSuffix("." + h) || h.hasSuffix("." + $0) } }
        }
    }

    /// Remembers that the user picked this login for `url` (self-learning AutoFill). No-op if it already matches
    /// or would downgrade an existing HTTPS URL for an overlapping host to plain HTTP.
    public func learn(url: String, for id: UUID) throws {
        guard let c = self[id] else { throw VaultError.unknownRecord(id) }
        guard let site = URLMatcher.site(url) else { return }
        guard !c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: url) != nil }) else { return }
        guard !URLMatcher.isInsecureDowngrade(adding: site, to: c.urls.value) else { return }
        var draft = CredentialDraft(c)
        draft.urls.append(site.origin)
        try update(id, to: draft)
    }
}
