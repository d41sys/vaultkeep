import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultPlatform
@testable import VaultSync

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
}

// MARK: B1 — SmartPasteParser validation

@Suite struct SmartPasteSecurityTests {
    @Test func hostTokenBoundaryRejectsSubstringSpoofing() {
        #expect(!SmartPasteParser.hostOccurs("mail.com", in: "Sign in at gmail.com"))
        #expect(!SmartPasteParser.hostOccurs("box.com", in: "Uploaded to dropbox.com/files"))
        #expect(!SmartPasteParser.hostOccurs("bank.com", in: "Login for mybank.com"))
        #expect(!SmartPasteParser.hostOccurs("bank.com", in: "Login for my-bank.com"))
        #expect(!SmartPasteParser.hostOccurs("bank.com", in: "Visit bank.com.evil.io/login"))
        #expect(!SmartPasteParser.hostOccurs("github.io", in: "Docs at victim.github.io"))

        #expect(!SmartPasteParser.isSafeExtractedURL("https://mail.com", in: "email: alice@gmail.com"))
        #expect(!SmartPasteParser.isSafeExtractedURL("https://box.com", in: "link: https://dropbox.com/s/1"))
        #expect(!SmartPasteParser.isSafeExtractedURL("https://bank.com", in: "site: https://mybank.com/login"))

        // Valid token boundaries match, including www-prefixed URLs and sentence-ending periods.
        #expect(SmartPasteParser.isSafeExtractedURL("https://bank.com", in: "Visit https://bank.com/login"))
        #expect(SmartPasteParser.isSafeExtractedURL("https://bank.com", in: "Visit https://www.bank.com/login"))
        #expect(SmartPasteParser.isSafeExtractedURL("https://www.bank.com", in: "Visit https://bank.com."))
        #expect(SmartPasteParser.isSafeExtractedURL("https://bank.com:8443", in: "https://bank.com:8443/app"))
    }

    @Test func httpsPreservationRefusesHTTPDowngrade() {
        let httpsText = "Portal: https://bank.com/signin user alice pass s3cret"
        #expect(SmartPasteParser.isSafeExtractedURL("https://bank.com/signin", in: httpsText))
        #expect(!SmartPasteParser.isSafeExtractedURL("http://bank.com/signin", in: httpsText))
        #expect(!SmartPasteParser.isSafeExtractedURL("http://www.bank.com", in: httpsText))

        let wwwHttpsText = "Portal: https://www.bank.com/signin"
        #expect(!SmartPasteParser.isSafeExtractedURL("http://bank.com", in: wwwHttpsText))
        #expect(SmartPasteParser.isSafeExtractedURL("https://bank.com", in: wwwHttpsText))

        // Plain HTTP in raw text (no HTTPS URL for that host) remains permitted.
        let httpText = "Admin: http://router.lan/login"
        #expect(SmartPasteParser.isSafeExtractedURL("http://router.lan/login", in: httpText))
    }

    @Test func inputSizeCapRejectsOversizedPasteForModel() async {
        #expect(SmartPasteParser.maxModelInputLength == 16_384)
        #expect(SmartPasteParser.isWithinModelInputLimit(String(repeating: "a", count: 16_384)))
        #expect(!SmartPasteParser.isWithinModelInputLimit(String(repeating: "a", count: 16_385)))

        let huge = String(repeating: "hello world ", count: 2000)
        let result = await SmartPasteParser.parse(huge)
        #expect(result.source == .rules)
    }

    @Test func verifiedDraftFiltersInventedFieldsAndUnsafeURLs() {
        let raw = "Account for https://www.mybank.com/login email alice@gmail.com secret s3cret123"
        let draft = SmartPasteParser.verifiedDraft(
            title: "MyBank",
            urls: ["https://mybank.com", "http://mybank.com", "https://bank.com", "https://mail.com", "javascript:alert(1)"],
            username: "alice@gmail.com",
            password: "invented-password",
            totp: "JBSWY3DPEHPK3PXP",
            notes: "invented note",
            in: raw
        )
        #expect(draft?.urls == ["https://mybank.com"])
        #expect(draft?.username == "alice@gmail.com")
        #expect(draft?.password == "")
        #expect(draft?.totpSecret == "")
        #expect(draft?.notes == "")
    }
}

// MARK: B11 — CredentialExchangeImport sanitization

@Suite struct CredentialExchangeSecurityTests {
    @Test func sanitizeURLsAllowsOnlyValidHTTPAndHTTPS() {
        let inputs = [
            "https://github.com/login",
            "http://router.lan:8080/admin",
            "javascript:alert(1)",
            "javascript:80/evil",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "mailto:alice@example.com",
            "ftp://files.example.com",
            "example.com",
            "https://a..b.com",
            "https://...",
        ]
        #expect(CredentialExchangeSanitizer.sanitizeURLs(inputs) == [
            "https://github.com/login",
            "http://router.lan:8080/admin",
        ])
    }

    @Test func otpauthURIRejectsEmptySecretAndBuildsValidURI() throws {
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: Data(), algorithm: "sha1", digits: 6, period: 30,
            issuer: "GitHub", userName: "me", fallbackLabel: "GitHub"
        ) == nil)
        #expect(CredentialExchangeSanitizer.otpauthURI(
            secret: Data("12345678901234567890".utf8), algorithm: "sha1", digits: 0, period: 30,
            issuer: "GitHub", userName: "me", fallbackLabel: "GitHub"
        ) == nil)

        let uri = try #require(CredentialExchangeSanitizer.otpauthURI(
            secret: Data("12345678901234567890".utf8), algorithm: "sha1", digits: 6, period: 30,
            issuer: "GitHub", userName: "me", fallbackLabel: "GitHub"
        ))
        let parsed = try #require(TOTP(uri))
        #expect(parsed.secret == Data("12345678901234567890".utf8))
        #expect(parsed.digits == 6 && parsed.period == 30)
    }
}

// MARK: B4 — VaultSession lock generation & lifecycle invariants

@MainActor
@Suite struct VaultSessionSecurityTests {
    private func tempStore() -> VaultStore {
        VaultStore(directory: FileManager.default.temporaryDirectory.appending(path: "vk-session-\(UUID().uuidString)"))
    }

    @Test func lockGenerationIncrementsMonotonicallyAndCancelsMidFlightUnlock() async throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        // Moderate KDF (~25ms) so `lock()` reliably runs while `Self.open` is executing off-main-actor.
        let slowishKDF = KDFParams(memoryKiB: 16 * 1024, iterations: 1, parallelism: 1,
                                   salt: Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        let seed = try UnlockedVault.create(password: "correct-pw", kdf: slowishKDF)
        try store.save(seed)

        let session = VaultSession(store: store, autoLockInterval: nil,
                                   publishesAutoFillIdentities: false, observesSystemEvents: false)
        let gen0 = session.currentLockGeneration
        session.lock()
        #expect(session.currentLockGeneration == gen0 + 1)

        // Start unlock, yield once so off-actor Argon2id begins, then lock immediately.
        let unlockTask = Task { @MainActor in
            try await session.unlock(password: "correct-pw")
        }
        try await Task.sleep(for: .milliseconds(2))
        session.lock()

        await #expect(throws: VaultSession.SessionError.locked) {
            try await unlockTask.value
        }
        #expect(session.vault == nil)
        if case .locked = session.state {
            // expected
        } else {
            Issue.record("expected session to remain locked after mid-unlock lock()")
        }

        // Subsequent normal unlock succeeds.
        try await session.unlock(password: "correct-pw")
        #expect(session.vault != nil)
    }

    @Test func sessionLifecycleReloadActivityAndHTTPSDowngradeGuard() async throws {
        let store = tempStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }

        let session = VaultSession(store: store, autoLockInterval: .seconds(60),
                                   publishesAutoFillIdentities: false, observesSystemEvents: false)
        if case .noVault = session.state {} else { Issue.record("expected .noVault") }

        try await session.createVault(password: "pw", enableBiometrics: false, kdf: fastKDF())
        let c = try session.add(CredentialDraft(title: "Bank", urls: ["https://bank.com"], username: "alice", password: "p1"))
        try session.learn(url: "http://bank.com/login", for: c.id) // HTTPS -> HTTP downgrade refused
        #expect(session.vault?[c.id]?.urls.value == ["https://bank.com"])

        // Another process edits the vault file on disk; reloadFromDisk absorbs it.
        let otherProcess = try UnlockedVault.open(store.load(), password: "pw")
        let external = otherProcess.add(CredentialDraft(title: "External", username: "bob", password: "p2"))
        try store.save(otherProcess)
        let revBefore = session.revision
        try session.reloadFromDisk()
        #expect(session.revision == revBefore + 1)
        #expect(session.vault?[external.id] != nil)

        // Activity postpones idle lock; once elapsed, `lockIfIdle()` locks immediately.
        session.noteActivity()
        #expect(!session.lockIfIdle())
        #expect(session.vault != nil)
        session.autoLockInterval = .zero
        #expect(session.lockIfIdle())
        #expect(session.vault == nil)

        // Deleting file on disk transitions .locked -> .noVault on reloadFromDisk.
        try FileManager.default.removeItem(at: store.vaultURL)
        try session.reloadFromDisk()
        if case .noVault = session.state {} else { Issue.record("expected .noVault after removing vault file") }
    }
}

// MARK: B2 & B3 — SyncCoordinator pendingLinks, spoofing isolation, joinInvite resilience

#if canImport(MultipeerConnectivity)
private final class InMemorySyncChannel: SyncChannel {
    private struct QueueState {
        var buffer: [Data] = []
        var waiter: CheckedContinuation<Data, Error>?
        var closed = false
    }

    private let inbox = Mutex(QueueState())
    private let peer = Mutex<InMemorySyncChannel?>(nil)

    static func pair() -> (InMemorySyncChannel, InMemorySyncChannel) {
        let a = InMemorySyncChannel(), b = InMemorySyncChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    func send(_ data: Data) async throws {
        let target = peer.withLock { $0 }
        guard let target else { throw SyncError.channelClosed }
        let waiter: CheckedContinuation<Data, Error>? = target.inbox.withLock { s in
            guard !s.closed else { return nil }
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            s.buffer.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func receive() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let immediate: Result<Data, Error>? = inbox.withLock { s in
                    if !s.buffer.isEmpty { return .success(s.buffer.removeFirst()) }
                    if s.closed { return .failure(SyncError.channelClosed) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    s.waiter = c
                    return nil
                }
                if let immediate { c.resume(with: immediate) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Data, Error>? = inbox.withLock { s in
                defer { s.waiter = nil }
                return s.waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func closeBoth() {
        closeLocal()
        peer.withLock { $0 }?.closeLocal()
    }

    private func closeLocal() {
        let waiter: CheckedContinuation<Data, Error>? = inbox.withLock { s in
            s.closed = true
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(throwing: SyncError.channelClosed)
    }
}

@MainActor
@Suite struct SyncCoordinatorSecurityTests {
    private func makeSession() async throws -> (VaultSession, VaultStore) {
        let store = VaultStore(directory: FileManager.default.temporaryDirectory.appending(path: "vk-sync-\(UUID().uuidString)"))
        let session = VaultSession(store: store, autoLockInterval: nil,
                                   publishesAutoFillIdentities: false, observesSystemEvents: false)
        return (session, store)
    }

    @Test func spoofedPeerDoesNotDropActiveAuthenticatedLinkAndPendingLinksAreCapped() async throws {
        let (session, store) = try await makeSession()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try await session.createVault(password: "pw", enableBiometrics: false, kdf: fastKDF())

        let localInfo = DeviceInfo(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "Local")
        let peerID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let pairingKey = SymmetricKey(size: .bits256).rawData
        let paired = PairedDevice(id: peerID, name: "Peer", pairingKey: pairingKey, pairedAt: Date())

        let coordinator = SyncCoordinator(session: session, device: localInfo, keychainAccessGroup: nil)
        coordinator.resyncInterval = .seconds(60)
        coordinator.reconnectDelay = .seconds(60)
        coordinator.addPairedDeviceForTesting(paired)

        // Establish a real authenticated session with `peerID`.
        let (coordCh, peerCh) = InMemorySyncChannel.pair()
        defer { coordCh.closeBoth() }
        let peerVault = try UnlockedVault.join(try #require(session.vault?.identity))
        var peerState = SyncState()
        peerState.add(PairedDevice(id: localInfo.id, name: "Local", pairingKey: pairingKey, pairedAt: Date()))

        let peerTask = Task {
            let secure = try await SecureSession.accept(over: peerCh, as: peerID, pairedDevices: peerState.pairedDevices)
            _ = try await SyncEngine.sync(peerVault, over: secure, state: peerState)
            // Keep channel open until cancelled.
            _ = try? await secure.receive()
        }
        defer { peerTask.cancel() }

        coordinator.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: peerID, purpose: .sync(initiates: true), channel: coordCh
        ))
        for _ in 0..<200 where coordinator.peers[peerID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(coordinator.peers[peerID]?.isConnected == true)
        #expect(coordinator.activeLinkCount == 1)

        // Now an unauthenticated attacker spoofs `peerID` and sends garbage / fails handshake.
        let (spoofCoordCh, spoofAttackerCh) = InMemorySyncChannel.pair()
        coordinator.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: peerID, purpose: .sync(initiates: true), channel: spoofCoordCh
        ))
        // Send invalid handshake reply and close.
        try? await spoofAttackerCh.send(Data("not-valid-handshake".utf8))
        spoofAttackerCh.closeBoth()
        try await Task.sleep(for: .milliseconds(30))

        // Active authenticated peer link MUST still be alive and connected!
        #expect(coordinator.peers[peerID]?.isConnected == true)
        #expect(coordinator.activeLinkCount == 1)
        #expect(coordinator.pendingLinkCount == 0)

        // Flooding pending links is capped at `maxPendingLinks`.
        var channels: [InMemorySyncChannel] = []
        for _ in 0..<(SyncCoordinator.maxPendingLinks + 5) {
            let (c1, _) = InMemorySyncChannel.pair()
            channels.append(c1)
            coordinator.acceptConnectionForTesting(MultipeerTransport.Connection(
                peerDeviceID: peerID, purpose: .sync(initiates: true), channel: c1
            ))
        }
        #expect(coordinator.pendingLinkCount == SyncCoordinator.maxPendingLinks)

        // `unpair` cancels both active and pending links for that peer.
        coordinator.unpair(peerID)
        #expect(coordinator.pendingLinkCount == 0)
        for ch in channels { ch.closeBoth() }
        coordinator.stop()
    }

    @Test func joinInviteSurvivesSpoofedPeerFailureAndVaultDidLockCancelsHostPendingLinks() async throws {
        let (hostSession, hostStore) = try await makeSession()
        let (joinSession, joinStore) = try await makeSession()
        defer {
            try? FileManager.default.removeItem(at: hostStore.directory)
            try? FileManager.default.removeItem(at: joinStore.directory)
        }
        try await hostSession.createVault(password: "pw", enableBiometrics: false, kdf: fastKDF())

        let hostInfo = DeviceInfo(id: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!, name: "Host")
        let joinInfo = DeviceInfo(id: UUID(uuidString: "00000000-0000-0000-0000-000000000020")!, name: "Joiner")

        let hostCoord = SyncCoordinator(session: hostSession, device: hostInfo, keychainAccessGroup: nil)
        let joinCoord = SyncCoordinator(session: joinSession, device: joinInfo, keychainAccessGroup: nil)
        hostCoord.reconnectDelay = .seconds(60)
        joinCoord.reconnectDelay = .seconds(60)
        defer { hostCoord.stop(); joinCoord.stop() }

        try hostCoord.beginHosting()
        guard case .hosting(let invite) = hostCoord.pairingStatus else {
            Issue.record("expected .hosting")
            return
        }

        // Start joining with the scanned invite (without starting Bonjour by calling join, then stopping transport).
        try joinCoord.join(scannedText: invite.encoded)
        #expect(joinCoord.hasJoinInvite)

        // Spoofed peer intercepts join attempt and closes / sends wrong-secret garbage.
        let (spoofJoinCh, spoofPeerCh) = InMemorySyncChannel.pair()
        joinCoord.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: invite.deviceID, purpose: .joinPairing, channel: spoofJoinCh
        ))
        _ = try? await spoofPeerCh.receive() // Hello
        try? await spoofPeerCh.send(Data("{\"reject\":\"inviteExpired\"}".utf8))
        spoofPeerCh.closeBoth()
        try await Task.sleep(for: .milliseconds(30))

        // Invite MUST remain alive so the real inviter can still pair!
        #expect(joinCoord.hasJoinInvite)
        if case .joining = joinCoord.pairingStatus {} else {
            Issue.record("expected pairingStatus to remain .joining, got \(joinCoord.pairingStatus)")
        }

        // Now the real inviter connects using the surviving invite and succeeds!
        let (realHostCh, realJoinCh) = InMemorySyncChannel.pair()
        defer { realHostCh.closeBoth() }
        hostCoord.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: joinInfo.id, purpose: .hostPairing, channel: realHostCh
        ))
        joinCoord.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: hostInfo.id, purpose: .joinPairing, channel: realJoinCh
        ))
        for _ in 0..<200 where joinSession.vault == nil || hostCoord.activeLinkCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(joinSession.vault != nil)
        #expect(joinSession.vault?.vaultID == hostSession.vault?.vaultID)
        #expect(!joinCoord.hasJoinInvite)
        #expect(hostCoord.pendingLinkCount == 0)

        // Start a fresh invite on host and verify `vaultDidLock()` cancels an in-flight `.hostPairing` pending link.
        try hostCoord.beginHosting()
        let (pendingHostCh, _) = InMemorySyncChannel.pair()
        defer { pendingHostCh.closeBoth() }
        hostCoord.acceptConnectionForTesting(MultipeerTransport.Connection(
            peerDeviceID: UUID(), purpose: .hostPairing, channel: pendingHostCh
        ))
        #expect(hostCoord.pendingLinkCount == 1)
        hostSession.lock()
        hostCoord.vaultDidLock()
        #expect(hostCoord.pendingLinkCount == 0)
        #expect(hostCoord.pairingStatus == .idle)
    }
}
#endif
