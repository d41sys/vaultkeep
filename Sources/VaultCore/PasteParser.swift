import Foundation

/// Rule-based extraction of credentials from pasted text. Runs fully on device.
/// The app shows every result for confirmation before saving; nothing here is saved automatically.
public enum PasteParser {
    /// The otpauth links in the text that surely end where they seem to: at a space after the "?", with only punctuation
    /// before it and no more parameters after it ("&issuer=My Company&digits=8"). The names before the "?" may have spaces.
    public static func clearLinks(in text: String) -> [String] {
        let link = #/(?i)otpauth:\/\/[\w%\/:@.+~\ -]*\?(?:&amp;|:\/\/|[\w%&=?\/@.+~-])*[\w%=\/~-](?=[.,:;)\]}>"']*(?:\s|$))(?!.*&(?:amp;)?\w+\s*=)/#
        return text.matches(of: link).map { String($0.output) }
    }

    public static func parse(_ text: String) -> [CredentialDraft] { parseNotingUnreadText(text).drafts }

    /// Also tells whether these rules found no username or password in a paste that holds more than one-time-code links.
    public static func parseNotingUnreadText(_ text: String) -> (drafts: [CredentialDraft], isUnread: Bool) {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap(splitInlineLabels)

        // Several "user:pass" style lines with nothing else: one credential per line.
        let nonEmpty = lines.filter { !$0.isEmpty }
        let combos = nonEmpty.compactMap(combo)
        if combos.count > 1, combos.count == nonEmpty.count {
            return (combos.map { CredentialDraft(username: $0.0, password: $0.1) }, false)
        }

        // Otherwise blank lines separate credentials.
        var blocks: [[String]] = [[]]
        for line in lines {
            if line.isEmpty { if !blocks[blocks.count - 1].isEmpty { blocks.append([]) } }
            else { blocks[blocks.count - 1].append(line) }
        }
        let parsed = blocks.filter { !$0.isEmpty }.enumerated().map { parseBlock($1, isFirst: $0 == 0) }
        let logins = parsed.filter(\.isLogin)
        // Several logins: a secret in a block of its own belongs to none of them for certain, so it is shown apart.
        guard logins.count <= 1 else { return (parsed.map(\.named).filter { !$0.isEmpty }, false) }
        // At most one login: the other blocks (site name, URL, 2FA key) describe the same account, except where a
        // refused link names another one.
        guard let main = logins.first ?? parsed.first(where: { $0.refusedLink != nil }) ?? parsed.first else { return ([], false) }
        let apart = parsed.filter { $0.isApart(from: main) }
        let same = parsed.filter { !$0.isApart(from: main) }
        // Like the secret in the one-time-code field, the names are those of the first refused link.
        let one = Block(draft: mergeAll(same.map(\.draft)), refusedLink: same.lazy.compactMap(\.refusedLink).first)
        return (([one] + apart).map(\.named).filter { !$0.isEmpty },
                logins.isEmpty && nonEmpty.contains { clearLinks(in: $0) != [$0] })
    }

    // MARK: Block parsing

    private typealias LinkNames = (issuer: String?, account: String?)

    private struct Block {
        var draft: CredentialDraft
        /// What the first one-time-code link that `TOTP` refuses calls its account. It must not make the block a login
        /// of its own, because the link may belong to the login next to it.
        var refusedLink: LinkNames?

        var isLogin: Bool { !draft.username.isEmpty || !draft.password.isEmpty }

        /// Whose block it is, to compare. The title may be just a line near the link, so what the link says counts more.
        private var names: (site: String, account: String) {
            let account = draft.username.isEmpty ? refusedLink?.account ?? "" : draft.username
            return ((refusedLink?.issuer ?? draft.title).lowercased(), account.lowercased())
        }

        /// Whether this block holds no login but a secret of another account than `other`, as far as a refused link in
        /// one of them tells. A refused link does not tell whose a working secret beside it is: that one belongs to
        /// the login. Never true of `other` itself.
        func isApart(from other: Block) -> Bool {
            guard !isLogin, !draft.totpSecret.isEmpty, refusedLink != nil || (!other.isLogin && other.refusedLink != nil)
            else { return false }
            if other.isLogin, TOTP(draft.totpSecret) != nil { return false }
            let (site, account) = names, (otherSite, otherAccount) = other.names
            if !account.isEmpty, !otherAccount.isEmpty, account != otherAccount { return true }
            return !site.isEmpty && !otherSite.isEmpty && !site.contains(otherSite) && !otherSite.contains(site)
        }

        /// The draft, with the names from its refused link where the paste gives none. Not if a secret that works took
        /// the link's place, or the paste names another user: the link may be of another account.
        var named: CredentialDraft {
            guard let refusedLink, draft.username.isEmpty else { return draft }
            var d = draft
            // The line above the password was left for the title, because the link named the account. It is that account.
            if !d.password.isEmpty, let account = refusedLink.account, d.title.lowercased() == account.lowercased() {
                d.username = d.title
                d.title = refusedLink.issuer ?? ""
                return d
            }
            guard TOTP(draft.totpSecret) == nil else { return draft }
            if d.title.isEmpty { d.title = refusedLink.issuer ?? "" }
            d.username = refusedLink.account ?? ""
            return d
        }
    }

    private enum Field { case username, password, url, title, totp, notes }

    private static let labels: [(Field, [String])] = [
        (.username, ["username", "user name", "user", "login", "email", "e-mail", "account", "id", "user id"]),
        (.password, ["password", "pass", "passwd", "pwd", "pw", "passcode", "pin"]),
        (.url, ["url", "website", "site", "link", "domain", "web"]),
        (.title, ["title", "name", "service", "app"]),
        (.totp, ["totp", "2fa", "otp", "2fa secret", "otp secret", "authenticator", "secret key", "mfa"]),
        (.notes, ["note", "notes", "comment"]),
    ]

    private static func parseBlock(_ lines: [String], isFirst: Bool) -> Block {
        var d = CredentialDraft()
        var leftovers: [String] = []
        var refusedLink: LinkNames?
        var linkBehindOtherLabel = false
        /// The label of `d.password`.
        var passwordLabel = ""
        /// For a value whose place is taken by another one.
        func keep(_ value: String, as label: String, isSecret: Bool = false) {
            d.add(CustomField(name: label, value: value, isSecret: isSecret))
        }

        for line in lines {
            if let otp = otpauth(line) {
                // Keep the whole URI: it carries algorithm, digits and period that TOTP needs.
                addSecret(line, to: &d)
                guard TOTP(line) != nil else { refusedLink = refusedLink ?? otp; continue }
                if d.title.isEmpty, let issuer = otp.issuer { d.title = issuer }
                if d.username.isEmpty, let account = otp.account { d.username = account }
                continue
            }
            if let (label, value) = labeled(line) {
                let name = Self.label(of: line) ?? ""
                // "link: otpauth://..." is a secret, not a website shown in clear. With words after it, it is a note.
                let field = clearLinks(in: value) == [value] ? .totp : label
                if field != label { linkBehindOtherLabel = true }
                switch field {
                case .username: if d.username.isEmpty { d.username = value } else if d.username != value { keep(value, as: name) }
                case .password:
                    if d.password.isEmpty {
                        (d.password, passwordLabel) = (value, name)
                    } else if isPIN(passwordLabel), !isPIN(name) {
                        keep(d.password, as: passwordLabel, isSecret: true)
                        (d.password, passwordLabel) = (value, name)
                    } else if !d.password.hasSameBytes(as: value) {
                        keep(value, as: name, isSecret: true)
                    }
                case .url:
                    let url = normalizedURL(value) ?? value
                    d.urls.add(address: url)
                case .title: if d.title.isEmpty { d.title = value } else if !d.title.isSameIgnoringCase(value) { keep(value, as: name) }
                case .totp:
                    addSecret(value.replacingOccurrences(of: " ", with: ""), to: &d)
                    if let otp = otpauth(value), TOTP(value) == nil { refusedLink = refusedLink ?? otp }
                case .notes: leftovers.append(value)
                }
                continue
            }
            // A bare domain ("site.com") is only a URL when the block has none yet: later bare-domain lines are
            // more likely passwords such as "hunter2.io". Lines with a scheme or "www." are always URLs.
            if let url = normalizedURL(line), d.urls.isEmpty || hasURLPrefix(line) {
                d.urls.add(address: url)
                continue
            }
            if d.username.isEmpty, d.password.isEmpty, let (u, p) = combo(line) {
                d.username = u; d.password = p; continue
            }
            leftovers.append(line)
        }

        // Unlabeled lines, in paste order "<site>\n<user>\n<password>": the last word is the password,
        // an email (or else the word before the password) is the username, a short first line is the title.
        // A single word next to a refused link, or to one that is no website or note as its label says, is a heading if
        // it has only letters ("AWS"), or else the password. If a refused link names the account, no other line has to be
        // the username.
        var free = leftovers
        let linkNamesAccount = refusedLink?.account != nil
        if d.password.isEmpty, let last = free.last, looksLikeToken(last), !isEmail(last),
           !d.username.isEmpty || free.count >= 2 || ((refusedLink != nil || linkBehindOtherLabel) && !last.allSatisfy(\.isLetter)) {
            d.password = free.removeLast()
        }
        if d.username.isEmpty {
            if let i = free.firstIndex(where: isEmail) { d.username = free.remove(at: i) }
            else if !linkNamesAccount, !d.password.isEmpty, let last = free.last, looksLikeToken(last) { d.username = free.removeLast() }
        }
        // Only now, so that the heading counts as a line above when the username and the password are looked for.
        // Below the login, or in a block without one, such a line may be a link to help.
        if let first = free.first, first == lines.first, isFirst || !d.username.isEmpty || !d.password.isEmpty,
           let (name, url) = siteHeading(first), d.title.isEmpty || d.title.lowercased() == name.lowercased() {
            free.removeFirst()
            d.title = name
            d.urls.add(address: url)
        }
        if d.title.isEmpty, let first = free.first, first.count <= 40 { d.title = free.removeFirst() }
        d.notes = free.joined(separator: "\n")
        if d.title.isEmpty, let host = d.urls.first.flatMap({ URL(string: $0)?.host() }) {
            d.title = URLMatcher.withoutWWW(host)
        }
        return Block(draft: d, refusedLink: refusedLink)
    }

    private static func mergeAll(_ drafts: [CredentialDraft]) -> CredentialDraft {
        drafts.dropFirst().reduce(drafts[0]) { a, b in
            var m = a
            for url in b.urls { m.urls.add(address: url) }
            if m.title.isEmpty { m.title = b.title }
            if m.username.isEmpty { m.username = b.username }
            if m.password.isEmpty { m.password = b.password }
            addSecret(b.totpSecret, to: &m)
            for field in b.customFields {
                if field.name.hasPrefix(unusedSecretName) { addSecret(field.value, to: &m) } else { m.add(field) }
            }
            // A line that stood alone, such as a backup code, was taken for the title of its block.
            let isLeftOut = !m.title.isSameIgnoringCase(b.title) && !isNamedElsewhere(b)
            m.notes = [m.notes, isLeftOut ? b.title : "", b.notes].filter { !$0.isEmpty }.joined(separator: "\n")
            return m
        }
    }

    /// Whether the title comes from the address or the one-time-code link of the draft, which are kept.
    private static func isNamedElsewhere(_ draft: CredentialDraft) -> Bool {
        let hosts = draft.urls.compactMap { URL(string: $0)?.host() }.map { URLMatcher.withoutWWW($0) }
        return (hosts + [otpauth(draft.totpSecret)?.issuer].compactMap(\.self)).contains(draft.title)
    }

    private static let unusedSecretName = "Unused one-time code secret"

    /// The first secret that TOTP can use takes the one-time-code field, or else the first one. Every other secret
    /// becomes a secret field, so that none is lost or shown in clear.
    private static func addSecret(_ secret: String, to draft: inout CredentialDraft) {
        let current = draft.totpSecret
        guard !secret.isEmpty else { return }
        guard !current.isEmpty else { draft.totpSecret = secret; return }
        let usable = TOTP(secret), currentUsable = TOTP(current)
        guard secret != current, usable == nil || usable != currentUsable else { return }
        let takesField = currentUsable == nil && usable != nil
        if takesField { draft.totpSecret = secret }
        draft.add(CustomField(name: unusedSecretName, value: takesField ? current : secret, isSecret: true))
    }

    // MARK: Line recognizers

    private static let inlineLabel: NSRegularExpression = {
        let names = labels.flatMap(\.1).sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
        // A label word not glued to a preceding letter or digit, then ":" or "=".
        return try! NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])(?:\(names.joined(separator: "|")))\\s*[:=]")
    }()

    /// A web address or a one-time-code link, up to the next white space. Without "https://" an address has a dotted name
    /// and a path or parameters, or it follows its label ("site: router/login?id=42").
    /// The first group is the address after its label, the second is one without.
    private static let address: NSRegularExpression = {
        let known = #"(?:(?:https?|otpauth)://|(?<![\p{L}\p{N}@.-])(?:www\.|(?:[\p{L}\p{N}-]+\.)+(?:\p{L}{2,}|\d+)(?::\d+)?[/?#]))\S*"#
        let names = labels.filter { $0.0 == .url }.flatMap(\.1).joined(separator: "|")
        return try! NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])(?:\(names))\\s*[:=]\\s*(\\S+)|(\(known))")
    }()

    /// A host and its port, whose name may end like a label: "my.app:8443".
    private static let hostAndPort = try! NSRegularExpression(pattern: #"^[<("'\[]?(?:[\p{L}\p{N}]+[._-]+)+[\p{L}\p{N}]+:\d{1,5}(?=[/?#;,|>)"'\]]|$)"#)

    /// The labels of a line, without those in an address: "?id=42" is a part of it.
    private static func labelMatches(in line: String) -> [NSTextCheckingResult] {
        let ns = line as NSString
        var matches = inlineLabel.matches(in: line, range: NSRange(location: 0, length: ns.length))
        var from = 0
        while !matches.isEmpty, let match = address.firstMatch(
            in: line, options: .withTransparentBounds, range: NSRange(location: from, length: ns.length - from)) {
            let found = match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1)
            let own = matches.last { NSMaxRange($0.range) <= found.location }?.range
            let inside = matches.map(\.range).filter { NSLocationInRange($0.location, found) }
            if let first = inside.first,
               !ns.substring(with: NSRange(location: found.location, length: first.location - found.location)).contains(where: { "/?#".contains($0) }),
               hostAndPort.firstMatch(in: line, range: found) == nil {
                // "url: pass: hunter2": the website is blank, and a label before any path or parameters is one.
                from = first.location
                continue
            }
            if let own, isCredentialValue(ns.substring(with: NSRange(location: own.location, length: found.location - own.location))),
               !ns.substring(with: found).contains(#/^(?i)(?:https?|otpauth):/#) {
                // "user=corp.local/alice" is no address.
                from = inside.first?.location ?? NSMaxRange(found)
                continue
            }
            from = nextField(after: found, own: own, labels: inside, in: ns) ?? NSMaxRange(found)
            // "https://a.com/2fa secret: ..." and "https://a.com/2fa: ..." end in a label, which stays one.
            let end = ns.substring(with: found).hasSuffix(":") ? NSMaxRange(found) - 1 : NSMaxRange(found)
            matches.removeAll { found.location <= $0.range.location && $0.range.location < from && NSMaxRange($0.range) <= end }
        }
        return matches
    }

    /// Whether the text, from a label up to an address, says that the address is a part of a username or a secret.
    private static func isCredentialValue(_ text: String) -> Bool {
        guard let (field, value) = labeled(text + "@"), !value.contains(where: { $0.isWhitespace || ";,|".contains($0) }) else { return false }
        return field == .username || field == .password || field == .totp
    }

    /// In a list without spaces the address ends at the next field: "https://a.com;user:me;pass:pw". The parameters of an
    /// address may look the same ("?q=(user:me,id:4)"), so without a sign of a list it goes on.
    private static func nextField(after address: NSRange, own: NSRange?, labels: [NSRange], in line: NSString) -> Int? {
        func followsSeparator(_ range: NSRange) -> Bool {
            range.location > 0 && [";", ",", "|"].contains(line.substring(with: NSRange(location: range.location - 1, length: 1)))
        }
        let fields = labels.filter(followsSeparator)
        guard let next = fields.first else { return nil }
        let label = line.substring(with: next)
        let before = line.substring(with: NSRange(location: address.location, length: next.location - address.location))

        if TOTP.isOTPAuthLink(before) { return next.location }
        // No secret is shown as a part of an address.
        if fields.contains(where: { [.password, .totp].contains(labeled(line.substring(with: $0) + "@")?.0) }) { return next.location }
        // "user=me;site=https://a.com/?q=1;id=4"
        if let own, followsSeparator(own) { return next.location }
        // "https://a.com/?q=1;user: me"
        if label.contains(where: \.isWhitespace) || NSMaxRange(next) >= NSMaxRange(address) { return next.location }

        if before.contains(where: { "?#".contains($0) }) { return nil }
        let hasPath = before.replacing("://", with: "").contains("/")
        let isGluedToLabel = own.map(NSMaxRange) == address.location
        return !hasPath || label.hasSuffix(":") || isGluedToLabel || followsSeparator(address) ? next.location : nil
    }

    /// "GitHub user: me@x.com pass: s3cret url: github.com": two or more labeled fields on one line become one
    /// line each, and the text before the first label (usually the service name) a line of its own.
    private static func splitInlineLabels(_ line: String) -> [String] {
        let ns = line as NSString
        let matches = labelMatches(in: line)
        // Labels in an address count too: "https://a.com/?id=42 user: bob" has only one other.
        guard !matches.isEmpty, matches.count >= 2 || inlineLabel.numberOfMatches(in: line, range: NSRange(location: 0, length: ns.length)) >= 2
        else { return [line] }
        var parts = [ns.substring(to: matches[0].range.location)]
        for (i, match) in matches.enumerated() {
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            parts.append(ns.substring(with: NSRange(location: match.range.location, length: end - match.range.location)))
        }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// "Password: x", "pass = x", "PW - x", "user\tx". The value keeps inner spaces and colons.
    private static func labeled(_ line: String) -> (Field, String)? {
        guard let sep = line.firstIndex(where: isLabelEnd), let label = label(of: line)?.lowercased() else { return nil }
        let value = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, label.count <= 20 else { return nil }
        for (field, names) in labels where names.contains(label) { return (field, value) }
        return nil
    }

    private static func isLabelEnd(_ sign: Character) -> Bool { sign == ":" || sign == "=" || sign == "\t" }

    /// What stands before the first ":" or the like, without the sign of a list.
    private static func label(of line: String) -> String? {
        line.firstIndex(where: isLabelEnd).map {
            line[..<$0].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-*•#")).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Something short beside the password, if there is one.
    private static func isPIN(_ label: String) -> Bool { ["pin", "passcode"].contains(label.lowercased()) }

    /// "GitHub — https://github.com", "GitHub: https://github.com": the name of a site and its address. A word of the
    /// name must be in the domain: "Help: https://help.github.com" says what the link is for, not whose the login is.
    private static func siteHeading(_ line: String) -> (name: String, url: String)? {
        guard let match = line.wholeMatch(of: #/(?i)(\S.{0,39}?)(?:\s+[—–|-]|\s*:)\s+(https?:\/\/\S+)/#),
              let url = normalizedURL(String(match.2)), let host = URL(string: url)?.host()?.lowercased() else { return nil }
        // "github" of "help.github.com", "shop" of "www.shop.co.uk".
        var labels = host.split(separator: ".").dropLast()
        if labels.count > 1, let last = labels.last, URLMatcher.secondLevelNames.contains(last) { labels.removeLast() }
        let name = String(match.1)
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard let domain = labels.last, words.contains(where: { $0.count >= 3 && domain.contains($0) }) else { return nil }
        return (name, url)
    }

    /// "user:pass", "user / pass", "user | pass" on one line, but not a URL or a labeled line.
    private static func combo(_ line: String) -> (String, String)? {
        if line.contains("://") || labeled(line) != nil { return nil }
        // After an email address the first sign ends it, and any other one belongs to the password.
        if let end = line.firstIndex(where: { $0 == "|" || $0 == ":" }) {
            let user = line[..<end].trimmingCharacters(in: .whitespaces)
            let password = line[line.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if isEmail(user), !password.isEmpty, !password.contains(" ") { return (user, password) }
        }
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

    private static func otpauth(_ line: String) -> LinkNames? {
        // Also a link TOTP refuses: it belongs in the one-time-code field, where the user is told it cannot be used.
        TOTP.isOTPAuthLink(line) ? CodeSetup.names(ofLink: line) : nil
    }

    private static let commonTLDs: Set<String> = [
        "com", "net", "org", "edu", "gov", "info", "biz", "io", "dev", "app", "ai", "xyz", "online", "site", "store", "tech", "cloud",
    ]

    /// Accepts explicit http(s) URLs, "www." hosts, and bare domains ending in a country code or common TLD,
    /// so a username like "john.smith" is not mistaken for a website.
    static func normalizedURL(_ s: String) -> String? {
        if s.contains(" ") || isEmail(s) { return nil }
        let lower = s.lowercased()
        let explicit = lower.hasPrefix("http://") || lower.hasPrefix("https://")
        let candidate = explicit ? s : "https://\(s)"
        guard let host = URL(string: candidate)?.host()?.lowercased(), host.contains("."),
              let tld = host.split(separator: ".").last, tld.allSatisfy(\.isLetter)
        else { return nil }
        guard explicit || host.hasPrefix("www.") || tld.count == 2 || commonTLDs.contains(String(tld)) else { return nil }
        return candidate
    }

    private static func hasURLPrefix(_ s: String) -> Bool {
        let lower = s.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.")
    }

    private static func isEmail(_ s: String) -> Bool {
        s.wholeMatch(of: #/[^@\s]+@[^@\s]+\.[A-Za-z]{2,}/#) != nil
    }

    private static func looksLikeToken(_ s: String) -> Bool { !s.isEmpty && !s.contains(" ") && s.count <= 128 }
}

private extension String {
    func isSameIgnoringCase(_ other: String) -> Bool { caseInsensitiveCompare(other) == .orderedSame }
}
