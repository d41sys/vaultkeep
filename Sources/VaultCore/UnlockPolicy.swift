import Foundation

/// Number of consecutive wrong master-password attempts before the local vault copy is erased.
/// Erasing only removes local data on this device and never propagates deletions to paired devices.
public enum WipeThreshold: Int, Codable, CaseIterable, Sendable, Identifiable {
    case off = 0
    case five = 5
    case ten = 10
    case twenty = 20

    public var id: Int { rawValue }
}

/// Failed master-password unlock state persisted alongside `WipeThreshold` in the Keychain.
public struct UnlockAttemptState: Codable, Equatable, Sendable {
    public var failedAttempts: Int
    public var lockedUntil: Date?

    public static let initial = UnlockAttemptState()

    public init(failedAttempts: Int = 0, lockedUntil: Date? = nil) {
        self.failedAttempts = failedAttempts
        self.lockedUntil = lockedUntil
    }
}

/// Tamper-resistant unlock-guard configuration and attempt counter stored together as a single Keychain item.
public struct UnlockGuardRecord: Codable, Equatable, Sendable {
    public var state: UnlockAttemptState
    public var wipeThreshold: WipeThreshold

    public init(state: UnlockAttemptState = .initial, wipeThreshold: WipeThreshold = .off) {
        self.state = state
        self.wipeThreshold = wipeThreshold
    }
}

/// Pure progressive-cooldown and local-wipe policy for master-password unlock attempts.
public enum UnlockPolicy {
    /// Upper bound on any unlock cooldown, also used to clamp against backward system-clock shifts.
    public static let maxCooldown: TimeInterval = 300

    /// Progressive cooldown in seconds after `attempts` consecutive failed master-password attempts.
    public static func cooldown(forFailedAttempts attempts: Int) -> TimeInterval {
        switch attempts {
        case ...2: 0
        case 3: 2
        case 4: 5
        case 5: 15
        case 6: 30
        case 7: 60
        case 8: 120
        default: maxCooldown
        }
    }

    /// Remaining cooldown seconds at `now`, strictly clamped to `0...maxCooldown` so a backward
    /// clock adjustment can never permanently lock out the user.
    public static func remainingCooldown(for state: UnlockAttemptState, now: Date = Date()) -> TimeInterval {
        guard let lockedUntil = state.lockedUntil else { return 0 }
        let remaining = lockedUntil.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return 0 }
        return min(remaining, maxCooldown)
    }

    /// Advances the failure counter, computes the next cooldown deadline, and reports whether
    /// `threshold` has been reached.
    public static func recordFailure(
        state: UnlockAttemptState,
        threshold: WipeThreshold,
        now: Date = Date()
    ) -> (nextState: UnlockAttemptState, shouldWipe: Bool) {
        let clampedPrior = max(0, state.failedAttempts)
        let nextAttempts = clampedPrior < Int.max ? clampedPrior + 1 : Int.max
        let delay = cooldown(forFailedAttempts: nextAttempts)
        let lockedUntil = delay > 0 ? now.addingTimeInterval(delay) : nil
        let nextState = UnlockAttemptState(failedAttempts: nextAttempts, lockedUntil: lockedUntil)
        let shouldWipe = threshold != .off && nextAttempts >= threshold.rawValue
        return (nextState, shouldWipe)
    }

    /// Resets failed attempts and cooldown after any successful password or biometric unlock,
    /// preserving the configured `wipeThreshold`.
    public static func recordSuccess(record: UnlockGuardRecord) -> UnlockGuardRecord {
        UnlockGuardRecord(state: .initial, wipeThreshold: record.wipeThreshold)
    }

    /// Remaining failed attempts before local vault erase, or `nil` when wipe-on-failure is `.off`.
    public static func remainingAttemptsBeforeWipe(
        state: UnlockAttemptState,
        threshold: WipeThreshold
    ) -> Int? {
        guard threshold != .off else { return nil }
        return max(0, threshold.rawValue - max(0, state.failedAttempts))
    }
}
