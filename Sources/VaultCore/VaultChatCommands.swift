import CryptoKit
import Foundation

/// Deterministic, on-device commands recognized by the Paste & Parse chat interface.
public enum VaultChatCommand: Equatable, Sendable {
    case lookup(query: String)
    case totp(query: String)
    case reusedPasswords
    case weakPasswords
    case oldPasswords(days: Int)
    case insecureHTTP
    case missingTOTP
    case tag(name: String)
    case generatePassword(length: Int)
    case generatePassphrase(words: Int)
    case help
}

/// Accounts that share the same non-empty password.
/// `id` is derived solely from the SHA-256 digest of sorted credential UUIDs, never from plaintext password material.
public struct ReusedPasswordGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let credentialIDs: [UUID]

    public init(credentialIDs: [UUID]) {
        let sorted = credentialIDs.sorted { $0.uuidString < $1.uuidString }
        self.credentialIDs = sorted
        let canonical = sorted.map(\.uuidString).joined(separator: ",")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        self.id = digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Structured, ID-referenced result produced by executing a `VaultChatCommand` against unlocked credentials.
public enum VaultChatCommandResult: Equatable, Sendable {
    case credentials(headline: String, items: [UUID], emptyHint: String)
    case totpMatches(headline: String, items: [UUID], emptyHint: String)
    case reusedGroups(headline: String, groups: [ReusedPasswordGroup])
    case generated(secret: String, detail: String)
    case help(examples: [String])
}

/// Parses and executes local vault commands without invoking any language model or external service.
public enum VaultChatCommands {
    public static let defaultPasswordLength = 20
    public static let passwordLengthRange = 8...128
    public static let defaultPassphraseWords = 5
    public static let passphraseWordsRange = 3...12
    public static let defaultOldPasswordDays = 365
    public static let oldPasswordDaysRange = 1...3650
    public static let maxCommandLength = 160
    public static let maxEntropyScanLength = 512

    public static let starterExamples: [String] = [
        "find github",
        "code for github",
        "reused passwords",
        "weak passwords",
        "old passwords",
        "http logins",
        "missing 2fa",
        "generate password",
        "generate passphrase",
    ]

    public static let helpExamples: [String] = [
        "find github",
        "code for github",
        "reused passwords",
        "weak passwords",
        "old passwords",
        "passwords older than 90 days",
        "http logins",
        "missing 2fa",
        "tag work",
        "generate 24 char password",
        "generate 6 word passphrase",
        "/help",
    ]

    // MARK: - Parsing

    /// Returns a command only when `input` unambiguously matches a local vault command.
    /// Multi-line text, URLs, key-value credential lines, and compact credential pairs always return `nil`
    /// so they fall through untouched to `SmartPasteParser`.
    public static func parse(_ input: String) -> VaultChatCommand? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxCommandLength else { return nil }
        guard !shouldBypassToPasteParser(trimmed) else { return nil }

        if trimmed.hasPrefix("/") {
            return parseSlashCommand(trimmed)
        }
        return parseNaturalLanguage(trimmed)
    }

    /// Conservative anti-hijack guard ensuring pasted credentials never get misclassified as commands.
    private static func shouldBypassToPasteParser(_ trimmed: String) -> Bool {
        if trimmed.contains(where: \.isNewline) { return true }
        if trimmed.contains("\t") { return true }
        if trimmed.contains("://") { return true }
        if trimmed.contains("|") { return true }
        if trimmed.contains("=") { return true }
        if trimmed.contains(":") { return true }
        if trimmed.contains(" / ") { return true }
        if !trimmed.hasPrefix("/") && trimmed.contains("/") { return true }
        return false
    }

    private static func parseSlashCommand(_ trimmed: String) -> VaultChatCommand? {
        let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }

        let parts = body.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard let rawVerb = parts.first else { return nil }
        let verb = rawVerb.lowercased()
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch verb {
        case "help", "?":
            return arg.isEmpty ? .help : nil

        case "find", "lookup", "search", "login", "show":
            let query = cleanQuery(arg)
            return query.isEmpty ? nil : .lookup(query: query)

        case "totp", "2fa", "otp", "code":
            let query = cleanQuery(arg)
            return query.isEmpty ? nil : .totp(query: query)

        case "reused", "reuse", "duplicates", "duplicate":
            return arg.isEmpty ? .reusedPasswords : nil

        case "weak":
            return arg.isEmpty ? .weakPasswords : nil

        case "old", "stale":
            if arg.isEmpty { return .oldPasswords(days: defaultOldPasswordDays) }
            guard let days = parseNumberArgument(arg, allowedSuffixes: ["d", "day", "days"], range: oldPasswordDaysRange) else {
                return nil
            }
            return .oldPasswords(days: days)

        case "http", "insecure":
            return arg.isEmpty ? .insecureHTTP : nil

        case "no2fa", "nototp", "missing2fa", "missingtotp":
            return arg.isEmpty ? .missingTOTP : nil

        case "tag":
            let name = cleanTagName(arg)
            return name.isEmpty ? nil : .tag(name: name)

        case "gen", "generate", "password", "pw":
            if arg.isEmpty { return .generatePassword(length: defaultPasswordLength) }
            if let passphraseCmd = parsePassphraseArgument(arg) { return passphraseCmd }
            guard let length = parseNumberArgument(
                arg,
                allowedSuffixes: ["char", "chars", "character", "characters"],
                range: passwordLengthRange
            ) else {
                return nil
            }
            return .generatePassword(length: length)

        case "passphrase", "phrase", "words":
            if arg.isEmpty { return .generatePassphrase(words: defaultPassphraseWords) }
            guard let words = parseNumberArgument(arg, allowedSuffixes: ["w", "word", "words"], range: passphraseWordsRange) else {
                return nil
            }
            return .generatePassphrase(words: words)

        default:
            return nil
        }
    }

    private static func parseNaturalLanguage(_ trimmed: String) -> VaultChatCommand? {
        let normalized = collapseWhitespace(trimmed)
        let stripped = stripTrailingSentencePunctuation(normalized)
        guard !stripped.isEmpty else { return nil }
        let lower = stripped.lowercased()

        // 1. Help
        if lower == "help" || lower == "commands" || lower == "what can you do" {
            return .help
        }

        // 2. Passphrase generation
        if let cmd = parseNaturalPassphrase(lower) {
            return cmd
        }

        // 3. Password generation
        if let cmd = parseNaturalPassword(lower) {
            return cmd
        }

        // 4. Reused passwords
        if isReusedQuery(lower) {
            return .reusedPasswords
        }

        // 5. Weak passwords
        if isWeakQuery(lower) {
            return .weakPasswords
        }

        // 6. Old / stale passwords
        if let cmd = parseOldPasswordsQuery(lower) {
            return cmd
        }

        // 7. Insecure HTTP
        if isInsecureHTTPQuery(lower) {
            return .insecureHTTP
        }

        // 8. Missing TOTP / 2FA
        if isMissingTOTPQuery(lower) {
            return .missingTOTP
        }

        // 9. Tag filter
        if let cmd = parseTagQuery(stripped, lower: lower) {
            return cmd
        }

        // 10. TOTP code lookup
        if let cmd = parseTOTPQuery(stripped, lower: lower) {
            return cmd
        }

        // 11. Credential lookup
        if let cmd = parseLookupQuery(stripped, lower: lower) {
            return cmd
        }

        return nil
    }

    private static func parsePassphraseArgument(_ arg: String) -> VaultChatCommand? {
        let lower = collapseWhitespace(arg).lowercased()
        let tokens = lower.split(separator: " ").map(String.init)
        guard tokens.contains("passphrase") || tokens.contains("phrase") else { return nil }
        let remaining = tokens.filter { !["passphrase", "phrase", "word", "words", "with", "of", "a"].contains($0) }
        if remaining.isEmpty { return .generatePassphrase(words: defaultPassphraseWords) }
        if remaining.count == 1, let words = parseClampedInt(remaining[0], range: passphraseWordsRange) {
            return .generatePassphrase(words: words)
        }
        return nil
    }

    private static func parseNaturalPassphrase(_ lower: String) -> VaultChatCommand? {
        let dehyphenated = splitCompoundHyphens(lower)
        let tokens = collapseWhitespace(dehyphenated).split(separator: " ").map(String.init)
        guard tokens.contains("passphrase") || tokens.contains("phrase") else { return nil }

        let allowedWords: Set<String> = [
            "generate", "gen", "new", "make", "create", "random", "strong",
            "a", "me", "for", "with", "of", "passphrase", "phrase", "word", "words",
        ]
        var count: Int?
        for token in tokens {
            if allowedWords.contains(token) { continue }
            if let parsed = parseClampedInt(token, range: passphraseWordsRange), count == nil {
                count = parsed
            } else {
                return nil
            }
        }
        return .generatePassphrase(words: count ?? defaultPassphraseWords)
    }

    private static func parseNaturalPassword(_ lower: String) -> VaultChatCommand? {
        let dehyphenated = splitCompoundHyphens(lower)
        let tokens = collapseWhitespace(dehyphenated).split(separator: " ").map(String.init)
        guard tokens.contains("password") || tokens.contains("pw") else { return nil }

        let triggerVerbs: Set<String> = ["generate", "gen", "new", "make", "create", "random"]
        let hasVerb = tokens.contains(where: { triggerVerbs.contains($0) })
        let hasLengthUnit = tokens.contains(where: { ["char", "chars", "character", "characters", "length"].contains($0) })
        guard hasVerb || hasLengthUnit else { return nil }

        let allowedWords: Set<String> = [
            "generate", "gen", "new", "make", "create", "random", "strong",
            "a", "me", "for", "with", "of", "length", "password", "pw",
            "char", "chars", "character", "characters",
        ]
        var length: Int?
        for token in tokens {
            if allowedWords.contains(token) { continue }
            if let parsed = parseClampedInt(token, range: passwordLengthRange), length == nil {
                length = parsed
            } else {
                return nil
            }
        }
        return .generatePassword(length: length ?? defaultPasswordLength)
    }

    private static func isReusedQuery(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "reused", "reused password", "reused passwords", "reused logins", "reused accounts",
            "duplicate password", "duplicate passwords", "shared password", "shared passwords",
            "show reused passwords", "show reused logins", "find reused passwords", "list reused passwords",
            "check reused passwords", "any reused passwords",
            "which accounts share a password", "which accounts share passwords",
            "which logins share a password", "which logins share passwords",
            "accounts sharing a password", "logins sharing a password",
            "accounts with reused passwords", "logins with reused passwords",
        ]
        return exact.contains(lower)
    }

    private static func isWeakQuery(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "weak", "weak password", "weak passwords", "weak login", "weak logins", "weak accounts",
            "show weak passwords", "show weak logins", "show weak accounts",
            "find weak passwords", "find weak logins", "find weak accounts",
            "list weak passwords", "list weak logins", "check weak passwords",
            "which passwords are weak", "which logins are weak",
            "which accounts have weak passwords", "accounts with weak passwords", "logins with weak passwords",
        ]
        return exact.contains(lower)
    }

    private static func parseOldPasswordsQuery(_ lower: String) -> VaultChatCommand? {
        let exactDefault: Set<String> = [
            "old password", "old passwords", "old logins", "old accounts",
            "stale password", "stale passwords", "stale logins", "stale accounts",
            "outdated passwords", "outdated logins", "aged passwords",
            "show old passwords", "find old passwords", "list old passwords", "check old passwords",
            "show stale passwords", "find stale passwords", "list stale passwords", "check stale passwords",
            "show old logins", "show stale logins",
        ]
        if exactDefault.contains(lower) {
            return .oldPasswords(days: defaultOldPasswordDays)
        }

        let prefixes = [
            "show passwords older than ", "find passwords older than ", "list passwords older than ",
            "show logins older than ", "find logins older than ",
            "passwords older than ", "logins older than ", "accounts older than ", "older than ",
            "old passwords ", "stale passwords ",
        ]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let tail = String(lower.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if let days = parseNumberArgument(tail, allowedSuffixes: ["d", "day", "days"], range: oldPasswordDaysRange) {
                return .oldPasswords(days: days)
            }
        }
        return nil
    }

    private static func isInsecureHTTPQuery(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "http", "http login", "http logins", "http url", "http urls", "http sites", "http websites", "http accounts",
            "plain http", "insecure http", "insecure url", "insecure urls", "insecure login", "insecure logins",
            "unencrypted urls", "unencrypted logins", "non-https logins", "non https logins",
            "show http logins", "find http logins", "list http logins",
            "show http urls", "find http urls", "list http urls",
            "show insecure urls", "find insecure urls", "list insecure urls",
            "show insecure logins", "find insecure logins", "check http logins",
        ]
        return exact.contains(lower)
    }

    private static func isMissingTOTPQuery(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "missing 2fa", "missing totp", "missing otp",
            "without 2fa", "without totp", "without otp",
            "no 2fa", "no totp", "no otp",
            "accounts without 2fa", "logins without 2fa", "accounts missing 2fa", "logins missing 2fa",
            "accounts without totp", "logins without totp", "accounts missing totp", "logins missing totp",
            "show missing 2fa", "find missing 2fa", "list missing 2fa",
            "show logins without 2fa", "find logins without 2fa", "show accounts without 2fa",
            "show missing totp", "find missing totp", "show logins without totp",
            "which accounts are missing 2fa", "which accounts lack 2fa",
            "which logins are missing 2fa", "which logins lack 2fa",
            "which accounts dont have 2fa", "which accounts don't have 2fa",
            "which logins dont have 2fa", "which logins don't have 2fa",
        ]
        return exact.contains(lower)
    }

    private static func parseTagQuery(_ original: String, lower: String) -> VaultChatCommand? {
        let prefixes = [
            "show logins tagged with ", "find logins tagged with ",
            "show logins tagged ", "find logins tagged ",
            "show accounts tagged with ", "find accounts tagged with ",
            "show accounts tagged ", "find accounts tagged ",
            "logins tagged with ", "logins tagged ",
            "accounts tagged with ", "accounts tagged ",
            "show tag ", "find tag ", "tagged with ", "tagged ", "tags ", "tag ",
        ]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let start = original.index(original.startIndex, offsetBy: prefix.count)
            let name = cleanTagName(String(original[start...]))
            return name.isEmpty ? nil : .tag(name: name)
        }
        return nil
    }

    private static func parseTOTPQuery(_ original: String, lower: String) -> VaultChatCommand? {
        let prefixes = [
            "show my one-time code for ", "show one-time code for ", "get my one-time code for ", "get one-time code for ",
            "show my one time code for ", "show one time code for ", "get my one time code for ", "get one time code for ",
            "show my 2fa code for ", "show 2fa code for ", "get my 2fa code for ", "get 2fa code for ",
            "show my totp code for ", "show totp code for ", "get my totp code for ", "get totp code for ",
            "show my otp code for ", "show otp code for ", "get my otp code for ", "get otp code for ",
            "show my code for ", "show code for ", "get my code for ", "get code for ",
            "show my 2fa for ", "show 2fa for ", "get my 2fa for ", "get 2fa for ",
            "show my totp for ", "show totp for ", "get my totp for ", "get totp for ",
            "show my otp for ", "show otp for ", "get my otp for ", "get otp for ",
            "one-time code for ", "one time code for ", "verification code for ", "auth code for ",
            "2fa code for ", "totp code for ", "otp code for ",
            "code for ", "2fa for ", "totp for ", "otp for ",
            "2fa ", "totp ", "otp ",
        ]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let start = original.index(original.startIndex, offsetBy: prefix.count)
            let query = cleanLookupSubject(String(original[start...]))
            return query.isEmpty ? nil : .totp(query: query)
        }
        return nil
    }

    private static func parseLookupQuery(_ original: String, lower: String) -> VaultChatCommand? {
        let prefixes = [
            "search for ", "look up ", "show me ",
            "lookup ", "search ", "find ", "show ", "get ",
        ]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let start = original.index(original.startIndex, offsetBy: prefix.count)
            let raw = String(original[start...])
            let query = cleanLookupSubject(raw)
            return query.isEmpty ? nil : .lookup(query: query)
        }
        return nil
    }

    // MARK: - Execution

    /// Executes `command` deterministically against live (non-deleted) credentials.
    public static func execute(_ command: VaultChatCommand,
                               credentials: [Credential],
                               now: Date = Date()) -> VaultChatCommandResult {
        let live = credentials.filter { !$0.deleted.value }

        switch command {
        case .lookup(let query):
            let matches = sortedDeterministically(live.filter { matchesQuery($0, query: query) })
            let headline = switch matches.count {
            case 0: "No logins matching “\(query)”"
            case 1: "1 login matching “\(query)”"
            default: "\(matches.count) logins matching “\(query)”"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "Try searching by site name, username, URL, or tag."
            )

        case .totp(let query):
            let matches = sortedDeterministically(live.filter {
                hasValidTOTP($0) && matchesQuery($0, query: query)
            })
            let headline = switch matches.count {
            case 0: "No one-time codes matching “\(query)”"
            case 1: "One-time code for “\(query)”"
            default: "\(matches.count) one-time codes matching “\(query)”"
            }
            return .totpMatches(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "No matching login has a valid one-time code secret."
            )

        case .reusedPasswords:
            var byPassword: [String: [UUID]] = [:]
            for c in live where !c.password.value.isEmpty {
                byPassword[c.password.value, default: []].append(c.id)
            }
            let groups = byPassword.values
                .filter { $0.count >= 2 }
                .map { ReusedPasswordGroup(credentialIDs: $0) }
                .sorted { a, b in
                    if a.credentialIDs.count != b.credentialIDs.count {
                        return a.credentialIDs.count > b.credentialIDs.count
                    }
                    return a.id < b.id
                }
            let totalAccounts = groups.reduce(0) { $0 + $1.credentialIDs.count }
            let headline = switch groups.count {
            case 0: "No reused passwords found"
            case 1: "1 reused password across \(totalAccounts) logins"
            default: "\(groups.count) reused passwords across \(totalAccounts) logins"
            }
            return .reusedGroups(headline: headline, groups: groups)

        case .weakPasswords:
            let scored: [(Credential, Double)] = live.compactMap { c in
                let pw = c.password.value
                guard !pw.isEmpty else { return nil }
                let bits = estimatedEntropyBits(pw)
                guard isWeakPassword(pw, bits: bits) else { return nil }
                return (c, bits)
            }
            let matches = scored.sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                return compareDeterministically(a.0, b.0)
            }.map(\.0)
            let headline = switch matches.count {
            case 0: "No weak passwords found"
            case 1: "1 login with a weak password"
            default: "\(matches.count) logins with weak passwords"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "Every saved password meets the local strength check."
            )

        case .oldPasswords(let rawDays):
            let days = clamp(rawDays, to: oldPasswordDaysRange)
            let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
            let matches = live
                .filter { !$0.password.value.isEmpty && $0.password.stamp.date <= cutoff }
                .sorted { a, b in
                    if a.password.stamp != b.password.stamp { return a.password.stamp < b.password.stamp }
                    return compareDeterministically(a, b)
                }
            let unit = days == 1 ? "day" : "days"
            let headline = switch matches.count {
            case 0: "No passwords older than \(days) \(unit)"
            case 1: "1 password older than \(days) \(unit)"
            default: "\(matches.count) passwords older than \(days) \(unit)"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "All saved passwords have been updated within the last \(days) \(unit)."
            )

        case .insecureHTTP:
            let matches = sortedDeterministically(live.filter { c in
                c.urls.value.contains(where: isInsecureHTTPURL)
            })
            let headline = switch matches.count {
            case 0: "No insecure HTTP logins found"
            case 1: "1 login using plain HTTP"
            default: "\(matches.count) logins using plain HTTP"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "No saved logins point to unencrypted http:// websites."
            )

        case .missingTOTP:
            let matches = sortedDeterministically(live.filter { !hasValidTOTP($0) })
            let headline = switch matches.count {
            case 0: "All logins have a one-time code"
            case 1: "1 login without a one-time code"
            default: "\(matches.count) logins without a one-time code"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "Every login in your vault already has a valid one-time code."
            )

        case .tag(let name):
            let trimmedTag = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = sortedDeterministically(live.filter { c in
                c.tags.value.contains { $0.caseInsensitiveCompare(trimmedTag) == .orderedSame }
            })
            let headline = switch matches.count {
            case 0: "No logins tagged “\(trimmedTag)”"
            case 1: "1 login tagged “\(trimmedTag)”"
            default: "\(matches.count) logins tagged “\(trimmedTag)”"
            }
            return .credentials(
                headline: headline,
                items: matches.map(\.id),
                emptyHint: "No logins currently have the “\(trimmedTag)” tag."
            )

        case .generatePassword(let rawLength):
            let length = clamp(rawLength, to: passwordLengthRange)
            let secret = (try? PasswordGenerator.password(PasswordOptions(length: length))) ?? ""
            return .generated(secret: secret, detail: "\(length)-character random password")

        case .generatePassphrase(let rawWords):
            let words = clamp(rawWords, to: passphraseWordsRange)
            let secret = (try? PasswordGenerator.passphrase(PassphraseOptions(wordCount: words))) ?? ""
            return .generated(secret: secret, detail: "\(words)-word random passphrase")

        case .help:
            return .help(examples: helpExamples)
        }
    }

    // MARK: - Local Security & Matching Helpers

    private static func hasValidTOTP(_ credential: Credential) -> Bool {
        let raw = credential.totpSecret.value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !raw.isEmpty && TOTP(raw) != nil
    }

    private static func matchesQuery(_ credential: Credential, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return false }

        func fieldContains(_ needle: String) -> Bool {
            credential.title.value.localizedCaseInsensitiveContains(needle)
                || credential.username.value.localizedCaseInsensitiveContains(needle)
                || credential.urls.value.contains { $0.localizedCaseInsensitiveContains(needle) }
                || credential.tags.value.contains { $0.localizedCaseInsensitiveContains(needle) }
        }

        if fieldContains(q) { return true }
        let terms = q.split(whereSeparator: \.isWhitespace).map(String.init)
        guard terms.count > 1 else { return false }
        return terms.allSatisfy(fieldContains)
    }

    private static func estimatedEntropyBits(_ password: String) -> Double {
        let sample = password.count > maxEntropyScanLength
            ? String(password.prefix(maxEntropyScanLength))
            : password
        var pool = 0
        let scalars = sample.unicodeScalars
        if scalars.contains(where: { ("a"..."z").contains($0) }) { pool += 26 }
        if scalars.contains(where: { ("A"..."Z").contains($0) }) { pool += 26 }
        if scalars.contains(where: { ("0"..."9").contains($0) }) { pool += 10 }
        if scalars.contains(where: { $0.isASCII && !CharacterSet.alphanumerics.contains($0) }) { pool += 33 }
        if scalars.contains(where: { !$0.isASCII }) { pool += 100 }
        let effectiveLength = min(sample.count, Set(sample).count * 3)
        return pool == 0 ? 0 : Double(effectiveLength) * log2(Double(pool))
    }

    private static func isWeakPassword(_ password: String, bits: Double) -> Bool {
        let boundedLength = min(password.count, maxEntropyScanLength)
        return boundedLength < 8 || bits < 40
    }

    private static func isInsecureHTTPURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("http://") else { return false }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "http",
              var host = comps.host?.lowercased(),
              !host.isEmpty
        else { return false }

        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host == "[::1]"
            || host.hasSuffix(".local")
            || host.hasSuffix(".localhost")
        {
            return false
        }
        return true
    }

    private static func displayTitle(_ credential: Credential) -> String {
        if !credential.title.value.isEmpty { return credential.title.value }
        if let host = credential.urls.value.lazy.compactMap({ URLMatcher.site($0)?.host }).first { return host }
        return credential.username.value.isEmpty ? "Untitled" : credential.username.value
    }

    private static func compareDeterministically(_ a: Credential, _ b: Credential) -> Bool {
        let cmp = displayTitle(a).localizedStandardCompare(displayTitle(b))
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return a.id.uuidString < b.id.uuidString
    }

    private static func sortedDeterministically(_ credentials: [Credential]) -> [Credential] {
        credentials.sorted(by: compareDeterministically)
    }

    // MARK: - String & Number Helpers

    private static func collapseWhitespace(_ string: String) -> String {
        string.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Replaces hyphens between alphanumeric tokens (e.g. "6-word", "24-char") with spaces while keeping leading minus signs intact.
    private static func splitCompoundHyphens(_ string: String) -> String {
        let chars = Array(string)
        var out = ""
        out.reserveCapacity(chars.count)
        for i in chars.indices {
            if chars[i] == "-",
               i > 0, i + 1 < chars.count,
               (chars[i - 1].isLetter || chars[i - 1].isNumber),
               (chars[i + 1].isLetter || chars[i + 1].isNumber)
            {
                out.append(" ")
            } else {
                out.append(chars[i])
            }
        }
        return out
    }

    private static func stripTrailingSentencePunctuation(_ string: String) -> String {
        var result = string
        while let last = result.last, last == "?" || last == "!" {
            result.removeLast()
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func cleanQuery(_ raw: String) -> String {
        let trimmed = collapseWhitespace(raw).trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”"))
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanTagName(_ raw: String) -> String {
        var name = cleanQuery(raw)
        if name.hasPrefix("#") {
            name.removeFirst()
            name = name.trimmingCharacters(in: .whitespaces)
        }
        return name
    }

    private static func cleanLookupSubject(_ raw: String) -> String {
        var text = cleanQuery(raw)
        let leadingFillers = [
            "my ", "the ", "login for ", "logins for ", "account for ", "accounts for ",
            "credential for ", "credentials for ", "password for ", "passwords for ",
        ]
        var changed = true
        while changed {
            changed = false
            let lower = text.lowercased()
            for filler in leadingFillers where lower.hasPrefix(filler) {
                let candidate = String(text.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty {
                    text = candidate
                    changed = true
                    break
                }
            }
        }

        let trailingFillers = [
            " login", " logins", " account", " accounts", " credential", " credentials", " password", " passwords",
        ]
        changed = true
        while changed {
            changed = false
            let lower = text.lowercased()
            for filler in trailingFillers where lower.hasSuffix(filler) {
                let candidate = String(text.dropLast(filler.count)).trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty {
                    text = candidate
                    changed = true
                    break
                }
            }
        }
        return text
    }

    private static func parseNumberArgument(_ raw: String,
                                            allowedSuffixes: [String],
                                            range: ClosedRange<Int>) -> Int? {
        let lower = collapseWhitespace(raw).lowercased()
        if let direct = parseClampedInt(lower, range: range) {
            return direct
        }
        // Handle compact suffix like "90d"
        for suffix in allowedSuffixes where lower.hasSuffix(suffix) {
            let prefix = String(lower.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let value = parseClampedInt(prefix, range: range) {
                return value
            }
        }
        return nil
    }

    private static func parseClampedInt(_ token: String, range: ClosedRange<Int>) -> Int? {
        guard !token.isEmpty else { return nil }
        let isNegative = token.hasPrefix("-")
        let digits = isNegative ? token.dropFirst() : Substring(token)
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        if let value = Int(token) {
            return clamp(value, to: range)
        }
        return isNegative ? range.lowerBound : range.upperBound
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
