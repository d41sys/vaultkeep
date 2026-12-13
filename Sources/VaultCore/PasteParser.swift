import Foundation

/// A validated TOTP URI extracted from a QR payload or pasted line.
public struct ScannedTOTP: Equatable, Sendable {
    public let uri: String
    public let issuer: String?
    public let account: String?

    public init(uri: String, issuer: String? = nil, account: String? = nil) {
        self.uri = uri
        self.issuer = issuer
        self.account = account
    }
}

/// Rule-based extraction of credentials from pasted text. Runs fully on device.
/// The app shows every result for confirmation before saving; nothing here is saved automatically.
public enum PasteParser {
    public static func parse(_ text: String) -> [CredentialDraft] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap(splitInlineLabels)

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

    /// Returns the first valid `otpauth://` or `steam://` TOTP payload (rejecting empty secrets).
    public static func extractTOTP(from payloads: [String]) -> ScannedTOTP? {
        for payload in payloads {
            if let scanned = parseTOTPPayload(payload) {
                return scanned
            }
        }
        return nil
    }

    /// Combines QR code payloads and OCR text lines scanned from an image into editable credential drafts.
    public static func parseScannedContent(qrPayloads: [String], ocrLines: [String]) -> [CredentialDraft] {
        var seenURIs = Set<String>()
        let totps = qrPayloads.compactMap(parseTOTPPayload).filter { seenURIs.insert($0.uri).inserted }

        let normalizedOCR = preprocessOCRLines(ocrLines)
        var drafts = hasStructuredCredentialSignal(normalizedOCR) ? parse(normalizedOCR.joined(separator: "\n")) : []

        guard !totps.isEmpty else { return drafts }

        if drafts.isEmpty {
            return totps.map { scanned in
                CredentialDraft(
                    title: scanned.issuer ?? "",
                    username: scanned.account ?? "",
                    totpSecret: scanned.uri
                )
            }
        }

        for scanned in totps {
            let scannedSecret = TOTP(scanned.uri)?.secret

            // If OCR already captured the same TOTP secret, upgrade to the full URI without duplicating.
            if let scannedSecret,
               let existingIndex = drafts.firstIndex(where: { draft in
                   guard !draft.totpSecret.isEmpty, let existing = TOTP(draft.totpSecret), !existing.secret.isEmpty else {
                       return false
                   }
                   return existing.secret == scannedSecret
               }) {
                let lower = drafts[existingIndex].totpSecret.lowercased()
                if !lower.hasPrefix("otpauth://") && !lower.hasPrefix("steam://") {
                    drafts[existingIndex].totpSecret = scanned.uri
                }
                fillMetadata(from: scanned, into: &drafts[existingIndex])
                continue
            }

            if let matchIndex = matchingDraftIndex(for: scanned, in: drafts) {
                drafts[matchIndex].totpSecret = scanned.uri
                fillMetadata(from: scanned, into: &drafts[matchIndex])
            } else {
                drafts.append(CredentialDraft(
                    title: scanned.issuer ?? "",
                    username: scanned.account ?? "",
                    totpSecret: scanned.uri
                ))
            }
        }

        return drafts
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
            if let otp = parseTOTPPayload(line) {
                // Keep the whole URI: it carries algorithm, digits and period that TOTP needs.
                if d.totpSecret.isEmpty { d.totpSecret = otp.uri }
                if d.title.isEmpty, let issuer = otp.issuer { d.title = issuer }
                if d.username.isEmpty, let account = otp.account { d.username = account }
                continue
            }
            if let (field, value) = labeled(line) {
                switch field {
                case .username: if d.username.isEmpty { d.username = value }
                case .password: if d.password.isEmpty { d.password = value }
                case .url:
                    let url = normalizedURL(value) ?? value
                    if !d.urls.contains(url) { d.urls.append(url) }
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
            d.title = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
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

    /// "Password: x", "pass = x", "PW - x", "user\tx". The value keeps inner spaces and colons.
    private static func labeled(_ line: String) -> (Field, String)? {
        guard let sep = line.firstIndex(where: { $0 == ":" || $0 == "=" || $0 == "\t" }) else { return nil }
        let label = line[..<sep].trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-*•#")).trimmingCharacters(in: .whitespaces)
            .lowercased()
        let value = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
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

    private static func parseTOTPPayload(_ raw: String) -> ScannedTOTP? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("otpauth://") || lower.hasPrefix("steam://") else { return nil }
        guard let totp = TOTP(trimmed), !totp.secret.isEmpty, let comps = URLComponents(string: trimmed) else {
            return nil
        }

        if comps.scheme?.lowercased() == "steam" {
            return ScannedTOTP(uri: trimmed, issuer: "Steam", account: nil)
        }

        let rawLabel = comps.path.hasPrefix("/") ? String(comps.path.dropFirst()) : comps.path
        let parts = rawLabel.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        let queryIssuer = comps.queryItems?
            .first(where: { $0.name.lowercased() == "issuer" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let labelIssuer = parts.count == 2 ? parts[0] : nil
        let issuer = [queryIssuer, labelIssuer].compactMap { $0 }.first(where: { !$0.isEmpty })

        let account: String?
        if parts.count == 2 {
            account = parts[1].isEmpty ? nil : parts[1]
        } else {
            let candidate = parts.first ?? ""
            if candidate.isEmpty {
                account = nil
            } else if let issuer, candidate.caseInsensitiveCompare(issuer) == .orderedSame {
                account = nil
            } else {
                account = candidate
            }
        }

        return ScannedTOTP(uri: trimmed, issuer: issuer, account: account)
    }

    private static func fillMetadata(from scanned: ScannedTOTP, into draft: inout CredentialDraft) {
        if draft.title.isEmpty, let issuer = scanned.issuer, !issuer.isEmpty {
            draft.title = issuer
        }
        if draft.username.isEmpty, let account = scanned.account, !account.isEmpty {
            draft.username = account
        }
    }

    private static func matchingDraftIndex(for scanned: ScannedTOTP, in drafts: [CredentialDraft]) -> Int? {
        let candidates = drafts.indices.filter { drafts[$0].totpSecret.isEmpty }
        guard !candidates.isEmpty else { return nil }
        if let account = scanned.account, !account.isEmpty,
           let idx = candidates.first(where: { drafts[$0].username.caseInsensitiveCompare(account) == .orderedSame }) {
            return idx
        }
        if let issuer = scanned.issuer, !issuer.isEmpty,
           let idx = candidates.first(where: {
               drafts[$0].title.localizedCaseInsensitiveContains(issuer)
                   || drafts[$0].urls.contains(where: { $0.localizedCaseInsensitiveContains(issuer) })
           }) {
            return idx
        }
        return drafts.count == 1 ? candidates.first : nil
    }

    private static let allLabelNames: Set<String> = Set(labels.flatMap(\.1))

    private static func standaloneFieldLabel(_ line: String) -> String? {
        let cleaned = line
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-*•#:="))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !cleaned.isEmpty, cleaned.count <= 20, allLabelNames.contains(cleaned) else { return nil }
        return cleaned
    }

    private static let uiChromeWords: Set<String> = [
        "cancel", "next", "done", "close", "back", "continue", "submit", "ok", "skip", "help", "copy", "verify",
    ]

    private static func isClockTimestamp(_ line: String) -> Bool {
        line.wholeMatch(of: #/\d{1,2}:\d{2}(?:\s*[AaPp][Mm])?/#) != nil
    }

    private static func hasStructuredCredentialSignal(_ lines: [String]) -> Bool {
        lines.contains { line in
            labeled(line) != nil
                || combo(line) != nil
                || parseTOTPPayload(line) != nil
                || isEmail(line)
                || normalizedURL(line) != nil
        }
    }

    /// Cleans common OCR artifacts (clock timestamps, standalone UI action buttons) and joins standalone field labels
    /// with their immediately following value line.
    private static func preprocessOCRLines(_ rawLines: [String]) -> [String] {
        let trimmed = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isClockTimestamp($0) }

        var out: [String] = []
        var i = 0
        while i < trimmed.count {
            let current = trimmed[i]
            if let label = standaloneFieldLabel(current),
               i + 1 < trimmed.count,
               standaloneFieldLabel(trimmed[i + 1]) == nil,
               labeled(trimmed[i + 1]) == nil,
               parseTOTPPayload(trimmed[i + 1]) == nil {
                out.append("\(label): \(trimmed[i + 1])")
                i += 2
            } else if !uiChromeWords.contains(current.lowercased()) {
                out.append(current)
                i += 1
            } else {
                i += 1
            }
        }
        return out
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
