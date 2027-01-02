import Foundation

/// New usernames and email addresses, so that each site knows a person by another one.
public enum UsernameGenerator {
    public enum Failure: Error, Equatable {
        case invalidAddress
        case invalidDomain
        /// Anyone can have a name at this domain, so the generated one may belong to someone.
        case publicProvider(String)
    }

    /// "amberotter4821": letters and digits only, which every site takes.
    public static func words() -> String {
        let words = PasswordGenerator.wordList.filter { $0.allSatisfy(\.isLetter) }
        return words.randomElement()! + words.randomElement()! + String(Int.random(in: 1000...9999))
    }

    /// `address` with a new tag: "ada+k3v9xq@example.com". A tag that it has already is replaced. With a website the tag
    /// begins with its name: "ada+github-k3v9@example.com".
    public static func plusAddress(_ address: String, website: String? = nil) throws(Failure) -> String {
        guard let (name, domain) = parts(of: address) else { throw .invalidAddress }
        return "\(name)+\(tag(website: website))@\(domain)"
    }

    /// Any name at `domain`, which may have an "@" in front.
    public static func address(at domain: String, website: String? = nil) throws(Failure) -> String {
        var domain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if domain.hasPrefix("@") { domain.removeFirst() }
        guard isDomain(domain) else { throw .invalidDomain }
        guard !isPublicProvider(domain) else { throw .publicProvider(domain) }
        return "\(tag(website: website))@\(domain)"
    }

    /// "github" of "https://gist.github.com/login". Nil for an IP address and for a name that is not in Latin letters.
    public static func word(for website: String) -> String? {
        guard let host = URLMatcher.site(website)?.host, !host.contains(":") else { return nil }
        var labels = host.split(separator: ".")
        if labels.count > 1, let last = labels.popLast(), last.count == 2, labels.count > 1,
           URLMatcher.secondLevelNames.contains(labels[labels.count - 1]) { labels.removeLast() }
        // "münchen" as "munchen", but no name with letters left out.
        guard let word = labels.last?.replacing("-", with: "").folding(options: .diacriticInsensitive, locale: nil),
              word.contains(where: \.isLetter), word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return String(word.prefix(20))
    }

    /// The email address most of `items` are for, without a tag.
    public static func usualAddress(in items: [Credential]) -> String? {
        mostFrequent(addresses(in: items).map { "\($0.name)@\($0.domain)" })?.value
    }

    /// The domain at which `items` have the most different names, if these are enough to take it for the person's own.
    public static func usualDomain(in items: [Credential]) -> String? {
        let addresses = Set(addresses(in: items).map { "\($0.name.lowercased())@\($0.domain)" })
        let domains = addresses.compactMap { parts(of: $0)?.domain }.filter { !isPublicProvider($0) }
        return mostFrequent(domains).flatMap { $0.count >= 3 ? $0.value : nil }
    }

    /// `address` without its tag, or nil if it is no email address.
    public static func untagged(_ address: String) -> String? {
        parts(of: address).map { "\($0.name)@\($0.domain)" }
    }

    private static func addresses(in items: [Credential]) -> [(name: String, domain: String)] {
        items.filter { $0.kind == .login }.compactMap { parts(of: $0.username.value) }
    }

    private static func mostFrequent(_ values: [String]) -> (value: String, count: Int)? {
        Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +).max { ($0.value, $1.key) < ($1.value, $0.key) }
            .map { ($0.key, $0.value) }
    }

    /// Without the characters that are easy to misread, as an address is also read aloud.
    private static func tag(website: String?) -> String {
        let characters = PasswordCharacters.unambiguous(PasswordCharacters.lower + PasswordCharacters.digits)
        func random(_ count: Int) -> String { String((0..<count).map { _ in characters.randomElement()! }) }
        return website.flatMap(word).map { "\($0)-\(random(4))" } ?? random(6)
    }

    /// The name before any "+", and the domain.
    private static func parts(of address: String) -> (name: String, domain: String)? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = address.lastIndex(of: "@") else { return nil }
        let name = address[..<at].prefix { $0 != "+" }, domain = address[address.index(after: at)...].lowercased()
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasSuffix("."), !address[..<at].contains(where: isNotInName),
              isDomain(domain) else { return nil }
        return (String(name), domain)
    }

    private static func isNotInName(_ character: Character) -> Bool {
        !(character.isLetter || character.isNumber || "!#$%&'*+-/=?^_`{|}~.".contains(character))
    }

    private static func isDomain(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && text.utf8.count <= 253 && labels.allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    /// Some have a domain for each country, such as "hotmail.co.uk".
    private static func isPublicProvider(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".")
        return publicProviders.contains(domain)
            || ["gmail", "outlook", "hotmail", "live", "msn", "yahoo", "ymail", "gmx", "yandex"].contains(labels[0])
            && (labels.count == 2 || labels.count == 3 && labels[2].count == 2 && URLMatcher.secondLevelNames.contains(labels[1]))
    }

    private static let publicProviders: Set<String> = [
        "googlemail.com", "icloud.com", "me.com", "mac.com", "proton.me", "protonmail.com", "pm.me", "aol.com", "web.de",
        "mail.com", "mail.ru", "zoho.com", "fastmail.com", "tuta.com", "tutanota.com", "qq.com", "163.com", "126.com",
        "naver.com",
    ]
}
