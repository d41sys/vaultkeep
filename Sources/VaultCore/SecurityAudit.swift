import CryptoKit
import Foundation

/// Deterministic on-device password strength estimator combining effective character-class entropy
/// with penalties for short, repetitive, sequential, keyboard-walk, and common weak patterns.
public struct PasswordStrength: Equatable, Sendable {
    public enum Level: Int, Comparable, Sendable {
        case weak = 0
        case fair = 1
        case good = 2
        case strong = 3

        public static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Cap inspected prefix length so multi-kilobyte inputs remain O(1) bounded.
    private static let maxInspectedCharacters = 512

    private static let keyboardRows: [String] = [
        "qwertyuiop",
        "asdfghjkl",
        "zxcvbnm",
    ]

    private static let commonWeakCores: Set<String> = [
        "password", "passw0rd", "qwerty", "letmein", "welcome", "admin",
        "iloveyou", "monkey", "dragon", "football", "baseball", "shadow",
        "master", "sunshine", "princess", "trustno1", "abc123", "pass1234",
        "qwerty123", "changeme", "default", "login", "secret",
    ]

    public let bits: Double
    public let level: Level

    public var label: String {
        switch level {
        case .weak: "Weak"
        case .fair: "Fair"
        case .good: "Good"
        case .strong: "Strong"
        }
    }

    public init(_ password: String) {
        guard !password.isEmpty else {
            self.bits = 0
            self.level = .weak
            return
        }

        let sample = Array(password.prefix(Self.maxInspectedCharacters))
        let count = sample.count

        var hasLower = false
        var hasUpper = false
        var hasDigit = false
        var hasSymbol = false
        var hasNonASCII = false

        for ch in sample {
            for scalar in ch.unicodeScalars {
                let v = scalar.value
                if v >= 97 && v <= 122 {
                    hasLower = true
                } else if v >= 65 && v <= 90 {
                    hasUpper = true
                } else if v >= 48 && v <= 57 {
                    hasDigit = true
                } else if scalar.isASCII {
                    hasSymbol = true
                } else {
                    hasNonASCII = true
                }
            }
        }

        var pool = 0
        var classCount = 0
        if hasLower { pool += 26; classCount += 1 }
        if hasUpper { pool += 26; classCount += 1 }
        if hasDigit { pool += 10; classCount += 1 }
        if hasSymbol { pool += 33; classCount += 1 }
        if hasNonASCII { pool += 100; classCount += 1 }

        let distinctCount = Set(sample).count
        var effectiveLength = Double(min(count, distinctCount * 3))

        // Penalize short periodic repetitions such as "abababab" or "aB1!aB1!aB1!".
        if count >= 6 {
            for period in 1...4 where count >= period * 2 {
                if Self.isPeriodic(sample, period: period) {
                    effectiveLength = min(effectiveLength, Double(period))
                    break
                }
            }
        }

        let redundant = Self.repeatRunRedundancy(sample)
            + Self.sequentialRunRedundancy(sample)
            + Self.keyboardWalkRedundancy(sample)
        effectiveLength = max(1.0, effectiveLength - Double(redundant))

        var computedBits = pool == 0 ? 0.0 : effectiveLength * log2(Double(pool))

        // Penalize exact or lightly-decorated notorious weak passwords (bounded length so long passphrases aren't harmed).
        if count <= 14 && Self.matchesCommonWeakPattern(sample) {
            computedBits = min(computedBits, 28.0)
        }

        // Passwords shorter than 8 characters are always weak.
        if count < 8 {
            computedBits = min(computedBits, 35.0)
        }

        // Single-class passwords under 12 characters cannot reach Good/Strong.
        if classCount == 1 && count < 12 {
            computedBits = min(computedBits * 0.80, 55.0)
        }

        let finalBits = computedBits.isFinite ? max(0.0, computedBits) : 0.0
        self.bits = finalBits
        switch finalBits {
        case ..<40: self.level = .weak
        case ..<60: self.level = .fair
        case ..<80: self.level = .good
        default: self.level = .strong
        }
    }

    private static func isPeriodic(_ chars: [Character], period: Int) -> Bool {
        for index in period..<chars.count {
            if chars[index] != chars[index % period] {
                return false
            }
        }
        return true
    }

    /// Counts redundant characters in consecutive identical runs of length >= 3 (e.g., "aaaa").
    private static func repeatRunRedundancy(_ chars: [Character]) -> Int {
        guard chars.count >= 3 else { return 0 }
        var redundant = 0
        var runLength = 1
        for i in 1..<chars.count {
            if chars[i] == chars[i - 1] {
                runLength += 1
            } else {
                if runLength >= 3 { redundant += runLength - 1 }
                runLength = 1
            }
        }
        if runLength >= 3 { redundant += runLength - 1 }
        return redundant
    }

    /// Counts redundant characters in monotonic ASCII letter/digit sequences of length >= 3 (e.g., "123456", "abcdef").
    private static func sequentialRunRedundancy(_ chars: [Character]) -> Int {
        guard chars.count >= 3 else { return 0 }
        let codes: [Int?] = chars.map { ch in
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else { return nil }
            let v = Int(scalar.value)
            if v >= 65 && v <= 90 { return v + 32 } // fold ASCII uppercase to lowercase
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) { return v }
            return nil
        }

        var redundant = 0
        var runLength = 1
        var currentStep = 0

        for i in 1..<codes.count {
            if let prev = codes[i - 1], let curr = codes[i] {
                let diff = curr - prev
                let sameClass = (prev >= 97 && curr >= 97) || (prev <= 57 && curr <= 57)
                if sameClass && (diff == 1 || diff == -1) {
                    if runLength == 1 || diff == currentStep {
                        runLength += 1
                        currentStep = diff
                    } else {
                        if runLength >= 3 { redundant += runLength - 2 }
                        runLength = 2
                        currentStep = diff
                    }
                    continue
                }
            }
            if runLength >= 3 { redundant += runLength - 2 }
            runLength = 1
            currentStep = 0
        }
        if runLength >= 3 { redundant += runLength - 2 }
        return redundant
    }

    /// Counts redundant characters in contiguous QWERTY keyboard row walks of length >= 4 (e.g., "qwerty").
    private static func keyboardWalkRedundancy(_ chars: [Character]) -> Int {
        guard chars.count >= 4 else { return 0 }
        let positions: [(row: Int, col: Int)?] = chars.map { ch in
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first, scalar.isASCII else { return nil }
            let lower = Character(String(ch).lowercased())
            for (rowIndex, row) in keyboardRows.enumerated() {
                if let idx = row.firstIndex(of: lower) {
                    return (rowIndex, row.distance(from: row.startIndex, to: idx))
                }
            }
            return nil
        }

        var redundant = 0
        var runLength = 1
        var currentStep = 0

        for i in 1..<positions.count {
            if let prev = positions[i - 1], let curr = positions[i], prev.row == curr.row {
                let diff = curr.col - prev.col
                if diff == 1 || diff == -1 {
                    if runLength == 1 || diff == currentStep {
                        runLength += 1
                        currentStep = diff
                    } else {
                        if runLength >= 4 { redundant += runLength - 2 }
                        runLength = 2
                        currentStep = diff
                    }
                    continue
                }
            }
            if runLength >= 4 { redundant += runLength - 2 }
            runLength = 1
            currentStep = 0
        }
        if runLength >= 4 { redundant += runLength - 2 }
        return redundant
    }

    private static func matchesCommonWeakPattern(_ chars: [Character]) -> Bool {
        let lower = String(chars).lowercased()
        if commonWeakCores.contains(lower) { return true }
        let lettersOnly = String(lower.unicodeScalars.filter { $0.value >= 97 && $0.value <= 122 })
        if lettersOnly.count >= 5 && commonWeakCores.contains(lettersOnly) {
            return true
        }
        return false
    }
}

/// Pure, offline, deterministic security health analysis for a vault's live credentials.
/// Never retains plaintext passwords in any stored property or identifier.
public struct VaultSecurityAudit: Equatable, Sendable {
    public struct ReusedGroup: Identifiable, Equatable, Sendable {
        /// Stable identifier derived solely from sorted `credentialIDs` (never from any secret).
        public let id: String
        /// Affected credential IDs sorted deterministically by `uuidString`.
        public let credentialIDs: [UUID]

        public init(credentialIDs: [UUID]) {
            let sorted = credentialIDs.sorted { $0.uuidString < $1.uuidString }
            self.credentialIDs = sorted
            let payload = sorted.map(\.uuidString).joined(separator: ",")
            let digest = SHA256.hash(data: Data(payload.utf8))
            self.id = digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    // High-priority findings
    public let weakCredentialIDs: [UUID]
    public let reusedGroups: [ReusedGroup]
    public let insecureHTTPCredentialIDs: [UUID]

    // Advisory findings
    public let staleCredentialIDs: [UUID]
    public let missingTOTPCredentialIDs: [UUID]

    // Summary metrics
    public let totalCredentials: Int
    public let highPriorityIssueCount: Int
    public let score: Int

    /// Distinct live credentials affected by password reuse, sorted deterministically.
    public var reusedCredentialIDs: [UUID] {
        Array(Set(reusedGroups.flatMap(\.credentialIDs)))
            .sorted { $0.uuidString < $1.uuidString }
    }

    /// Count of distinct live credentials having at least one advisory finding.
    public var advisoryIssueCount: Int {
        Set(staleCredentialIDs).union(missingTOTPCredentialIDs).count
    }

    /// Evaluates live credentials for weak, reused, insecure HTTP, stale, and missing-2FA findings.
    /// Deleted/tombstoned records are ignored.
    public static func analyze(
        _ credentials: [Credential],
        now: Date = Date(),
        staleAfterDays: Int = 365
    ) -> VaultSecurityAudit {
        let live = credentials.filter { !$0.deleted.value }
        let totalCredentials = live.count

        guard totalCredentials > 0 else {
            return VaultSecurityAudit(
                weakCredentialIDs: [],
                reusedGroups: [],
                insecureHTTPCredentialIDs: [],
                staleCredentialIDs: [],
                missingTOTPCredentialIDs: [],
                totalCredentials: 0,
                highPriorityIssueCount: 0,
                score: 100
            )
        }

        let staleCutoff = now.addingTimeInterval(-TimeInterval(max(0, staleAfterDays)) * 86_400)

        var weakSet = Set<UUID>()
        var passwordBuckets: [String: [UUID]] = [:]
        var insecureHTTPSet = Set<UUID>()
        var staleSet = Set<UUID>()
        var missingTOTPSet = Set<UUID>()

        for credential in live {
            let password = credential.password.value
            let hasPassword = !password.isEmpty

            if hasPassword {
                let strength = PasswordStrength(password)
                if strength.level == .weak || password.count < 10 {
                    weakSet.insert(credential.id)
                }

                passwordBuckets[password, default: []].append(credential.id)

                if credential.password.stamp.date < staleCutoff {
                    staleSet.insert(credential.id)
                }
            }

            if !Self.insecureHTTPHosts(for: credential).isEmpty {
                insecureHTTPSet.insert(credential.id)
            }

            if hasPassword {
                let hasWebURL = credential.urls.value.contains { URLMatcher.site($0) != nil }
                let hasTOTP = !credential.totpSecret.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasWebURL && !hasTOTP {
                    missingTOTPSet.insert(credential.id)
                }
            }
        }

        let reusedGroups: [ReusedGroup] = passwordBuckets.values
            .filter { $0.count >= 2 }
            .map(ReusedGroup.init(credentialIDs:))
            .sorted { lhs, rhs in
                if lhs.credentialIDs.count != rhs.credentialIDs.count {
                    return lhs.credentialIDs.count > rhs.credentialIDs.count
                }
                return lhs.id < rhs.id
            }

        let reusedSet = Set(reusedGroups.flatMap(\.credentialIDs))
        let highPrioritySet = weakSet.union(reusedSet).union(insecureHTTPSet)

        // Per-credential normalized health score in [0.0, 1.0].
        // Deductions sum to 1.00 (0.90 high-priority, 0.10 advisory) so fixing any issue strictly
        // increases raw health and never flatlines vaults with many findings.
        var totalHealth = 0.0
        for credential in live {
            var health = 1.0
            if weakSet.contains(credential.id) { health -= 0.40 }
            if reusedSet.contains(credential.id) { health -= 0.32 }
            if insecureHTTPSet.contains(credential.id) { health -= 0.18 }
            if staleSet.contains(credential.id) { health -= 0.05 }
            if missingTOTPSet.contains(credential.id) { health -= 0.05 }
            totalHealth += max(0.0, min(1.0, health))
        }

        let meanHealth = totalHealth / Double(totalCredentials)
        var score = max(0, min(100, Int((meanHealth * 100.0).rounded())))
        if !highPrioritySet.isEmpty && score == 100 {
            score = 99
        }

        return VaultSecurityAudit(
            weakCredentialIDs: weakSet.sorted { $0.uuidString < $1.uuidString },
            reusedGroups: reusedGroups,
            insecureHTTPCredentialIDs: insecureHTTPSet.sorted { $0.uuidString < $1.uuidString },
            staleCredentialIDs: staleSet.sorted { $0.uuidString < $1.uuidString },
            missingTOTPCredentialIDs: missingTOTPSet.sorted { $0.uuidString < $1.uuidString },
            totalCredentials: totalCredentials,
            highPriorityIssueCount: highPrioritySet.count,
            score: score
        )
    }

    /// Returns sorted distinct non-loopback hosts for which `credential` stores an `http://` URL
    /// without a corresponding `https://` URL for the same host.
    public static func insecureHTTPHosts(for credential: Credential) -> [String] {
        let sites = credential.urls.value.compactMap(URLMatcher.site)
        let secureHosts = Set(sites.filter(\.isSecure).map(\.host))
        var insecureHosts = Set<String>()
        for site in sites where !site.isSecure {
            guard !isExcludedLocalHost(site.host) else { continue }
            if !secureHosts.contains(site.host) {
                insecureHosts.insert(site.host)
            }
        }
        return insecureHosts.sorted()
    }

    /// Excludes loopback and `.local` hosts so local development servers do not trigger false HTTP warnings.
    private static func isExcludedLocalHost(_ host: String) -> Bool {
        var normalized = host.lowercased()
        while normalized.hasSuffix(".") { normalized.removeLast() }
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized.removeFirst()
            normalized.removeLast()
        }
        return normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized == "127.0.0.1"
            || normalized == "::1"
            || normalized.hasSuffix(".local")
    }
}
