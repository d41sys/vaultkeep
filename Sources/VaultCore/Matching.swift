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

    /// Parses "https://www.Example.com/login", "example.com" or "example.com:8443".
    public static func site(_ string: String) -> Site? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let hasExplicitScheme = trimmed.contains("://")
        if !hasExplicitScheme, !trimmed.hasPrefix("[") {
            let authorityEnd = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
            let authority = trimmed[..<authorityEnd]
            if authority.contains("@") { return nil }
            if let colon = authority.firstIndex(of: ":") {
                let prefix = authority[..<colon].lowercased()
                guard !nonWebSchemes.contains(prefix) else { return nil }
                let portPart = authority[authority.index(after: colon)...]
                guard !portPart.isEmpty, portPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
        }
        let withScheme = hasExplicitScheme ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme), var host = comps.host?.lowercased(), !host.isEmpty,
              let scheme = comps.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return nil }
        if !hasExplicitScheme, comps.user != nil || comps.password != nil { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.contains(where: \.isEmpty) else { return nil }
        if host.hasPrefix("www.") {
            let remainder = String(host.dropFirst(4))
            if remainder.contains("."), !isTwoLabelPublicSuffix(remainder) {
                host = remainder
            }
        }
        let isSecure = scheme == "https"
        return Site(host: host, isSecure: isSecure, port: comps.port == (isSecure ? 443 : 80) ? nil : comps.port)
    }

    private static let nonWebSchemes: Set<String> = [
        "about", "blob", "chrome", "data", "file", "ftp", "javascript",
        "mailto", "otpauth", "sms", "tel", "urn", "vbscript",
    ]

    private static let ccTLDSecondLabels: Set<Substring> = [
        "ac", "ad", "arts", "asn", "asso", "biz", "co", "com", "ed", "edu", "firm", "gc", "geek",
        "gen", "go", "gob", "gouv", "gov", "gr", "id", "ind", "info", "k12", "lg", "ltd", "me",
        "mil", "ne", "net", "nic", "nom", "or", "org", "plc", "presse", "priv", "rec", "res",
        "sch", "school", "store", "tm", "web",
    ]

    private static let twoLabelPublicSuffixes: Set<String> = [
        "amazonaws.com", "appspot.com", "azurewebsites.net", "blogspot.com", "br.com",
        "cloudfront.net", "cn.com", "de.com", "eu.org", "firebaseapp.com", "gb.net",
        "github.io", "gitlab.io", "herokuapp.com", "hu.net", "in.net", "jp.net", "jpn.com",
        "netlify.app", "no.com", "pages.dev", "ru.com", "sa.com", "se.com", "se.net",
        "uk.com", "uk.net", "us.com", "vercel.app", "web.app", "wordpress.com", "workers.dev",
        "za.com",
    ]

    private static func isTwoLabelPublicSuffix(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        if parts[1].count == 2, ccTLDSecondLabels.contains(parts[0]) { return true }
        return twoLabelPublicSuffixes.contains(host)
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
    /// or would downgrade an https login to plain http.
    public func learn(url: String, for id: UUID) throws {
        guard let c = self[id] else { throw VaultError.unknownRecord(id) }
        guard let site = URLMatcher.site(url) else { return }
        guard !c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: url) != nil }) else { return }
        let downgrades = !site.isSecure && c.urls.value.contains { URLMatcher.site($0)?.isSecure == true }
        guard !downgrades else { return }
        var draft = CredentialDraft(c)
        draft.urls.append(site.origin)
        try update(id, to: draft)
    }
}
