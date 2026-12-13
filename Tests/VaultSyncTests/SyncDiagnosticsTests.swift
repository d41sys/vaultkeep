import Foundation
import Testing
@testable import VaultCore
@testable import VaultSync
#if canImport(MultipeerConnectivity)
import MultipeerConnectivity
#endif

@Suite("Sync Diagnostics & Reliability")
struct SyncDiagnosticsTests {

    // MARK: - TransportHealth

    @Test("TransportHealth status transitions and local network guidance")
    func transportHealthStates() {
        let stopped = TransportHealth()
        #expect(stopped.status == .stopped)
        #expect(stopped.localNetworkGuidance == nil)

        let stoppedWithErrors = TransportHealth(
            isRunning: false,
            advertisingError: "NSNetServicesErrorDomain (-72008)",
            browsingError: "NSNetServicesErrorDomain (-72008)"
        )
        #expect(stoppedWithErrors.status == .stopped)
        #expect(stoppedWithErrors.localNetworkGuidance == nil)

        let active = TransportHealth(
            isRunning: true,
            discoveredPeerCount: 2,
            connectedPeerCount: 1,
            pendingLinkCount: 0
        )
        #expect(active.status == .active)
        #expect(active.localNetworkGuidance == nil)

        let degradedAdvertising = TransportHealth(
            isRunning: true,
            advertisingError: "NSNetServicesErrorDomain (-72008)"
        )
        #expect(degradedAdvertising.status == .degraded)
        #expect(degradedAdvertising.localNetworkGuidance != nil)

        let degradedBrowsing = TransportHealth(
            isRunning: true,
            browsingError: "NSNetServicesErrorDomain (-72008)"
        )
        #expect(degradedBrowsing.status == .degraded)
        #expect(degradedBrowsing.localNetworkGuidance != nil)
    }

    // MARK: - SyncReconnectBackoff

    @Test("Exponential backoff follows 2 -> 4 -> 8 -> 16 -> 32 -> 60s cap per peer")
    func reconnectBackoffScheduleAndIsolation() {
        var backoff = SyncReconnectBackoff()
        let peerA = UUID()
        let peerB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        #expect(backoff.nextDelay(for: peerA) == 2)
        #expect(backoff.failureCount(for: peerA) == 0)
        #expect(backoff.nextRetryDate(for: peerA) == nil)

        let expected: [TimeInterval] = [2, 4, 8, 16, 32, 60, 60, 60]
        for (index, want) in expected.enumerated() {
            let now = t0.addingTimeInterval(Double(index * 10))
            let actual = backoff.recordFailure(for: peerA, at: now)
            #expect(actual == want)
            #expect(backoff.nextDelay(for: peerA) == want)
            #expect(backoff.failureCount(for: peerA) == index + 1)
            #expect(backoff.nextRetryDate(for: peerA) == now.addingTimeInterval(want))
        }

        // Huge failure count must saturate cleanly at maxDelay without overflow.
        #expect(backoff.delay(forFailureCount: 10_000) == 60)

        // Independent per-peer tracking.
        #expect(backoff.recordFailure(for: peerB, at: t0) == 2)
        #expect(backoff.failureCount(for: peerB) == 1)

        backoff.reset(for: peerA)
        #expect(backoff.failureCount(for: peerA) == 0)
        #expect(backoff.nextRetryDate(for: peerA) == nil)
        #expect(backoff.failureCount(for: peerB) == 1)
        #expect(backoff.recordFailure(for: peerB, at: t0) == 4)

        backoff.resetAll()
        #expect(backoff.failureCount(for: peerB) == 0)
        #expect(backoff.nextRetryDate(for: peerB) == nil)
    }

    @Test("Permanent SyncError cases and CancellationError are non-retryable")
    func reconnectBackoffErrorClassification() {
        let nonRetryable: [any Error] = [
            SyncError.unknownDevice(UUID()),
            SyncError.unexpectedDevice(UUID()),
            SyncError.unsupportedVersion(99),
            SyncError.vaultMismatch,
            SyncError.authenticationFailed,
            SyncError.inviteExpired,
            SyncError.invalidInvite,
            SyncError.rejectedByPeer(.vaultMismatch),
            SyncError.rejectedByPeer(.authenticationFailed),
            SyncError.rejectedByPeer(.unknownDevice),
            SyncError.rejectedByPeer(.unexpectedDevice),
            SyncError.rejectedByPeer(.inviteExpired),
            CancellationError(),
        ]
        for error in nonRetryable {
            #expect(SyncReconnectBackoff.isRetryable(error) == false)
        }

        let retryable: [any Error] = [
            SyncError.channelClosed,
            SyncError.outOfOrderFrame,
            SyncError.frameTooLarge,
            SyncError.malformedMessage,
            SyncError.rejectedByPeer(.protocolViolation),
            NSError(domain: NSPOSIXErrorDomain, code: 54),
        ]
        for error in retryable {
            #expect(SyncReconnectBackoff.isRetryable(error) == true)
        }
    }

    // MARK: - SyncEventLog & Strict Redaction

    @Test("SyncEventLog retains newest 50 events in reverse chronological order and clears cleanly")
    func eventLogRingBuffer() {
        var log = SyncEventLog()
        #expect(log.capacity == 50)
        let peerID = UUID()

        for i in 1...75 {
            log.record(
                kind: .syncSucceeded,
                peerID: peerID,
                detail: "Round \(i)",
                at: Date(timeIntervalSince1970: Double(i))
            )
        }

        #expect(log.events.count == 50)
        #expect(log.events.first?.detail == "Round 75")
        #expect(log.events.last?.detail == "Round 26")
        #expect(log.events.first?.peerTag == String(peerID.uuidString.prefix(8)))
        #expect(log.events.first?.peerTag?.count == 8)

        log.clear()
        #expect(log.events.isEmpty)
    }

    @Test("sanitizeError never leaks localizedDescription, IPs, device names, or secret strings")
    func sanitizeErrorStrictRedaction() {
        let secretPayload = "Connection to 192.168.1.42 (Alice-MacBook.local) failed for alice@example.com secret=SuperSecret123!"
        let osError = NSError(
            domain: "NSNetServicesErrorDomain",
            code: -72008,
            userInfo: [
                NSLocalizedDescriptionKey: secretPayload,
                NSLocalizedFailureReasonErrorKey: "10.0.0.5",
                NSUnderlyingErrorKey: NSError(domain: "Inner", code: 1, userInfo: [NSLocalizedDescriptionKey: "hunter2"]),
            ]
        )

        let sanitized = SyncEventLog.sanitizeError(osError)
        #expect(sanitized == "NSNetServicesErrorDomain (-72008)")
        #expect(!sanitized.contains("192.168"))
        #expect(!sanitized.contains("Alice"))
        #expect(!sanitized.contains("example.com"))
        #expect(!sanitized.contains("SuperSecret123"))
        #expect(!sanitized.contains("10.0.0.5"))
        #expect(!sanitized.contains("hunter2"))

        let unknownUUID = UUID()
        let unexpectedUUID = UUID()
        let syncErrors: [SyncError] = [
            .authenticationFailed,
            .outOfOrderFrame,
            .frameTooLarge,
            .malformedMessage,
            .unsupportedVersion(4),
            .inviteExpired,
            .invalidInvite,
            .unknownDevice(unknownUUID),
            .unexpectedDevice(unexpectedUUID),
            .vaultMismatch,
            .rejectedByPeer(.authenticationFailed),
            .rejectedByPeer(.unknownDevice),
            .rejectedByPeer(.unexpectedDevice),
            .rejectedByPeer(.inviteExpired),
            .rejectedByPeer(.vaultMismatch),
            .rejectedByPeer(.protocolViolation),
            .channelClosed,
        ]
        for error in syncErrors {
            let text = SyncEventLog.sanitizeError(error)
            #expect(!text.isEmpty)
            #expect(!text.contains(unknownUUID.uuidString))
            #expect(!text.contains(unexpectedUUID.uuidString))
        }
        #expect(SyncEventLog.sanitizeError(CancellationError()) == "Operation cancelled")
    }

    // MARK: - SyncDiffInspector

    @Test("SyncDiffInspector detects newly archived password revisions across changed records without secrets")
    func diffInspectorDetectsPasswordHistoryGrowth() throws {
        let peerID = UUID()
        let unchangedID = UUID()
        let conflictedID = UUID()
        let untouchedID = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_700_001_000)

        let before: [UUID: Int] = [
            unchangedID: 1,
            conflictedID: 1,
            untouchedID: 0,
        ]
        let after: [UUID: Int] = [
            unchangedID: 1,
            conflictedID: 3,
            untouchedID: 2, // Not in changedIDs -> must be ignored.
        ]

        let conflicts = SyncDiffInspector.detectPasswordConflicts(
            peerID: peerID,
            changedIDs: [unchangedID, conflictedID],
            beforeHistoryCounts: before,
            afterHistoryCounts: after,
            at: timestamp
        )

        #expect(conflicts.count == 1)
        #expect(conflicts[0].peerID == peerID)
        #expect(conflicts[0].credentialID == conflictedID)
        #expect(conflicts[0].addedHistoryEntries == 2)
        #expect(conflicts[0].totalHistoryEntries == 3)
        #expect(conflicts[0].timestamp == timestamp)
    }

    @Test("SyncDiffInspector detects concurrent password edit conflict after CRDT vault merge")
    func diffInspectorDetectsCRDTConcurrentPasswordConflict() throws {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 7, count: 16))
        let vaultA = try UnlockedVault.create(password: "master-pass", kdf: kdf)
        let vaultB = UnlockedVault.join(vaultA.identity)

        let initial = vaultA.add(CredentialDraft(title: "Bank", username: "user", password: "v1"))
        vaultB.merge(vaultA.changes(since: 0))

        // Concurrent password edits on both replicas.
        var draftA = CredentialDraft(vaultA[initial.id]!)
        draftA.password = "v2-from-A"
        try vaultA.update(initial.id, to: draftA)

        var draftB = CredentialDraft(vaultB[initial.id]!)
        draftB.password = "v2-from-B"
        try vaultB.update(initial.id, to: draftB)

        let beforeCounts = Dictionary(uniqueKeysWithValues: vaultA.credentials.map { ($0.id, $0.passwordHistory.count) })
        let changed = vaultA.merge(vaultB.changes(since: 0))
        let afterCounts = Dictionary(uniqueKeysWithValues: vaultA.credentials.map { ($0.id, $0.passwordHistory.count) })

        let conflicts = SyncDiffInspector.detectPasswordConflicts(
            peerID: UUID(),
            changedIDs: changed,
            beforeHistoryCounts: beforeCounts,
            afterHistoryCounts: afterCounts
        )
        #expect(conflicts.count == 1)
        #expect(conflicts[0].credentialID == initial.id)
        #expect(conflicts[0].addedHistoryEntries == 1)
        #expect(conflicts[0].totalHistoryEntries == 2)
    }

    // MARK: - PairingFingerprint

    @Test("PairingFingerprint is symmetric, formatted XXXX-XXXX-XXXX, and sensitive to key and device IDs")
    func pairingFingerprintProperties() {
        let key1 = Data((0..<32).map(UInt8.init))
        let key2 = Data((0..<32).map { $0 == 0 ? 1 : UInt8($0) })
        let deviceA = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let deviceB = UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF")!
        let deviceC = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!

        let codeAB = PairingFingerprint.shortCode(pairingKey: key1, localDeviceID: deviceA, peerDeviceID: deviceB)
        let codeBA = PairingFingerprint.shortCode(pairingKey: key1, localDeviceID: deviceB, peerDeviceID: deviceA)
        #expect(codeAB == codeBA)

        // Verify exact XXXX-XXXX-XXXX uppercase hex format.
        let parts = codeAB.split(separator: "-")
        #expect(parts.count == 3)
        for part in parts {
            #expect(part.count == 4)
            #expect(part.allSatisfy { ("0"..."9").contains($0) || ("A"..."F").contains($0) })
        }

        // Sensitivity to key and device ID changes.
        let differentKey = PairingFingerprint.shortCode(pairingKey: key2, localDeviceID: deviceA, peerDeviceID: deviceB)
        let differentPeer = PairingFingerprint.shortCode(pairingKey: key1, localDeviceID: deviceA, peerDeviceID: deviceC)
        #expect(differentKey != codeAB)
        #expect(differentPeer != codeAB)
    }

    // MARK: - MultipeerTransport Non-Network Health & Reaping Invariants

    #if canImport(MultipeerConnectivity)
    @Test("MultipeerTransport starts stopped, reaps cleanly without deadlock, and ignores stale delegate errors")
    func multipeerTransportHealthAndStaleDelegateGuard() {
        let info = DeviceInfo(id: UUID(), name: "Test Device")
        let transport = MultipeerTransport(device: info, pairedDeviceIDs: [])

        #expect(transport.currentHealth == TransportHealth())
        #expect(transport.currentHealth.status == .stopped)
        #expect(transport.reapStalePendingLinks() == 0)

        // Calling error delegate callbacks with foreign/stale browser or advertiser while stopped must be ignored.
        let peerID = MCPeerID(displayName: info.id.uuidString)
        let foreignBrowser = MCNearbyServiceBrowser(peer: peerID, serviceType: MultipeerTransport.serviceType)
        let foreignAdvertiser = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: nil,
                                                          serviceType: MultipeerTransport.serviceType)
        let err = NSError(domain: "NSNetServicesErrorDomain", code: -72008,
                          userInfo: [NSLocalizedDescriptionKey: "192.168.1.99 secret"])

        transport.browser(foreignBrowser, didNotStartBrowsingForPeers: err)
        transport.advertiser(foreignAdvertiser, didNotStartAdvertisingPeer: err)

        #expect(transport.currentHealth.browsingError == nil)
        #expect(transport.currentHealth.advertisingError == nil)
        #expect(transport.currentHealth.status == .stopped)
    }
    #endif
}
