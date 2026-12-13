import Foundation

/// Errors thrown while evaluating or applying self-destruct policies.
public enum SelfDestructError: Error, Equatable, LocalizedError, Sendable {
    /// The credential does not have a burn-after-read view limit configured.
    case noBurnPolicy(UUID)

    public var errorDescription: String? {
        switch self {
        case .noBurnPolicy:
            return "This login does not have a burn-after-read policy."
        }
    }
}

/// Optional expiration and burn-after-read policy stored inside a credential's
/// encrypted `customFields` array without changing the vault wire format.
public struct SelfDestructPolicy: Codable, Equatable, Hashable, Sendable {
    public static let fieldName = "VaultKeep Self-Destruct"
    public static let currentVersion = 1
    public static let maxRevealLimit = 10
    public static let expiringSoonWindow: TimeInterval = 24 * 60 * 60

    public var version: Int
    /// Unix timestamp in whole seconds when the credential expires.
    public var expiresAtSeconds: Int64?
    /// Remaining secret reveals/copies allowed (`1...maxRevealLimit`) before irreversible wipe.
    public var remainingReveals: Int?
    /// When `true`, expired credentials are deleted automatically in the foreground.
    public var autoPurgeOnExpiry: Bool

    public init(
        version: Int = SelfDestructPolicy.currentVersion,
        expiresAtSeconds: Int64? = nil,
        remainingReveals: Int? = nil,
        autoPurgeOnExpiry: Bool = true
    ) {
        self.version = version
        self.expiresAtSeconds = expiresAtSeconds
        self.remainingReveals = remainingReveals
        self.autoPurgeOnExpiry = autoPurgeOnExpiry
    }

    public var expiresAt: Date? {
        expiresAtSeconds.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    public var isEmpty: Bool {
        expiresAtSeconds == nil && remainingReveals == nil
    }

    public var isBurnAfterRead: Bool {
        remainingReveals != nil
    }

    public var isValid: Bool {
        guard version == Self.currentVersion, !isEmpty else { return false }
        if let expiresAtSeconds, expiresAtSeconds <= 0 { return false }
        if let remainingReveals, !(1...Self.maxRevealLimit).contains(remainingReveals) { return false }
        return true
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAtSeconds else { return false }
        return now.timeIntervalSince1970 >= TimeInterval(expiresAtSeconds)
    }

    public func timeRemaining(at now: Date = Date()) -> TimeInterval? {
        guard let expiresAtSeconds else { return nil }
        return TimeInterval(expiresAtSeconds) - now.timeIntervalSince1970
    }

    public func isExpiringSoon(
        at now: Date = Date(),
        within window: TimeInterval = SelfDestructPolicy.expiringSoonWindow
    ) -> Bool {
        guard let remaining = timeRemaining(at: now) else { return false }
        return remaining > 0 && remaining <= window
    }

    /// Returns `true` when `field` holds VaultKeep's internal self-destruct metadata.
    public static func isPolicyField(_ field: CustomField) -> Bool {
        field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(fieldName) == .orderedSame
    }

    /// Reads and validates the policy stored in `fields`. Returns `nil` for missing,
    /// malformed, unsupported-version, empty, or out-of-range policies.
    public static func read(from fields: [CustomField]) -> SelfDestructPolicy? {
        guard let field = fields.first(where: isPolicyField),
              let data = field.value.data(using: .utf8),
              let policy = try? JSONDecoder().decode(SelfDestructPolicy.self, from: data),
              policy.isValid
        else { return nil }
        return policy
    }

    public static func read(from credential: Credential) -> SelfDestructPolicy? {
        read(from: credential.customFields.value)
    }

    /// Strips all existing internal self-destruct fields (preventing duplicates) and appends
    /// a canonical sorted-key JSON entry if `policy` is non-nil and valid.
    public static func apply(_ policy: SelfDestructPolicy?, to fields: [CustomField]) -> [CustomField] {
        var result = visibleCustomFields(in: fields)
        guard let policy, policy.isValid,
              let data = try? JSONEncoder.canonical.encode(policy),
              let json = String(data: data, encoding: .utf8)
        else { return result }
        result.append(CustomField(name: fieldName, value: json, isSecret: false))
        return result
    }

    /// Filters out VaultKeep's internal self-destruct metadata field for UI display and editing.
    public static func visibleCustomFields(in fields: [CustomField]) -> [CustomField] {
        fields.filter { !isPolicyField($0) }
    }
}

/// Evaluates expiry states, purges expired credentials into wiped tombstones,
/// and consumes burn-after-read views.
public enum SelfDestructEvaluator {
    public struct Evaluation: Equatable, Sendable {
        public var expiredAutoPurgeIDs: [UUID]
        public var expiredManualIDs: [UUID]
        public var expiringSoonIDs: [UUID]
        public var burnAfterReadIDs: [UUID]

        public init(
            expiredAutoPurgeIDs: [UUID] = [],
            expiredManualIDs: [UUID] = [],
            expiringSoonIDs: [UUID] = [],
            burnAfterReadIDs: [UUID] = []
        ) {
            self.expiredAutoPurgeIDs = expiredAutoPurgeIDs
            self.expiredManualIDs = expiredManualIDs
            self.expiringSoonIDs = expiringSoonIDs
            self.burnAfterReadIDs = burnAfterReadIDs
        }

        public var hasExpiredManual: Bool { !expiredManualIDs.isEmpty }
        public var hasExpiredAutoPurge: Bool { !expiredAutoPurgeIDs.isEmpty }
    }

    public enum BurnOutcome: Equatable, Sendable {
        case decremented(remaining: Int)
        case burned
    }

    public static func evaluate(
        _ credentials: [Credential],
        now: Date = Date(),
        soonWindow: TimeInterval = SelfDestructPolicy.expiringSoonWindow
    ) -> Evaluation {
        var expiredAuto: [UUID] = []
        var expiredManual: [UUID] = []
        var expiringSoon: [UUID] = []
        var burnAfterRead: [UUID] = []

        for credential in credentials {
            guard let policy = SelfDestructPolicy.read(from: credential) else { continue }
            if policy.isExpired(at: now) {
                if policy.autoPurgeOnExpiry {
                    expiredAuto.append(credential.id)
                } else {
                    expiredManual.append(credential.id)
                }
            } else if policy.isExpiringSoon(at: now, within: soonWindow) {
                expiringSoon.append(credential.id)
            }
            if policy.remainingReveals != nil {
                burnAfterRead.append(credential.id)
            }
        }

        let byUUID: (UUID, UUID) -> Bool = { $0.uuidString < $1.uuidString }
        return Evaluation(
            expiredAutoPurgeIDs: expiredAuto.sorted(by: byUUID),
            expiredManualIDs: expiredManual.sorted(by: byUUID),
            expiringSoonIDs: expiringSoon.sorted(by: byUUID),
            burnAfterReadIDs: burnAfterRead.sorted(by: byUUID)
        )
    }

    /// Deletes expired credentials via `vault.delete(_:)`, emitting wiped CRDT tombstones.
    /// Returns purged IDs in deterministic UUID string order.
    @discardableResult
    public static func purgeExpired(
        in vault: UnlockedVault,
        now: Date = Date(),
        includeManual: Bool = false
    ) throws -> [UUID] {
        let evaluation = evaluate(vault.credentials, now: now)
        var targetIDs = evaluation.expiredAutoPurgeIDs
        if includeManual {
            targetIDs.append(contentsOf: evaluation.expiredManualIDs)
        }
        targetIDs.sort { $0.uuidString < $1.uuidString }

        for id in targetIDs {
            try vault.delete(id)
        }
        return targetIDs
    }

    /// Consumes one burn-after-read reveal. Decrements `remainingReveals` when `> 1`,
    /// or deletes the credential with a wiped tombstone when `<= 1`.
    public static func consumeReveal(for id: UUID, in vault: UnlockedVault) throws -> BurnOutcome {
        guard let credential = vault[id] else { throw VaultError.unknownRecord(id) }
        guard var policy = SelfDestructPolicy.read(from: credential),
              let remaining = policy.remainingReveals
        else { throw SelfDestructError.noBurnPolicy(id) }

        if remaining <= 1 {
            try vault.delete(id)
            return .burned
        }

        let nextRemaining = remaining - 1
        policy.remainingReveals = nextRemaining
        var draft = CredentialDraft(credential)
        draft.customFields = SelfDestructPolicy.apply(policy, to: draft.customFields)
        try vault.update(id, to: draft)
        return .decremented(remaining: nextRemaining)
    }

    /// Formats a remaining duration compactly for badges and banners.
    public static func compactCountdown(seconds: TimeInterval) -> String {
        if seconds <= 0 { return "Expired" }
        if seconds < 60 { return "< 1m" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86_400))d"
    }
}
