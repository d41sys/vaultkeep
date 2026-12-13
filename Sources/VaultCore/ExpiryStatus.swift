import Foundation

/// Classification of an item's optional expiration date relative to a reference timestamp.
public enum ExpiryStatus: Equatable, Hashable, Sendable {
    public static let defaultWarningDays = 30
    private static let secondsPerDay: TimeInterval = 86_400

    case expired(daysAgo: Int)
    case expiringSoon(daysRemaining: Int)
    case valid(daysRemaining: Int)

    /// Evaluates `expiresAt` relative to `now` using a `warningDays` threshold (default 30 days).
    public static func evaluate(
        _ expiresAt: Date,
        now: Date = Date(),
        warningDays: Int = defaultWarningDays
    ) -> ExpiryStatus {
        let delta = expiresAt.timeIntervalSince(now)
        if delta <= 0 {
            let daysAgo = Int(floor((-delta) / secondsPerDay))
            return .expired(daysAgo: max(0, daysAgo))
        }
        let daysRemaining = max(1, Int(ceil(delta / secondsPerDay)))
        if daysRemaining <= max(0, warningDays) {
            return .expiringSoon(daysRemaining: daysRemaining)
        }
        return .valid(daysRemaining: daysRemaining)
    }

    public var needsAttention: Bool {
        switch self {
        case .expired, .expiringSoon: true
        case .valid: false
        }
    }
}

extension Credential {
    /// Returns the expiry status for a live credential with an expiration date, or `nil` if deleted or non-expiring.
    public func expiryStatus(
        now: Date = Date(),
        warningDays: Int = ExpiryStatus.defaultWarningDays
    ) -> ExpiryStatus? {
        guard !deleted.value, let expiresAt = expiresAt.value else { return nil }
        return ExpiryStatus.evaluate(expiresAt, now: now, warningDays: warningDays)
    }
}

/// Summary of expired and expiring-soon live items across a vault.
public struct ExpirySummary: Equatable, Hashable, Sendable {
    public var expiredCount: Int
    public var expiringSoonCount: Int
    public var expiredIDs: [UUID]
    public var expiringSoonIDs: [UUID]

    public var totalAttentionCount: Int { expiredCount + expiringSoonCount }
    public var hasAttentionItems: Bool { totalAttentionCount > 0 }

    public init(
        credentials: [Credential],
        now: Date = Date(),
        warningDays: Int = ExpiryStatus.defaultWarningDays
    ) {
        var expired: [UUID] = []
        var soon: [UUID] = []
        for credential in credentials where !credential.deleted.value {
            guard let expiresAt = credential.expiresAt.value else { continue }
            switch ExpiryStatus.evaluate(expiresAt, now: now, warningDays: warningDays) {
            case .expired:
                expired.append(credential.id)
            case .expiringSoon:
                soon.append(credential.id)
            case .valid:
                break
            }
        }
        self.expiredIDs = expired
        self.expiringSoonIDs = soon
        self.expiredCount = expired.count
        self.expiringSoonCount = soon.count
    }

    public static func summarize(
        _ credentials: [Credential],
        now: Date = Date(),
        warningDays: Int = ExpiryStatus.defaultWarningDays
    ) -> ExpirySummary {
        ExpirySummary(credentials: credentials, now: now, warningDays: warningDays)
    }
}
