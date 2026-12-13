import Foundation

/// Normalized `(domain, username)` identifier used to suppress stale AutoFill password suggestions
/// without deleting or modifying the underlying vault credential.
public struct UnusedCredentialKey: Codable, Hashable, Sendable {
    public let domain: String
    public let username: String

    /// Normalizes `domain` via `URLMatcher.site` (or lowercased trimmed host) and lowercases/trims `username`.
    /// Returns `nil` when inputs exceed length limits or `domain` does not normalize to a valid host (`1...253` bytes).
    public init?(domain: String, username: String) {
        guard let normalizedDomain = Self.normalizeDomain(domain),
              let normalizedUsername = Self.normalizeUsername(username)
        else { return nil }
        self.domain = normalizedDomain
        self.username = normalizedUsername
    }

    public static func normalizeDomain(_ raw: String) -> String? {
        guard raw.count <= UnusedCredentialRegistry.maxDomainLength else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var host: String
        if let parsed = URLMatcher.site(trimmed)?.host {
            host = parsed
        } else if !trimmed.contains("://"),
                  !trimmed.contains(where: { $0.isWhitespace || $0 == "/" || $0 == ":" }) {
            host = trimmed.lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            if host.hasPrefix("www.") { host.removeFirst(4) }
        } else {
            return nil
        }

        guard !host.isEmpty, host.utf8.count <= UnusedCredentialRegistry.maxHostLength else { return nil }
        return host
    }

    public static func normalizeUsername(_ raw: String) -> String? {
        guard raw.count <= UnusedCredentialRegistry.maxUsernameLength,
              raw.utf8.count <= UnusedCredentialRegistry.maxUsernameLength
        else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Bounded registry of `(domain, username)` pairs that a relying party reported as unused via
/// `reportUnusedPasswordCredential(forDomain:userName:)`.
///
/// Entries suppress QuickType password suggestions only while `suppressedAt >= passwordModifiedAt`;
/// updating a credential's password automatically restores AutoFill suggestions.
public struct UnusedCredentialRegistry: Codable, Equatable, Sendable {
    public static let maxEntries = 500
    public static let maxDomainLength = 2048
    public static let maxHostLength = 253
    public static let maxUsernameLength = 512

    public private(set) var entries: [UnusedCredentialKey: Date]

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    public init(entries: [UnusedCredentialKey: Date] = [:]) {
        self.entries = entries
        trimToCapacity()
    }

    /// Records that `(domain, username)` was reported unused at `date`.
    /// Enforces `maxEntries` by evicting the oldest entries FIFO.
    @discardableResult
    public mutating func recordUnused(domain: String, username: String, at date: Date = Date()) -> Bool {
        guard let key = UnusedCredentialKey(domain: domain, username: username) else { return false }
        if let existing = entries[key], existing > date {
            return true
        }
        entries[key] = date
        trimToCapacity()
        return true
    }

    /// Returns `true` only when `(domain, username)` was reported unused at or after `passwordModifiedAt`.
    public func isSuppressed(domain: String, username: String, passwordModifiedAt: Date) -> Bool {
        guard let key = UnusedCredentialKey(domain: domain, username: username),
              let suppressedAt = entries[key]
        else { return false }
        return suppressedAt >= passwordModifiedAt
    }

    /// Removes suppression entries whose matching live credentials all have passwords updated after `suppressedAt`.
    /// Returns `true` when at least one entry was pruned.
    @discardableResult
    public mutating func pruneAutoRestored(for credentials: [Credential]) -> Bool {
        guard !entries.isEmpty else { return false }

        // Track the oldest live password modification timestamp per normalized (host, username) key so
        // duplicate credentials with an un-updated older password are never prematurely unsuppressed.
        var oldestPasswordDateByKey: [UnusedCredentialKey: Date] = [:]
        for c in credentials where !c.deleted.value && !c.password.value.isEmpty {
            let modifiedAt = c.password.stamp.date
            for url in c.urls.value {
                guard let host = URLMatcher.site(url)?.host,
                      let key = UnusedCredentialKey(domain: host, username: c.username.value),
                      entries[key] != nil
                else { continue }
                if let existing = oldestPasswordDateByKey[key] {
                    if modifiedAt < existing { oldestPasswordDateByKey[key] = modifiedAt }
                } else {
                    oldestPasswordDateByKey[key] = modifiedAt
                }
            }
        }

        var pruned = false
        for (key, oldestPasswordDate) in oldestPasswordDateByKey {
            if let suppressedAt = entries[key], oldestPasswordDate > suppressedAt {
                entries.removeValue(forKey: key)
                pruned = true
            }
        }
        return pruned
    }

    private mutating func trimToCapacity() {
        let overflow = entries.count - Self.maxEntries
        guard overflow > 0 else { return }
        let oldestKeys = entries
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                if lhs.key.domain != rhs.key.domain { return lhs.key.domain < rhs.key.domain }
                return lhs.key.username < rhs.key.username
            }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            entries.removeValue(forKey: key)
        }
    }
}
