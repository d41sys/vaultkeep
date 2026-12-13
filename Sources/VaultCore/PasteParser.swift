import Foundation

/// Rule-based extraction of credentials from pasted text. Runs fully on device.
/// The app shows every result for confirmation before saving; nothing here is saved automatically.
public enum PasteParser {
    public static let maxLines = 2000
    public static let maxInlineSplitLineBytes = 4096

    public static func parse(_ text: String) -> [CredentialDraft] {
        var rawLines: [String] = []
        rawLines.reserveCapacity(min(256, maxLines))
        text.enumerateLines { line, stop in
            rawLines.append(line.trimmingCharacters(in: .whitespaces))
            if rawLines.count >= maxLines { stop = true }
        }
        let lines = Array(rawLines.flatMap(splitInlineLabels).prefix(maxLines))

        // Several "user:pass" style lines with nothing else: one credential per line.
        let nonEmpty = lines.filter { !$0.isEmpty }
        let combos = nonEmpty.compactMap(combo)
        if combos.count > 1, combos.count == nonEmpty.count {
            return combos.map { CredentialDraft(username: $0.0, password: $0.1) }
        }

        // Otherwise blank lines separate credentials.
        var blocks: [[String]] = [[]]
        for line in lines {
            if line.isEmpty { if !blocks[blocks.count - 1].isEmpty { blocks.append([]) } }
            else { blocks[blocks.count - 1].append(line) }
        }
        let drafts = blocks.filter { !$0.isEmpty }.map(parseBlock)
        let logins = drafts.filter { !$0.username.isEmpty || !$0.password.isEmpty }
        // At most one login: the other blocks (site name, URL, 2FA key) describe the same account.
        if logins.count <= 1 {
            guard !drafts.isEmpty else { return [] }
            let one = mergeAll(drafts)
            return one.username.isEmpty && one.password.isEmpty && one.totpSecret.isEmpty ? [] : [one]
        }
        return logins
    }

    // MARK: Block parsing

    private enum Field { case username, password, url, title, totp, notes }

    private static let labels: [(Field, [String])] = [
        (.username, ["username", "user name", "user", "login", "email", "e-mail", "account", "id", "user id"]),
        (.password, ["password", "pass", "passwd", "pwd", "pw", "passcode", "pin"]),
        (.url, ["url", "website", "site", "link", "domain", "web"]),
        (.title, ["title", "name", "service", "app"]),
        (.totp, ["totp", "2fa", "otp", "2fa secret", "otp secret", "authenticator", "secret key", "mfa"]),
        (.notes, ["note", "notes", "comment"]),
    ]

    private static func parseBlock(_ lines: [String]) -> CredentialDraft {
        var d = CredentialDraft()
        var leftovers: [String] = []

        for line in lines {
            if let otp = otpauth(line) {
                // Keep the whole URI: it carries algorithm, digits and period that TOTP needs.
                if d.totpSecret.isEmpty { d.totpSecret = line }
                if d.title.isEmpty, let issuer = otp.issuer { d.title = issuer }
                if d.username.isEmpty, let account = otp.account { d.username = account }
                continue
            }
            if let (field, value) = labeled(line) {
                switch field {
                case .username: if d.username.isEmpty { d.username = value }
                case .password: if d.password.isEmpty { d.password = value }
                case .url:
                    let cleaned = stripUserinfo(from: value)
                    let url = normalizedURL(cleaned) ?? cleaned
                    if !url.isEmpty, !d.urls.contains(url) { d.urls.append(url) }
                case .title: if d.title.isEmpty { d.title = value }
                case .totp: if d.totpSecret.isEmpty { d.totpSecret = value.replacingOccurrences(of: " ", with: "") }
                case .notes: leftovers.append(value)
                }
                continue
            }
            // A bare domain ("site.com") is only a URL when the block has none yet: later bare-domain lines are
            // more likely passwords such as "hunter2.io". Lines with a scheme or "www." are always URLs.
            if let url = normalizedURL(line), d.urls.isEmpty || hasURLPrefix(line) {
                if !d.urls.contains(url) { d.urls.append(url) }
                continue
            }
            if d.username.isEmpty, d.password.isEmpty, let (u, p) = combo(line) {
                d.username = u; d.password = p; continue
            }
            leftovers.append(line)
        }

        // Unlabeled lines, in paste order "<site>\n<user>\n<password>": the last word is the password,
        // an email (or else the word before the password) is the username, a short first line is the title.
        var free = leftovers
        if d.password.isEmpty, !d.username.isEmpty || free.count >= 2,
           let last = free.last, looksLikeToken(last), !isEmail(last) {
            d.password = free.removeLast()
        }
        if d.username.isEmpty {
            if let i = free.firstIndex(where: isEmail) { d.username = free.remove(at: i) }
            else if !d.password.isEmpty, let last = free.last, looksLikeToken(last) { d.username = free.removeLast() }
        }
        if d.title.isEmpty, let first = free.first, first.count <= 40 { d.title = free.removeFirst() }
        d.notes = free.joined(separator: "\n")
        if d.title.isEmpty, let host = d.urls.first.flatMap({ URL(string: $0)?.host() }) {
            let lowerHost = host.lowercased()
            d.title = lowerHost.hasPrefix("www.") && lowerHost.dropFirst(4).contains(".")
                ? String(host.dropFirst(4))
                : host
        }
        return d
    }

    private static func mergeAll(_ drafts: [CredentialDraft]) -> CredentialDraft {
        drafts.dropFirst().reduce(drafts[0]) { a, b in
            var m = a
            m.urls += b.urls.filter { !m.urls.contains($0) }
            if m.title.isEmpty { m.title = b.title }
            if m.username.isEmpty { m.username = b.username }
            if m.password.isEmpty { m.password = b.password }
            if m.totpSecret.isEmpty { m.totpSecret = b.totpSecret }
            m.notes = [m.notes, b.notes].filter { !$0.isEmpty }.joined(separator: "\n")
            return m
        }
    }

    // MARK: Line recognizers

    private static let inlineLabel: NSRegularExpression = {
        let names = labels.flatMap(\.1).sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
        // A label word not glued to a preceding letter or digit, then ":" or "=".
        return try! NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])(?:\(names.joined(separator: "|")))\\s*[:=]")
    }()

    /// "GitHub user: me@x.com pass: s3cret url: github.com": two or more labeled fields on one line become one
    /// line each, and the text before the first label (usually the service name) a line of its own.
    private static func splitInlineLabels(_ line: String) -> [String] {
        guard line.utf8.count <= maxInlineSplitLineBytes else { return [line] }
        let ns = line as NSString
        let matches = inlineLabel.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard matches.count >= 2 else { return [line] }
        var parts = [ns.substring(to: matches[0].range.location)]
        for (i, match) in matches.enumerated() {
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            parts.append(ns.substring(with: NSRange(location: match.range.location, length: end - match.range.location)))
        }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static let leadingBulletCharacters = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-*•#"))

    /// "Password: x", "pass = x", "PW - x", "user\tx". The value keeps inner spaces and colons.
    private static func labeled(_ line: String) -> (Field, String)? {
        var start = line.startIndex
        while start < line.endIndex,
              line[start].unicodeScalars.allSatisfy({ leadingBulletCharacters.contains($0) }) {
            start = line.index(after: start)
        }
        let stripped = line[start...]
        guard !stripped.isEmpty else { return nil }

        let singleSep = stripped.firstIndex(where: { $0 == ":" || $0 == "=" || $0 == "\t" })
            .map { $0..<stripped.index(after: $0) }
        let dashSep = stripped.range(of: " - ")

        let sepRange: Range<Substring.Index>
        switch (singleSep, dashSep) {
        case let (a?, b?): sepRange = a.lowerBound <= b.lowerBound ? a : b
        case let (a?, nil): sepRange = a
        case let (nil, b?): sepRange = b
        case (nil, nil): return nil
        }

        let label = stripped[..<sepRange.lowerBound]
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-*•#"))
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        let value = stripped[sepRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, label.count <= 20 else { return nil }
        for (field, names) in labels where names.contains(label) { return (field, value) }
        return nil
    }

    /// "user:pass", "user / pass", "user | pass" on one line, but not a URL or a labeled line.
    private static func combo(_ line: String) -> (String, String)? {
        if line.contains("://") || labeled(line) != nil { return nil }
        for sep in [" | ", " / ", "|", ":", " "] {
            let parts = line.components(separatedBy: sep)
            guard parts.count == 2 else { continue }
            let u = parts[0].trimmingCharacters(in: .whitespaces), p = parts[1].trimmingCharacters(in: .whitespaces)
            guard !u.isEmpty, !p.isEmpty, !u.contains(" "), !p.contains(" ") else { continue }
            // "user pass" separated only by a space is too ambiguous unless the first part is an email.
            if sep == " ", !isEmail(u) { return nil }
            return (u, p)
        }
        return nil
    }

    private static func otpauth(_ line: String) -> (issuer: String?, account: String?)? {
        let lower = line.lowercased()
        guard lower.hasPrefix("otpauth://") || lower.hasPrefix("steam://"),
              let totp = TOTP(line), !totp.secret.isEmpty,
              let comps = URLComponents(string: line)
        else { return nil }
        let label = String(comps.path.dropFirst())
        let parts = label.split(separator: ":", maxSplits: 1).map(String.init)
        let issuer = comps.queryItems?.first(where: { $0.name.lowercased() == "issuer" })?.value
            ?? (parts.count == 2 ? parts[0] : nil)
        return (issuer, parts.last.flatMap { $0.isEmpty ? nil : $0 })
    }

    private static let commonTLDs: Set<String> = [
        "com", "net", "org", "edu", "gov", "mil", "int",
        "info", "biz", "pro", "aero", "coop", "museum", "mobi", "jobs", "travel", "asia",
        "io", "dev", "app", "ai", "xyz", "online", "site", "store", "tech", "cloud",
        "blog", "shop", "bank", "wiki", "email", "digital", "network", "systems",
        "software", "solutions", "services", "security", "finance", "studio", "agency",
        "media", "social", "forum", "host", "space", "global", "onion", "lan", "local",
    ]

    /// Strips any embedded `user[:password]@` from explicit or schemeless URLs so credentials never leak into `urls`.
    private static func stripUserinfo(from s: String) -> String {
        let explicitScheme = hasScheme(s)
        let candidate = explicitScheme ? s : "https://\(s)"
        guard var comps = URLComponents(string: candidate),
              comps.user != nil || comps.password != nil
        else { return s }
        comps.user = nil
        comps.password = nil
        if !explicitScheme { comps.scheme = nil }
        guard let cleaned = comps.string else { return s }
        if !explicitScheme, cleaned.hasPrefix("//") {
            return String(cleaned.dropFirst(2))
        }
        return cleaned
    }

    private static func hasScheme(_ s: String) -> Bool {
        guard let range = s.range(of: "://") else { return false }
        let scheme = s[..<range.lowerBound]
        return !scheme.isEmpty && scheme.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".")
        }
    }

    /// Accepts explicit http(s) URLs, "www." hosts, and bare domains ending in a country code or common TLD,
    /// so a username like "john.smith" is not mistaken for a website. Strips embedded userinfo if present.
    static func normalizedURL(_ s: String) -> String? {
        if s.contains(" ") { return nil }
        let lower = s.lowercased()
        let explicit = lower.hasPrefix("http://") || lower.hasPrefix("https://")
        if !explicit && isEmail(s) { return nil }
        let candidate = explicit ? s : "https://\(s)"
        guard var comps = URLComponents(string: candidate),
              let host = comps.host?.lowercased(), host.contains("."),
              let tld = host.split(separator: ".").last, tld.allSatisfy(\.isLetter)
        else { return nil }
        guard explicit || host.hasPrefix("www.") || tld.count == 2 || commonTLDs.contains(String(tld)) else { return nil }
        if comps.user != nil || comps.password != nil {
            comps.user = nil
            comps.password = nil
            return comps.string
        }
        return candidate
    }

    private static func hasURLPrefix(_ s: String) -> Bool {
        let lower = s.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.")
    }

    private static func isEmail(_ s: String) -> Bool {
        guard s.utf8.count <= 320, !s.contains("://") else { return false }
        return s.wholeMatch(of: #/[^@\s]+@[^@\s]+\.[A-Za-z]{2,}/#) != nil
    }

    private static func looksLikeToken(_ s: String) -> Bool { !s.isEmpty && !s.contains(" ") && s.count <= 128 }
}
