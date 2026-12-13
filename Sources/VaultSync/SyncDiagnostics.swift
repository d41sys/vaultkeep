import CryptoKit
import Foundation

/// Live health snapshot of the local peer-to-peer sync transport.
public struct TransportHealth: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case stopped
        case active
        case degraded
    }

    public var isRunning: Bool
    /// Strictly sanitized error code/category if advertising failed to start.
    public var advertisingError: String?
    /// Strictly sanitized error code/category if browsing failed to start.
    public var browsingError: String?
    public var discoveredPeerCount: Int
    public var connectedPeerCount: Int
    public var pendingLinkCount: Int

    public init(
        isRunning: Bool = false,
        advertisingError: String? = nil,
        browsingError: String? = nil,
        discoveredPeerCount: Int = 0,
        connectedPeerCount: Int = 0,
        pendingLinkCount: Int = 0
    ) {
        self.isRunning = isRunning
        self.advertisingError = advertisingError
        self.browsingError = browsingError
        self.discoveredPeerCount = discoveredPeerCount
        self.connectedPeerCount = connectedPeerCount
        self.pendingLinkCount = pendingLinkCount
    }

    public var status: Status {
        guard isRunning else { return .stopped }
        if advertisingError != nil || browsingError != nil {
            return .degraded
        }
        return .active
    }

    /// Actionable guidance when discovery or advertising fails (for example, denied Local Network permission).
    public var localNetworkGuidance: String? {
        guard status == .degraded else { return nil }
        return "Check that Local Network access is enabled for VaultKeep in System Settings and that Wi-Fi or Bluetooth is turned on."
    }
}

/// Per-peer exponential reconnect backoff (`2s -> 4s -> 8s -> 16s -> 32s -> 60s` cap) with permanent-error filtering.
public struct SyncReconnectBackoff: Equatable, Sendable {
    public static let defaultBaseDelay: TimeInterval = 2
    public static let defaultMaxDelay: TimeInterval = 60
    public static let defaultMultiplier: Double = 2

    public struct PeerState: Equatable, Sendable {
        public var consecutiveFailures: Int
        public var lastFailureAt: Date
        public var nextRetryAt: Date

        public init(consecutiveFailures: Int, lastFailureAt: Date, nextRetryAt: Date) {
            self.consecutiveFailures = consecutiveFailures
            self.lastFailureAt = lastFailureAt
            self.nextRetryAt = nextRetryAt
        }
    }

    public let baseDelay: TimeInterval
    public let maxDelay: TimeInterval
    public let multiplier: Double
    private var states: [UUID: PeerState] = [:]

    public init(
        baseDelay: TimeInterval = defaultBaseDelay,
        maxDelay: TimeInterval = defaultMaxDelay,
        multiplier: Double = defaultMultiplier
    ) {
        self.baseDelay = max(0.1, baseDelay)
        self.maxDelay = max(self.baseDelay, maxDelay)
        self.multiplier = max(1, multiplier)
    }

    /// Computes the capped backoff delay for a 1-based failure count without floating-point overflow.
    public func delay(forFailureCount failures: Int) -> TimeInterval {
        guard failures > 1 else { return min(baseDelay, maxDelay) }
        var current = baseDelay
        for _ in 1..<failures {
            let next = current * multiplier
            if !next.isFinite || next >= maxDelay {
                return maxDelay
            }
            current = next
        }
        return min(current, maxDelay)
    }

    /// Current backoff delay for `peerID` (returns `baseDelay` before any failure has been recorded).
    public func nextDelay(for peerID: UUID) -> TimeInterval {
        let count = states[peerID]?.consecutiveFailures ?? 0
        return delay(forFailureCount: max(1, count))
    }

    public func failureCount(for peerID: UUID) -> Int {
        states[peerID]?.consecutiveFailures ?? 0
    }

    public func nextRetryDate(for peerID: UUID) -> Date? {
        states[peerID]?.nextRetryAt
    }

    public func state(for peerID: UUID) -> PeerState? {
        states[peerID]
    }

    /// Records a retryable failure for `peerID` and returns the scheduled backoff delay in seconds.
    @discardableResult
    public mutating func recordFailure(for peerID: UUID, at now: Date = Date()) -> TimeInterval {
        let failures = (states[peerID]?.consecutiveFailures ?? 0) + 1
        let computedDelay = delay(forFailureCount: failures)
        states[peerID] = PeerState(
            consecutiveFailures: failures,
            lastFailureAt: now,
            nextRetryAt: now.addingTimeInterval(computedDelay)
        )
        return computedDelay
    }

    public mutating func reset(for peerID: UUID) {
        states[peerID] = nil
    }

    public mutating func resetAll() {
        states.removeAll()
    }

    /// Returns `false` for permanent authentication, pairing, protocol-version, or vault-identity mismatches
    /// as well as intentional task cancellations; returns `true` for transient transport/session drops.
    public static func isRetryable(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        guard let syncError = error as? SyncError else { return true }
        switch syncError {
        case .authenticationFailed,
             .unsupportedVersion,
             .inviteExpired,
             .invalidInvite,
             .unknownDevice,
             .unexpectedDevice,
             .vaultMismatch:
            return false
        case .rejectedByPeer(let reason):
            switch reason {
            case .authenticationFailed,
                 .unknownDevice,
                 .unexpectedDevice,
                 .inviteExpired,
                 .vaultMismatch:
                return false
            case .protocolViolation:
                return true
            }
        case .channelClosed,
             .outOfOrderFrame,
             .frameTooLarge,
             .malformedMessage:
            return true
        }
    }
}

/// A strictly redacted diagnostic event. Never holds credential fields, secrets, device names, or network addresses.
public struct SyncEvent: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case transportStarted
        case transportStopped
        case transportError
        case peerConnected
        case peerDisconnected
        case syncSucceeded
        case syncFailed
        case retryScheduled
        case conflictArchived
        case manualSyncRequested
    }

    public let id: UUID
    public let timestamp: Date
    public let kind: Kind
    /// First 8 uppercase hex characters of the peer's random device UUID, never its display name or IP address.
    public let peerTag: String?
    /// Redacted summary containing only static categories, counts, or sanitized error domain/code pairs.
    public let detail: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: Kind,
        peerID: UUID? = nil,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.peerTag = peerID.map { String($0.uuidString.prefix(8)) }
        self.detail = detail
    }
}

/// Bounded newest-first ring buffer of redacted sync events.
public struct SyncEventLog: Equatable, Sendable {
    public static let defaultCapacity = 50

    public let capacity: Int
    public private(set) var events: [SyncEvent] = []

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public mutating func append(_ event: SyncEvent) {
        events.insert(event, at: 0)
        if events.count > capacity {
            events.removeLast(events.count - capacity)
        }
    }

    public mutating func record(
        kind: SyncEvent.Kind,
        peerID: UUID? = nil,
        detail: String,
        at timestamp: Date = Date()
    ) {
        append(SyncEvent(timestamp: timestamp, kind: kind, peerID: peerID, detail: detail))
    }

    public mutating func clear() {
        events.removeAll()
    }

    /// Converts an error to a strictly redacted category or `domain (code)` pair.
    /// Never reads `error.localizedDescription` or `NSError.userInfo`.
    public static func sanitizeError(_ error: any Error) -> String {
        if error is CancellationError {
            return "Operation cancelled"
        }
        if let syncError = error as? SyncError {
            switch syncError {
            case .authenticationFailed:
                return "Authentication failed"
            case .outOfOrderFrame:
                return "Out-of-order sync frame"
            case .frameTooLarge:
                return "Sync frame too large"
            case .malformedMessage:
                return "Malformed sync message"
            case .unsupportedVersion(let version):
                return "Unsupported protocol version (\(version))"
            case .inviteExpired:
                return "Pairing code expired"
            case .invalidInvite:
                return "Invalid pairing code"
            case .unknownDevice:
                return "Unknown peer device"
            case .unexpectedDevice:
                return "Unexpected peer device"
            case .vaultMismatch:
                return "Different vault on peer"
            case .rejectedByPeer(let reason):
                switch reason {
                case .authenticationFailed:
                    return "Peer rejected authentication"
                case .unknownDevice:
                    return "Peer does not recognize this device"
                case .unexpectedDevice:
                    return "Peer reported unexpected device"
                case .inviteExpired:
                    return "Peer reported expired pairing code"
                case .vaultMismatch:
                    return "Peer holds a different vault"
                case .protocolViolation:
                    return "Peer reported protocol error"
                }
            case .channelClosed:
                return "Peer connection closed"
            }
        }
        let nsError = error as NSError
        let domain = nsError.domain.isEmpty ? "Error" : nsError.domain
        return "\(domain) (\(nsError.code))"
    }
}

/// Non-secret summary of a concurrent password edit whose losing revision was preserved in password history.
public struct SyncConflictSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let peerID: UUID
    public let credentialID: UUID
    public let addedHistoryEntries: Int
    public let totalHistoryEntries: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        peerID: UUID,
        credentialID: UUID,
        addedHistoryEntries: Int,
        totalHistoryEntries: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.peerID = peerID
        self.credentialID = credentialID
        self.addedHistoryEntries = addedHistoryEntries
        self.totalHistoryEntries = totalHistoryEntries
    }
}

/// Detects archived password-history additions across a sync merge using only record IDs and entry counts.
public enum SyncDiffInspector {
    public static func detectPasswordConflicts(
        peerID: UUID,
        changedIDs: Set<UUID>,
        beforeHistoryCounts: [UUID: Int],
        afterHistoryCounts: [UUID: Int],
        at timestamp: Date = Date()
    ) -> [SyncConflictSnapshot] {
        var conflicts: [SyncConflictSnapshot] = []
        for id in changedIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            let before = beforeHistoryCounts[id] ?? 0
            let after = afterHistoryCounts[id] ?? 0
            let added = after - before
            guard added > 0 else { continue }
            conflicts.append(
                SyncConflictSnapshot(
                    timestamp: timestamp,
                    peerID: peerID,
                    credentialID: id,
                    addedHistoryEntries: added,
                    totalHistoryEntries: after
                )
            )
        }
        return conflicts
    }
}

/// Symmetric short verification code derived from a pair's shared pairing key and both device identifiers.
public enum PairingFingerprint {
    private static let domainPrefix = Data("vaultkeep.pairing-sas.v1|".utf8)
    private static let separator = Data("|".utf8)
    private static let hexDigits: [Character] = Array("0123456789ABCDEF")

    /// Computes an uppercase `"XXXX-XXXX-XXXX"` verification code guaranteed to match on both paired devices.
    public static func shortCode(pairingKey: Data, localDeviceID: UUID, peerDeviceID: UUID) -> String {
        let local = localDeviceID.uuidString
        let peer = peerDeviceID.uuidString
        let first = min(local, peer)
        let second = max(local, peer)

        var hasher = SHA256()
        hasher.update(data: domainPrefix)
        hasher.update(data: Data(first.utf8))
        hasher.update(data: separator)
        hasher.update(data: Data(second.utf8))
        hasher.update(data: separator)
        hasher.update(data: pairingKey)
        let digest = Array(hasher.finalize())

        let hexBytes = digest.prefix(6).map { byte in
            let hi = hexDigits[Int(byte >> 4)]
            let lo = hexDigits[Int(byte & 0x0F)]
            return String([hi, lo])
        }
        return "\(hexBytes[0])\(hexBytes[1])-\(hexBytes[2])\(hexBytes[3])-\(hexBytes[4])\(hexBytes[5])"
    }
}
