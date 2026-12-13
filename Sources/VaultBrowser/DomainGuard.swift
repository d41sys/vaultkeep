import Foundation

/// A local warning describing why a visited domain resembles a domain already saved in the vault.
public struct DomainWarning: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case punycodeHomograph = "punycode-homograph"
        case mixedScript = "mixed-script"
        case deceptiveSubdomain = "deceptive-subdomain"
        case typosquat
    }

    public var kind: Kind
    public var visitedHost: String
    public var similarToHost: String
    public var message: String

    public init(kind: Kind, visitedHost: String, similarToHost: String, message: String) {
        self.kind = kind
        self.visitedHost = visitedHost
        self.similarToHost = similarToHost
        self.message = message
    }
}

/// Offline look-alike domain detector comparing a visited URL against domains saved in the vault.
/// Never relaxes `URLMatcher.match`; purely advisory warnings so the user can spot phishing pages.
public enum DomainGuard {
    public static let maxWarnings = 3
    private static let maxHostLength = 253
    private static let maxLabelLength = 63

    private static let twoLabelPublicSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "net.uk",
        "com.au", "net.au", "org.au",
        "co.jp", "ne.jp", "or.jp", "go.jp", "ac.jp",
        "com.br", "net.br", "org.br",
        "com.cn", "net.cn", "org.cn",
        "co.nz", "net.nz", "org.nz",
        "co.in", "net.in", "org.in",
        "com.mx", "co.kr", "or.kr",
        "com.tw", "org.tw",
        "com.sg", "com.hk", "co.za", "co.il",
        "com.tr", "com.ar", "com.ua", "com.pl", "com.es",
        "co.id", "com.my", "com.ph", "com.vn", "com.th",
    ]

    /// Generic service prefixes that appear legitimately as hyphenated words or subdomains on unrelated sites.
    private static let genericStems: Set<String> = [
        "login", "signin", "signup", "mail", "email", "auth", "oauth", "account", "accounts",
        "secure", "security", "support", "portal", "admin", "cloud", "online", "service", "services",
        "home", "shop", "store", "docs", "blog", "news", "help", "info", "test", "demo", "staging",
        "verify", "update", "status", "billing", "checkout", "forum", "wiki", "chat", "console",
        "dashboard", "panel", "mobile", "beta", "alpha", "static", "assets", "media", "files",
    ]

    /// Returns up to `maxWarnings` look-alike warnings for `requestedURL` against `savedURLs`.
    public static func warnings(for requestedURL: String, against savedURLs: [String]) -> [DomainWarning] {
        guard let visited = ParsedHost(url: requestedURL) else { return [] }

        var seenSaved = Set<String>()
        var parsedSaved: [ParsedHost] = []
        for raw in savedURLs {
            guard let host = ParsedHost(url: raw), seenSaved.insert(host.normalized).inserted else { continue }
            parsedSaved.append(host)
        }
        guard !parsedSaved.isEmpty else { return [] }

        // Visiting a host that is itself saved in the vault (regardless of scheme/port, or its Unicode/Punycode twin)
        // never triggers a look-alike warning against another saved site.
        if parsedSaved.contains(where: { $0.normalized == visited.normalized || $0.decodedHost == visited.decodedHost }) {
            return []
        }

        // Deterministic comparison order regardless of vault ordering.
        parsedSaved.sort { $0.normalized < $1.normalized }

        var byTarget: [String: DomainWarning] = [:]
        var dedupKeys = Set<String>()

        for saved in parsedSaved {
            // Skip exact host or valid subdomain of this saved host regardless of scheme/port
            // (e.g. http://github.com or https://github.com:8443 when https://github.com is saved).
            if visited.isSameOrSubdomain(of: saved) { continue }

            guard let warning = detect(visited: visited, saved: saved) else { continue }
            let key = "\(warning.kind.rawValue)\n\(warning.similarToHost)"
            guard dedupKeys.insert(key).inserted else { continue }
            if let existing = byTarget[warning.similarToHost] {
                if severityRank(warning.kind) < severityRank(existing.kind) {
                    byTarget[warning.similarToHost] = warning
                }
            } else {
                byTarget[warning.similarToHost] = warning
            }
        }

        return byTarget.values
            .sorted { a, b in
                let ra = severityRank(a.kind), rb = severityRank(b.kind)
                if ra != rb { return ra < rb }
                return a.similarToHost < b.similarToHost
            }
            .prefix(maxWarnings)
            .map { $0 }
    }

    private static func severityRank(_ kind: DomainWarning.Kind) -> Int {
        switch kind {
        case .punycodeHomograph: 0
        case .mixedScript: 1
        case .deceptiveSubdomain: 2
        case .typosquat: 3
        }
    }

    private static func detect(visited: ParsedHost, saved: ParsedHost) -> DomainWarning? {
        // 1. Punycode / IDN homograph & mixed-script detection.
        if visited.hasPunycode || visited.hasNonASCII {
            let skeletonMatches = visited.skeletonRegistrableDomain == saved.skeletonRegistrableDomain
                || (visited.skeletonStem == saved.skeletonStem && saved.skeletonStem.count >= 4)
            if skeletonMatches {
                if visited.hasPunycode {
                    return DomainWarning(
                        kind: .punycodeHomograph,
                        visitedHost: visited.normalized,
                        similarToHost: saved.normalized,
                        message: "This address uses internationalized Punycode characters that look like \(saved.normalized)."
                    )
                }
                if visited.hasMixedScript {
                    return DomainWarning(
                        kind: .mixedScript,
                        visitedHost: visited.normalized,
                        similarToHost: saved.normalized,
                        message: "This address mixes character scripts to look like \(saved.normalized)."
                    )
                }
                return DomainWarning(
                    kind: .punycodeHomograph,
                    visitedHost: visited.normalized,
                    similarToHost: saved.normalized,
                    message: "This address uses non-ASCII characters that look like \(saved.normalized)."
                )
            }
        }

        // Remaining checks require distinct registrable domains.
        guard visited.registrableDomain != saved.registrableDomain else { return nil }

        // 2. Deceptive subdomain or hyphenated look-alike affix on a different registrable domain.
        if isDeceptiveSubdomainOrAffix(visited: visited, saved: saved) {
            return DomainWarning(
                kind: .deceptiveSubdomain,
                visitedHost: visited.normalized,
                similarToHost: saved.normalized,
                message: "This address includes \(saved.normalized) inside a different domain (\(visited.registrableDomain))."
            )
        }

        // 3. Bounded typosquatting via Damerau-Levenshtein distance on registrable stems.
        let a = visited.skeletonStem
        let b = saved.skeletonStem
        let minLen = min(a.count, b.count)
        guard minLen >= 5, a != b else { return nil }
        let maxDistance = minLen >= 9 ? 2 : 1
        // O(1) length-difference fast-reject before running Damerau-Levenshtein.
        guard abs(a.count - b.count) <= maxDistance else { return nil }
        let dist = damerauLevenshtein(a, b, maxDistance: maxDistance)
        if dist >= 1 && dist <= maxDistance {
            return DomainWarning(
                kind: .typosquat,
                visitedHost: visited.normalized,
                similarToHost: saved.normalized,
                message: "This address looks very similar to your saved site \(saved.normalized)."
            )
        }

        return nil
    }

    private static func isDeceptiveSubdomainOrAffix(visited: ParsedHost, saved: ParsedHost) -> Bool {
        let savedRegLabels = saved.registrableDomain.split(separator: ".").map(String.init)
        let subs = visited.subdomainLabels

        // e.g. github.com.evil.io or login.github.com.evil.io
        if !savedRegLabels.isEmpty && subs.count >= savedRegLabels.count {
            for start in 0...(subs.count - savedRegLabels.count) {
                if Array(subs[start..<(start + savedRegLabels.count)]) == savedRegLabels {
                    return true
                }
            }
        }

        // e.g. github-com.evil.io or github.com-login.evil.io
        let hyphenatedReg = saved.registrableDomain.replacingOccurrences(of: ".", with: "-")
        if subs.contains(hyphenatedReg) { return true }
        if subs.count >= 2 {
            for i in 0..<(subs.count - 1) {
                if subs[i] == saved.stem && subs[i + 1].hasPrefix(saved.publicSuffix + "-") {
                    return true
                }
            }
        }

        // Hyphenated prefix/suffix on the registrable stem: login-github.com, github-security.net
        if saved.stem.count >= 4 && !genericStems.contains(saved.stem) {
            let tokens = visited.stem.split(separator: "-").map(String.init)
            if tokens.count >= 2 && tokens.contains(saved.stem) {
                return true
            }
        }

        return false
    }

    // MARK: - Host parsing

    private struct ParsedHost {
        let normalized: String
        let labels: [String]
        let publicSuffix: String
        let registrableDomain: String
        let stem: String
        let subdomainLabels: [String]
        let hasPunycode: Bool
        let hasNonASCII: Bool
        let hasMixedScript: Bool
        let decodedHost: String
        let skeletonRegistrableDomain: String
        let skeletonStem: String

        init?(url raw: String) {
            guard let host = DomainGuard.extractNormalizedHost(from: raw) else { return nil }
            let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard labels.count >= 2 else { return nil }

            let lastTwo = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
            let suffixCount: Int
            if DomainGuard.twoLabelPublicSuffixes.contains(lastTwo) {
                guard labels.count >= 3 else { return nil }
                suffixCount = 2
            } else {
                suffixCount = 1
            }

            let regStart = labels.count - suffixCount - 1
            self.normalized = host
            self.labels = labels
            self.publicSuffix = labels[(labels.count - suffixCount)...].joined(separator: ".")
            self.registrableDomain = labels[regStart...].joined(separator: ".")
            self.stem = labels[regStart]
            self.subdomainLabels = Array(labels[..<regStart])

            var anyPunycode = false
            var anyNonASCII = false
            var decodedLabels: [String] = []
            decodedLabels.reserveCapacity(labels.count)

            for label in labels {
                if label.hasPrefix("xn--") {
                    anyPunycode = true
                    if let decoded = DomainGuard.decodePunycode(label) {
                        decodedLabels.append(decoded.lowercased())
                    } else {
                        decodedLabels.append(label)
                    }
                } else {
                    if label.unicodeScalars.contains(where: { $0.value > 0x7F }) {
                        anyNonASCII = true
                    }
                    decodedLabels.append(label)
                }
            }

            self.hasPunycode = anyPunycode
            self.hasNonASCII = anyNonASCII
            self.decodedHost = decodedLabels.joined(separator: ".")
            self.hasMixedScript = DomainGuard.detectMixedScript(in: decodedLabels)

            let skeletonLabels = decodedLabels.map(DomainGuard.confusableSkeleton)
            self.skeletonRegistrableDomain = skeletonLabels[regStart...].joined(separator: ".")
            self.skeletonStem = skeletonLabels[regStart]
        }

        func isSameOrSubdomain(of saved: ParsedHost) -> Bool {
            normalized == saved.normalized
                || normalized.hasSuffix("." + saved.normalized)
                || decodedHost == saved.decodedHost
                || decodedHost.hasSuffix("." + saved.decodedHost)
        }
    }

    static func extractNormalizedHost(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let authority: Substring
        if let schemeRange = trimmed.range(of: "://") {
            let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
            guard scheme == "https" || scheme == "http" else { return nil }
            let afterScheme = trimmed[schemeRange.upperBound...]
            let end = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
            authority = afterScheme[..<end]
        } else {
            // Bare host (e.g. saved URL without scheme), reject other schemes like "mailto:a@b".
            if let colon = trimmed.firstIndex(of: ":") {
                let afterColon = trimmed[trimmed.index(after: colon)...]
                let portPart = afterColon.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
                guard !portPart.isEmpty && portPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
            let end = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
            authority = trimmed[..<end]
        }

        guard !authority.isEmpty else { return nil }
        // Reject whitespace and ASCII control characters in authority.
        for scalar in authority.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F { return nil }
        }

        // Strip optional userinfo (`user:pass@host`).
        let hostPort: Substring
        if let at = authority.lastIndex(of: "@") {
            hostPort = authority[authority.index(after: at)...]
        } else {
            hostPort = authority
        }
        guard !hostPort.isEmpty else { return nil }

        // Skip bracketed IPv6 literals.
        if hostPort.hasPrefix("[") || hostPort.contains("]") { return nil }

        // Strip optional `:port`; multiple colons indicate an IPv6 literal (skipped).
        let rawHost: Substring
        if let firstColon = hostPort.firstIndex(of: ":") {
            if hostPort[hostPort.index(after: firstColon)...].contains(":") { return nil }
            let portPart = hostPort[hostPort.index(after: firstColon)...]
            guard !portPart.isEmpty && portPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            rawHost = hostPort[..<firstColon]
        } else {
            rawHost = hostPort
        }

        var host = String(rawHost).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= maxHostLength, host.count <= maxHostLength else { return nil }

        var labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= maxLabelLength, label.count <= maxLabelLength else { return nil }
        }

        // Skip .local, .localhost, IPv4 literals, and numeric TLDs.
        guard let tld = labels.last, tld != "local", tld != "localhost" else { return nil }
        if tld.allSatisfy({ $0.isASCII && $0.isNumber }) { return nil }
        if labels.count == 4 && labels.allSatisfy({ UInt8($0) != nil }) { return nil }

        // Strip leading "www." only when the remainder still has >= 2 labels and is not a 2-label public suffix.
        if labels.first == "www", labels.count >= 3 {
            let remainder = labels.dropFirst().joined(separator: ".")
            if !twoLabelPublicSuffixes.contains(remainder) {
                labels.removeFirst()
                host = remainder
            }
        }

        return host
    }

    // MARK: - Overflow-safe RFC 3492 Punycode Decoder

    /// Decodes an `"xn--..."` ASCII label to its Unicode string, returning `nil` on malformed or overflowing input.
    static func decodePunycode(_ label: String) -> String? {
        guard label.hasPrefix("xn--") else { return nil }
        let body = Array(label.dropFirst(4).utf8)
        guard !body.isEmpty, body.count <= maxLabelLength else { return nil }

        let base = 36
        let tmin = 1
        let tmax = 26
        let skew = 38
        let damp = 700
        let maxDecodedScalars = 256

        var output: [UInt32] = []
        var idx = 0

        if let delim = body.lastIndex(of: 0x2D) { // '-'
            for b in body[..<delim] {
                guard b < 0x80 else { return nil }
                output.append(UInt32(b))
            }
            idx = delim + 1
        }

        var n = 128
        var i = 0
        var bias = 72

        while idx < body.count {
            let oldi = i
            var w = 1
            var k = base

            while true {
                guard idx < body.count else { return nil }
                guard let digit = punycodeDigit(body[idx]) else { return nil }
                idx += 1

                guard digit <= (Int.max - i) / w else { return nil }
                i += digit * w

                let t: Int
                if k <= bias {
                    t = tmin
                } else if k >= bias + tmax {
                    t = tmax
                } else {
                    t = k - bias
                }

                if digit < t { break }
                let factor = base - t
                guard w <= Int.max / factor else { return nil }
                w *= factor
                guard k <= Int.max - base else { return nil }
                k += base
            }

            let outLen = output.count + 1
            guard outLen <= maxDecodedScalars else { return nil }

            // Adapt bias (RFC 3492 Section 6.1).
            var delta = oldi == 0 ? (i - oldi) / damp : (i - oldi) / 2
            delta += delta / outLen
            var adaptK = 0
            let limit = ((base - tmin) * tmax) / 2
            while delta > limit {
                delta /= (base - tmin)
                adaptK += base
            }
            bias = adaptK + ((base - tmin + 1) * delta) / (delta + skew)

            let nDelta = i / outLen
            guard nDelta <= 0x10FFFF - n else { return nil }
            n += nDelta
            i %= outLen

            guard let scalar = Unicode.Scalar(n) else { return nil }
            output.insert(scalar.value, at: i)
            i += 1
        }

        var view = String.UnicodeScalarView()
        view.reserveCapacity(output.count)
        for v in output {
            guard let s = Unicode.Scalar(v) else { return nil }
            view.append(s)
        }
        return String(view)
    }

    private static func punycodeDigit(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x61...0x7A: Int(byte - 0x61)        // 'a'...'z' -> 0...25
        case 0x41...0x5A: Int(byte - 0x41)        // 'A'...'Z' -> 0...25
        case 0x30...0x39: Int(byte - 0x30) + 26   // '0'...'9' -> 26...35
        default: nil
        }
    }

    // MARK: - Script & Confusable Skeleton

    private enum Script: Hashable {
        case latin
        case cyrillic
        case greek
        case otherNonASCII
    }

    private static func script(of scalar: Unicode.Scalar) -> Script? {
        let v = scalar.value
        if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            || (0x00C0...0x024F).contains(v) || (0x1E00...0x1EFF).contains(v) {
            return .latin
        }
        if (0x0400...0x052F).contains(v) {
            return .cyrillic
        }
        if (0x0370...0x03FF).contains(v) || (0x1F00...0x1FFF).contains(v) {
            return .greek
        }
        if v > 0x7F && scalar.properties.isAlphabetic {
            return .otherNonASCII
        }
        return nil
    }

    private static func detectMixedScript(in decodedLabels: [String]) -> Bool {
        var hostScripts = Set<Script>()
        for label in decodedLabels {
            var labelScripts = Set<Script>()
            for scalar in label.unicodeScalars {
                if let s = script(of: scalar) {
                    labelScripts.insert(s)
                    hostScripts.insert(s)
                }
            }
            if labelScripts.count > 1 { return true }
        }
        // Combining a non-Latin script label (e.g. Cyrillic stem) with a Latin TLD (e.g. .com) is mixed-script.
        return hostScripts.contains(.latin) && hostScripts.count > 1
    }

    private static let confusableMap: [UInt32: String] = [
        // Cyrillic lowercase & extensions
        0x0430: "a", // а
        0x0435: "e", // е
        0x0451: "e", // ё
        0x0456: "i", // і
        0x0457: "i", // ї
        0x0458: "j", // ј
        0x043A: "k", // к
        0x04CF: "l", // ӏ (palochka)
        0x04C0: "l", // Ӏ
        0x043C: "m", // м
        0x043E: "o", // о
        0x0440: "p", // р
        0x0441: "c", // с
        0x0455: "s", // ѕ
        0x0442: "t", // т
        0x0443: "y", // у
        0x0445: "x", // х
        0x0475: "v", // ѵ
        0x04BB: "h", // һ
        0x0501: "d", // ԁ
        0x051B: "q", // ԛ
        0x051D: "w", // ԝ
        // Armenian / IPA lookalikes
        0x0261: "g", // ɡ
        0x0578: "n", // ո
        // Greek lowercase
        0x03B1: "a", // α
        0x03B2: "b", // β
        0x03B5: "e", // ε
        0x03B9: "i", // ι
        0x03BA: "k", // κ
        0x03BD: "v", // ν
        0x03BF: "o", // ο
        0x03C1: "p", // ρ
        0x03C2: "c", // ς
        0x03C4: "t", // τ
        0x03C5: "u", // υ
        0x03C7: "x", // χ
        // Latin extended lookalikes
        0x0131: "i", // ı (dotless i)
        0x0142: "l", // ł
        0x00F8: "o", // ø
        0x0111: "d", // đ
        0x00F0: "d", // ð
        0x00DF: "ss", // ß
        0x2113: "l", // ℓ
    ]

    static func confusableSkeleton(_ label: String) -> String {
        var result = ""
        result.reserveCapacity(label.count)
        for scalar in label.unicodeScalars {
            if let mapped = confusableMap[scalar.value] {
                result.append(mapped)
            } else if scalar.value < 0x80 {
                result.unicodeScalars.append(scalar)
            } else {
                let folded = String(scalar).folding(options: [.diacriticInsensitive, .caseInsensitive],
                                                    locale: Locale(identifier: "en_US_POSIX"))
                result.append(folded)
            }
        }
        return result
    }

    // MARK: - Bounded Damerau-Levenshtein (Optimal String Alignment)

    /// Computes Optimal String Alignment (restricted Damerau-Levenshtein) distance with early exit above `maxDistance`.
    static func damerauLevenshtein(_ lhs: String, _ rhs: String, maxDistance: Int) -> Int {
        let a = Array(lhs.unicodeScalars)
        let b = Array(rhs.unicodeScalars)
        let m = a.count
        let n = b.count
        if abs(m - n) > maxDistance { return maxDistance + 1 }
        if m == 0 { return n }
        if n == 0 { return m }

        var prevPrev = Array(repeating: 0, count: n + 1)
        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(
                    prev[j] + 1,        // deletion
                    curr[j - 1] + 1,    // insertion
                    prev[j - 1] + cost  // substitution
                )
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    best = min(best, prevPrev[j - 2] + 1) // adjacent transposition
                }
                curr[j] = best
                if best < rowMin { rowMin = best }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prevPrev, &prev)
            swap(&prev, &curr)
        }
        return prev[n]
    }
}
