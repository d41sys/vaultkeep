import Foundation

/// A site that is known to take one-time codes at sign-in. From 2FA Directory, see `TwoFactorSitesList`.
public struct TwoFactorSite: Sendable, Hashable {
    /// The listed domain. A login's site is this or below it.
    public let domain: String
    /// The site's own page that says how to turn it on.
    public let instructions: URL?

    /// The closest listed domain of the site of `address`, by the rule for filling: the host itself or one it is below.
    public static func listed(for address: String) -> TwoFactorSite? {
        guard let host = URLMatcher.site(address)?.host else { return nil }
        for domain in [host] + URLMatcher.parents(of: host) {
            guard let page = pages[domain] ?? signIn[domain].flatMap({ pages[$0] }) else { continue }
            return page == "-" ? nil : TwoFactorSite(domain: domain, instructions: page.isEmpty ? nil : URL(string: String(page)))
        }
        return nil
    }

    /// Domains that people sign in on for services the list has only under their own names.
    static let signIn = ["google.com": "mail.google.com", "live.com": "outlook.live.com", "microsoft.com": "office.microsoft.com"]

    /// Read when first asked for.
    static let pages: [String: Substring] = {
        var pages: [String: Substring] = [:]
        for line in TwoFactorSitesList.text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            pages[String(parts[0])] = parts.count > 1 ? parts[1] : ""
        }
        return pages
    }()
}

extension Credential {
    /// The site of this login that takes one-time codes, if none is saved here.
    public var siteWithUnusedCodes: TwoFactorSite? {
        guard totpSecret.value.isEmpty else { return nil }
        return urls.value.addresses.lazy.compactMap { TwoFactorSite.listed(for: $0) }.first
    }
}
