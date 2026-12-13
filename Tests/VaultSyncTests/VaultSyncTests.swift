import CryptoKit
import Foundation
#if canImport(MultipeerConnectivity)
import MultipeerConnectivity
#endif
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

// MARK: Harness

private func fastKDF() -> KDFParams { KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)) }

/// One end of an in-memory link. `inbox` is what this end receives; `peerInbox` is where its sends go.
private final class MemoryChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<MemoryChannel?>(nil)
    private let sentCount = Mutex(0)

    static func pair() -> (MemoryChannel, MemoryChannel) {
        let a = MemoryChannel(), b = MemoryChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    var sent: Int { sentCount.withLock { $0 } }

    func send(_ data: Data) async throws {
        sentCount.withLock { $0 += 1 }
        peer.withLock { $0 }?.inbox.put(data)
    }

    func receive() async throws -> Data { try await inbox.take() }

    /// Called when this end's side finished: the peer's pending receive then fails instead of hanging.
    func hangUp() { peer.withLock { $0 }?.inbox.close() }
}

/// Runs both sides concurrently, each on its own end of a fresh link.
private func run<A: Sendable, B: Sendable>(
    _ a: @escaping @Sendable (MemoryChannel) async throws -> A,
    _ b: @escaping @Sendable (MemoryChannel) async throws -> B
) async -> (Result<A, Error>, Result<B, Error>) {
    let (ca, cb) = MemoryChannel.pair()
    async let ra = Result { () async throws -> A in
        defer { ca.hangUp() }
        return try await a(ca)
    }
    async let rb = Result { () async throws -> B in
        defer { cb.hangUp() }
        return try await b(cb)
    }
    return await (ra, rb)
}

extension Result where Failure == Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

private func failure<T>(_ result: Result<T, Error>) -> SyncError? {
    if case let .failure(error) = result { return error as? SyncError }
    return nil
}

/// A device: its vault lives on this actor, the way an app keeps it on the MainActor.
private actor Device {
    let info: DeviceInfo
    private(set) var vault: UnlockedVault?
    private(set) var state = SyncState()

    init(_ name: String, password: String? = "pw") throws {
        info = DeviceInfo(id: UUID(), name: name)
        vault = try password.map { try UnlockedVault.create(password: $0, kdf: fastKDF()) }
    }

    var vaultID: UUID? { vault?.vaultID }
    var identity: VaultIdentity? { vault?.identity }
    var passwordKey: Versioned<PasswordWrappedKey>? { vault?.passwordKey }

    @discardableResult
    func add(_ title: String, password: String = "secret") -> UUID {
        vault!.add(CredentialDraft(title: title, urls: ["https://\(title).example"], username: "me", password: password)).id
    }

    func edit(_ id: UUID, _ change: @Sendable (inout CredentialDraft) -> Void) throws {
        var draft = CredentialDraft(vault![id]!)
        change(&draft)
        try vault!.update(id, to: draft)
    }

    func delete(_ id: UUID) throws { try vault!.delete(id) }
    func draft(_ id: UUID) -> CredentialDraft? { vault?[id].map(CredentialDraft.init) }
    func titles() -> [String] { vault?.credentials.map(\.title.value) ?? [] }
    /// Every record including tombstones, for comparing replicas.
    func allRecords() -> [Credential] { vault!.changes(since: 0).sorted { $0.id.uuidString < $1.id.uuidString } }
    func changePassword(_ password: String) throws { try vault!.changePassword(to: password, kdf: fastKDF()) }
    func serialized() throws -> Data { try vault!.serialized() }
    func setPaired(_ device: PairedDevice) { state.add(device) }

    func invite(now: Date = Date()) -> PairingInvite { PairingInvite(inviter: info, now: now) }

    func host(_ invite: PairingInvite, over channel: any SyncChannel,
              claim: @Sendable @escaping () async -> Bool = { true }) async throws -> PairedDevice {
        let paired = try await Pairing.host(invite, identity: vault!.identity, over: channel, claim: claim)
        state.add(paired)
        return paired
    }

    func join(_ scanned: String, over channel: any SyncChannel, now: Date = Date()) async throws -> PairedDevice {
        let result = try await Pairing.join(PairingInvite(scanned: scanned), as: info, currentVaultID: vault?.vaultID,
                                            over: channel, now: now)
        if vault == nil { vault = try UnlockedVault.join(result.identity) }
        state.add(result.device)
        return result.device
    }

    func sync(with peer: UUID, over channel: any SyncChannel, batchSize: Int = SyncEngine.defaultBatchSize,
              maxRecords: Int = SyncEngine.maxRecordsPerSync) async throws -> SyncSummary {
        let session = info.id.uuidString < peer.uuidString
            ? try await SecureSession.initiate(over: channel, as: info.id, to: state.pairedDevices[peer]!)
            : try await SecureSession.accept(over: channel, as: info.id, pairedDevices: state.pairedDevices)
        let summary = try await SyncEngine.sync(vault!, over: session, state: state, batchSize: batchSize,
                                                maxRecords: maxRecords)
        state.record(summary)
        return summary
    }
}

@discardableResult
private func pair(host: Device, joiner: Device) async throws -> (PairedDevice, PairedDevice) {
    let invite = await host.invite()
    let (h, j) = await run({ try await host.host(invite, over: $0) }, { try await joiner.join(invite.encoded, over: $0) })
    return (try h.get(), try j.get())
}

private func converged(_ a: Device, _ b: Device) async -> Bool {
    let (ra, rb) = (await a.allRecords(), await b.allRecords())
    return ra == rb
}

private func sameVault(_ a: Device, _ b: Device) async -> Bool {
    let (va, vb) = (await a.vaultID, await b.vaultID)
    return va != nil && va == vb
}

@discardableResult
private func sync(_ a: Device, _ b: Device, batchSize: Int = SyncEngine.defaultBatchSize) async throws -> (SyncSummary, SyncSummary) {
    let (ia, ib) = (a.info.id, b.info.id)
    let (ra, rb) = await run({ try await a.sync(with: ib, over: $0, batchSize: batchSize) },
                             { try await b.sync(with: ia, over: $0, batchSize: batchSize) })
    return (try ra.get(), try rb.get())
}

// MARK: Pairing

@Suite struct PairingTests {
    @Test func invitedDeviceJoinsAndReceivesRecords() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        await mac.add("github")
        await mac.add("mail")

        let (onMac, onPhone) = try await pair(host: mac, joiner: phone)
        #expect(onMac.id == phone.info.id && onMac.name == "iPhone")
        #expect(onPhone.id == mac.info.id && onPhone.name == "Mac")
        #expect(onMac.pairingKey == onPhone.pairingKey && onMac.pairingKey.count == 32)
        #expect(await sameVault(phone, mac))

        let (_, phoneSummary) = try await sync(mac, phone)
        #expect(phoneSummary.recordsReceived == 2)
        #expect(await phone.titles() == ["github", "mail"])
        #expect(await converged(phone, mac))
    }

    @Test func inviteRoundTripsThroughQRText() throws {
        let invite = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Mac"))
        #expect(invite.encoded.hasPrefix("vaultkeep-pair:"))
        let scanned = try PairingInvite(scanned: invite.encoded)
        #expect(scanned.deviceID == invite.deviceID && scanned.secret == invite.secret && scanned.secret.count == 32)
        #expect(abs(scanned.expires.timeIntervalSince(invite.expires)) < 0.001)
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: "vaultkeep-pair:bm90IGpzb24") }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: "https://example.com") }
    }

    @Test func wrongSecretFailsOnBothSides() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        let invite = await mac.invite()
        var forged = invite
        forged.secret = Data(repeating: 7, count: 32)
        let forgedText = forged.encoded
        let (h, j) = await run({ try await mac.host(invite, over: $0) }, { try await phone.join(forgedText, over: $0) })
        #expect(failure(j) == .authenticationFailed)
        #expect(failure(h) == .rejectedByPeer(.authenticationFailed))
        #expect(await phone.vaultID == nil)
        #expect(await mac.state.pairedDevices.isEmpty)
    }

    @Test func expiredInviteIsRejected() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        let issued = Date().addingTimeInterval(-PairingInvite.lifetime - 1)
        let invite = await mac.invite(now: issued)
        #expect(invite.isExpired())

        // The scanning device refuses before connecting.
        let (ca, _) = MemoryChannel.pair()
        await #expect(throws: SyncError.inviteExpired) { try await phone.join(invite.encoded, over: ca) }
        #expect(ca.sent == 0)

        // A joiner with a wrong clock is still refused by the host.
        let (h, j) = await run({ try await mac.host(invite, over: $0) },
                               { try await phone.join(invite.encoded, over: $0, now: issued) })
        #expect(failure(h) == .inviteExpired)
        #expect(failure(j) == .rejectedByPeer(.inviteExpired))
        #expect(await phone.vaultID == nil)
    }

    @Test func joinerWithAnotherVaultIsRefusedBeforeReceivingTheKey() async throws {
        let mac = try Device("Mac"), other = try Device("Other")
        let invite = await mac.invite()
        let (h, j) = await run({ try await mac.host(invite, over: $0) }, { try await other.join(invite.encoded, over: $0) })
        #expect(failure(h) == .vaultMismatch)
        #expect(failure(j) == .rejectedByPeer(.vaultMismatch))
        #expect(await !sameVault(other, mac))
    }

    @Test func invalidVaultIdentityIsRejectedByHostAndJoiner() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        let invite = await mac.invite()
        var forged = try #require(await mac.identity)
        forged.passwordKey.value.tag[0] ^= 0xFF
        #expect(!forged.isValid)

        // Pairing.host refuses to host with an invalid identity before touching the wire.
        let (ca, _) = MemoryChannel.pair()
        await #expect(throws: SyncError.malformedMessage) {
            try await Pairing.host(invite, identity: forged, over: ca)
        }
        #expect(ca.sent == 0)

        // A malicious host sending an invalid VaultIdentity in `.welcome` is rejected by `Pairing.join`
        // with `.refuse(.protocolViolation)` on the wire and `SyncError.malformedMessage` thrown.
        let badIdentity = forged
        let (h, j) = await run({ channel in
            let outcome = try await Handshake.respond(over: channel, purpose: .pairing, local: invite.deviceID) { _ throws(SyncError) in
                SymmetricKey(data: invite.secret)
            }
            let session = outcome.session
            _ = try await session.receive() // .request
            let welcome = try JSONEncoder().encode(Pairing.Message.welcome(name: "Malicious", identity: badIdentity))
            try await session.send(welcome)
            let response = try JSONDecoder().decode(Pairing.Message.self, from: await session.receive())
            return response
        }, { channel in
            try await Pairing.join(invite, as: phone.info, currentVaultID: nil, over: channel)
        })
        #expect(failure(j) == .malformedMessage)
        let hostReceived = try h.get()
        if case .refuse(.protocolViolation) = hostReceived {
            // expected
        } else {
            Issue.record("expected .refuse(.protocolViolation), got \(hostReceived)")
        }
    }
}

// MARK: Session

@Suite struct SessionTests {
    private func sessions(_ key: Data = randomBytes(32)) async throws -> (SecureSession, SecureSession, MemoryChannel) {
        let a = UUID(), b = UUID()
        let (ca, cb) = MemoryChannel.pair()
        async let sa = SecureSession.initiate(over: ca, as: a, to: PairedDevice(id: b, name: "b", pairingKey: key, pairedAt: Date()))
        async let sb = SecureSession.accept(over: cb, as: b,
                                            pairedDevices: [a: PairedDevice(id: a, name: "a", pairingKey: key, pairedAt: Date())])
        return (try await sa, try await sb, cb)
    }

    @Test func framesRoundTripBothWays() async throws {
        let (a, b, _) = try await sessions()
        try await a.send(Data("one".utf8))
        try await a.send(Data("two".utf8))
        try await b.send(Data())
        #expect(try await b.receive() == Data("one".utf8))
        #expect(try await b.receive() == Data("two".utf8))
        #expect(try await a.receive() == Data())
    }

    @Test func wrongPairingKeyFailsOnBothSides() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        var (_, macOnPhone) = try await pair(host: mac, joiner: phone)
        macOnPhone.pairingKey = randomBytes(32)
        await phone.setPaired(macOnPhone)
        let (m, p) = (mac.info.id, phone.info.id)
        let (rm, rp) = await run({ try await mac.sync(with: p, over: $0) }, { try await phone.sync(with: m, over: $0) })
        let failures = [failure(rm), failure(rp)]
        #expect(failures.contains(.authenticationFailed))
        #expect(failures.contains(.rejectedByPeer(.authenticationFailed)))
    }

    @Test func unpairedDeviceIsRejected() async throws {
        let mac = try Device("Mac"), stranger = try Device("Stranger")
        let macID = mac.info.id
        let (ca, cb) = MemoryChannel.pair()
        async let accepted = Result { try await SecureSession.accept(over: ca, as: macID, pairedDevices: [:]) }
        async let initiated = Result {
            try await SecureSession.initiate(
                over: cb, as: stranger.info.id, to: PairedDevice(id: macID, name: "Mac", pairingKey: randomBytes(32), pairedAt: Date()))
        }
        let (ra, ri) = await (accepted, initiated)
        #expect(failure(ra) == .unknownDevice(stranger.info.id))
        #expect(failure(ri) == .rejectedByPeer(.unknownDevice))
    }

    @Test func tamperedFrameIsRejected() async throws {
        let (a, b, inbox) = try await sessions()
        try await a.send(Data("hello".utf8))
        var frame = try await inbox.receive()
        frame[frame.count - 20] ^= 1
        inbox.inbox.put(frame)
        await #expect(throws: SyncError.authenticationFailed) { try await b.receive() }
        // The session stays failed even for a valid frame afterwards.
        try await a.send(Data("again".utf8))
        await #expect(throws: SyncError.authenticationFailed) { try await b.receive() }
    }

    @Test func replayedFrameIsRejected() async throws {
        let (a, b, inbox) = try await sessions()
        try await a.send(Data("pay".utf8))
        let frame = try await inbox.receive()
        inbox.inbox.put(frame)
        inbox.inbox.put(frame)
        #expect(try await b.receive() == Data("pay".utf8))
        await #expect(throws: SyncError.outOfOrderFrame) { try await b.receive() }
    }

    @Test func reorderedFramesAreRejected() async throws {
        let (a, b, inbox) = try await sessions()
        try await a.send(Data("first".utf8))
        try await a.send(Data("second".utf8))
        let first = try await inbox.receive(), second = try await inbox.receive()
        inbox.inbox.put(second)
        inbox.inbox.put(first)
        await #expect(throws: SyncError.outOfOrderFrame) { try await b.receive() }
    }

    @Test func oversizedFramesAreRefused() async throws {
        let (a, b, inbox) = try await sessions()
        await #expect(throws: SyncError.frameTooLarge) { try await a.send(Data(count: SecureSession.maxPayloadSize + 1)) }
        inbox.inbox.put(Data(count: SecureSession.maxFrameSize + 1))
        await #expect(throws: SyncError.frameTooLarge) { try await b.receive() }
    }

    @Test func overlappingSendsAreSerializedInOrder() async throws {
        final class YieldingChannel: SyncChannel {
            let inner: MemoryChannel
            init(_ inner: MemoryChannel) { self.inner = inner }
            func send(_ data: Data) async throws {
                // Suspend on every send to force actor reentrancy if `SecureSession.send` were unserialized.
                await Task.yield()
                try await inner.send(data)
            }
            func receive() async throws -> Data { try await inner.receive() }
        }

        let aID = UUID(), bID = UUID(), key = randomBytes(32)
        let (ca, cb) = MemoryChannel.pair()
        let ya = YieldingChannel(ca)
        async let sa = SecureSession.initiate(over: ya, as: aID, to: PairedDevice(id: bID, name: "b", pairingKey: key, pairedAt: Date()))
        async let sb = SecureSession.accept(over: cb, as: bID,
                                            pairedDevices: [aID: PairedDevice(id: aID, name: "a", pairingKey: key, pairedAt: Date())])
        let (sender, receiver) = try await (sa, sb)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<25 {
                group.addTask { try await sender.send(Data("msg-\(i)".utf8)) }
            }
            try await group.waitForAll()
        }

        var received: Set<String> = []
        for _ in 0..<25 {
            let payload = try await receiver.receive()
            received.insert(String(decoding: payload, as: UTF8.self))
        }
        #expect(received.count == 25)
    }

    @Test func sendFailureLatchesSessionFailedAndCounterOverflowIsGuarded() async throws {
        final class FailingSendChannel: SyncChannel {
            let shouldFail = Mutex(true)
            func send(_ data: Data) async throws {
                if shouldFail.withLock({ $0 }) { throw SyncError.channelClosed }
            }
            func receive() async throws -> Data { throw SyncError.channelClosed }
        }

        let failing = FailingSendChannel()
        let key = SymmetricKey(size: .bits256)
        let session = SecureSession(channel: failing, local: UUID(), peer: UUID(), sendKey: key, receiveKey: key)
        await #expect(throws: SyncError.channelClosed) { try await session.send(Data("one".utf8)) }
        // Even if the underlying channel recovered, the latched session never reuses or skips counters.
        failing.shouldFail.withLock { $0 = false }
        await #expect(throws: SyncError.authenticationFailed) { try await session.send(Data("two".utf8)) }

        let (ca, _) = MemoryChannel.pair()
        let sendMaxed = SecureSession(channel: ca, local: UUID(), peer: UUID(), sendKey: key, receiveKey: key,
                                      sendCounter: .max)
        await #expect(throws: SyncError.authenticationFailed) { try await sendMaxed.send(Data("x".utf8)) }

        let recvMaxed = SecureSession(channel: ca, local: UUID(), peer: UUID(), sendKey: key, receiveKey: key,
                                      receiveCounter: .max)
        await #expect(throws: SyncError.authenticationFailed) { _ = try await recvMaxed.receive() }
    }
}

// MARK: Sync

@Suite struct SyncTests {
    @Test func concurrentEditsAndDeletionConverge() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        let shared = await mac.add("shared", password: "v1")
        let doomed = await mac.add("doomed")
        try await pair(host: mac, joiner: phone)
        try await sync(mac, phone)

        try await mac.edit(shared) { $0.password = "from-mac" }
        try await phone.edit(shared) { $0.username = "from-phone" }
        try await mac.delete(doomed)
        let added = await phone.add("phone-only")

        let (macSummary, phoneSummary) = try await sync(mac, phone)
        #expect(macSummary.changedIDs == [shared, added])
        #expect(phoneSummary.changedIDs == [shared, doomed])
        #expect(await converged(mac, phone))
        #expect(await mac.titles() == ["phone-only", "shared"])
        let merged = await phone.draft(shared)
        #expect(merged?.password == "from-mac" && merged?.username == "from-phone")
        #expect(await phone.draft(doomed) == nil)
    }

    @Test func secondSyncTransfersNothing() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        await mac.add("a")
        try await pair(host: mac, joiner: phone)
        try await sync(mac, phone)
        await phone.add("b")
        try await sync(mac, phone)

        let (m, p) = try await sync(mac, phone)
        #expect(m.recordsSent == 0 && m.recordsReceived == 0 && m.changedIDs.isEmpty)
        #expect(p.recordsSent == 0 && p.recordsReceived == 0 && p.changedIDs.isEmpty)
        #expect(await mac.titles() == ["a", "b"])
    }

    @Test func changesRelayThroughAMiddleDevice() async throws {
        let a = try Device("A"), b = try Device("B", password: nil), c = try Device("C", password: nil)
        try await pair(host: a, joiner: b)
        try await pair(host: b, joiner: c)
        #expect(await sameVault(c, a))

        let id = await a.add("from-a")
        try await sync(a, b)
        try await sync(b, c)
        #expect(await c.titles() == ["from-a"])

        try await c.edit(id) { $0.notes = "from-c" }
        try await sync(b, c)
        let (_, relayed) = try await sync(a, b)
        #expect(relayed.recordsSent == 1)
        #expect(await a.draft(id)?.notes == "from-c")
        #expect(await converged(a, c))

        let (ab, _) = try await sync(a, b)
        let (bc, _) = try await sync(b, c)
        #expect(ab.recordsReceived + ab.recordsSent + bc.recordsReceived + bc.recordsSent == 0)
    }

    @Test func masterPasswordChangePropagates() async throws {
        let mac = try Device("Mac", password: "old"), phone = try Device("iPhone", password: nil)
        try await pair(host: mac, joiner: phone)
        try await mac.changePassword("new")

        let (macSummary, phoneSummary) = try await sync(mac, phone)
        #expect(phoneSummary.passwordChanged && !macSummary.passwordChanged)
        let (phoneKey, macKey) = (await phone.passwordKey, await mac.passwordKey)
        #expect(phoneKey == macKey)
        let phoneFile = try await phone.serialized()
        let reopened = try UnlockedVault.open(phoneFile, password: "new")
        let macVaultID = await mac.vaultID
        #expect(reopened.vaultID == macVaultID)
        #expect(throws: VaultError.wrongPasswordOrCorrupted) { try UnlockedVault.open(phoneFile, password: "old") }
    }

    @Test func largeChangeSetsSpanManyFrames() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        for i in 0 ..< 40 { await mac.add("site\(i)") }
        try await pair(host: mac, joiner: phone)
        let (m, p) = (mac.info.id, phone.info.id)
        let (ca, cb) = MemoryChannel.pair()
        async let macSide = mac.sync(with: p, over: ca, batchSize: 2048)
        async let phoneSide = phone.sync(with: m, over: cb, batchSize: 2048)
        let (_, received) = try await (macSide, phoneSide)
        #expect(received.recordsReceived == 40)
        #expect(ca.sent > 10)
        #expect(await converged(phone, mac))
    }

    @Test func differentVaultsAbortOnBothSides() async throws {
        let mac = try Device("Mac"), other = try Device("Other")
        let key = randomBytes(32)
        await mac.setPaired(PairedDevice(id: other.info.id, name: "Other", pairingKey: key, pairedAt: Date()))
        await other.setPaired(PairedDevice(id: mac.info.id, name: "Mac", pairingKey: key, pairedAt: Date()))
        let (m, o) = (mac.info.id, other.info.id)
        let (rm, ro) = await run({ try await mac.sync(with: o, over: $0) }, { try await other.sync(with: m, over: $0) })
        #expect(failure(rm) == .vaultMismatch)
        #expect(failure(ro) == .vaultMismatch)
        #expect(await mac.state.watermark(for: o) == 0)
    }

    @Test func stateSurvivesCoding() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        await mac.add("x")
        try await pair(host: mac, joiner: phone)
        try await sync(mac, phone)
        let state = await phone.state
        #expect(state.watermark(for: mac.info.id) > 0)
        #expect(try JSONDecoder().decode(SyncState.self, from: JSONEncoder().encode(state)) == state)
    }

    @Test func syncRejectsExcessiveIncomingRecordsBeforeMerging() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil)
        for i in 0..<6 { await mac.add("item-\(i)") }
        try await pair(host: mac, joiner: phone)

        let (mID, pID) = (mac.info.id, phone.info.id)
        let (rm, rp) = await run({ channel in
            try await mac.sync(with: pID, over: channel)
        }, { channel in
            try await phone.sync(with: mID, over: channel, maxRecords: 5)
        })
        #expect(failure(rp) == .frameTooLarge)
        #expect(failure(rm) == .rejectedByPeer(.protocolViolation))
        #expect(await phone.titles().isEmpty)
    }
}

#if canImport(MultipeerConnectivity)
@Suite struct MultipeerDiscoveryCapTests {
    @Test func unknownDiscoveryFloodCannotEvictOrBlockPairedOrJoiningPeers() {
        let local = DeviceInfo(id: UUID(), name: "Local")
        let pairedID = UUID()
        let inviterID = UUID()
        let transport = MultipeerTransport(device: local, pairedDeviceIDs: [pairedID])
        transport.setPairingMode(.joining(inviterID: inviterID))

        // Fill table to cap with unknown peers.
        for i in 0..<MultipeerTransport.maxDiscoveredPeers {
            let added = transport.recordDiscoveredPeer(MCPeerID(displayName: "unknown-\(i)"), device: UUID())
            #expect(added)
        }
        #expect(transport.discoveredPeerSnapshot.count == MultipeerTransport.maxDiscoveredPeers)

        // Another unknown peer is rejected when full.
        let extraUnknown = MCPeerID(displayName: "unknown-overflow")
        #expect(!transport.recordDiscoveredPeer(extraUnknown, device: UUID()))
        #expect(transport.discoveredPeerSnapshot[extraUnknown] == nil)

        // Paired peer and active joining inviter both evict unknown peers and are retained.
        let pairedPeer = MCPeerID(displayName: "real-paired")
        let inviterPeer = MCPeerID(displayName: "real-inviter")
        #expect(transport.recordDiscoveredPeer(pairedPeer, device: pairedID))
        #expect(transport.recordDiscoveredPeer(inviterPeer, device: inviterID))
        #expect(transport.discoveredPeerSnapshot.count == MultipeerTransport.maxDiscoveredPeers)
        #expect(transport.discoveredPeerSnapshot[pairedPeer] == pairedID)
        #expect(transport.discoveredPeerSnapshot[inviterPeer] == inviterID)

        // Further unknown floods cannot evict the paired or joining peer.
        for i in 0..<20 {
            #expect(!transport.recordDiscoveredPeer(MCPeerID(displayName: "flood-\(i)"), device: UUID()))
        }
        #expect(transport.discoveredPeerSnapshot[pairedPeer] == pairedID)
        #expect(transport.discoveredPeerSnapshot[inviterPeer] == inviterID)
    }
}
#endif

@Suite struct MailboxTests {
    @Test func deliversInOrderThenReportsClose() async throws {
        let box = Mailbox()
        box.put(Data([1])); box.put(Data([2]))
        box.close()
        #expect(try await box.take() == Data([1]))
        #expect(try await box.take() == Data([2]))
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }

    @Test func aPeerThatFloodsAnUnreadMailboxGetsCutOff() async throws {
        let box = Mailbox(limit: 10)
        box.put(Data(count: 6))
        #expect(try await box.take().count == 6)   // read messages free their share of the limit
        box.put(Data(count: 6))
        box.put(Data(count: 6))                     // 12 bytes waiting: over the limit
        box.put(Data(count: 1))
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }
}

@Suite struct InviteReuseTests {
    /// A stranger nearby can connect while the code is shown. Failing the handshake must not use the invite up.
    @Test func inviteStillPairsAfterAStrangersFailedAttempt() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil), stranger = try Device("Stranger", password: nil)
        let invite = await mac.invite()
        var wrongSecret = invite
        wrongSecret.secret = Data(repeating: 9, count: 32)
        let forged = wrongSecret.encoded
        let (h, s) = await run({ try await mac.host(invite, over: $0) }, { try await stranger.join(forged, over: $0) })
        #expect(failure(h) != nil && failure(s) != nil)
        #expect(await mac.state.pairedDevices.isEmpty)

        let (h2, j2) = await run({ try await mac.host(invite, over: $0) }, { try await phone.join(invite.encoded, over: $0) })
        #expect(try h2.get().id == phone.info.id)
        #expect(try j2.get().id == mac.info.id)
    }

    @Test func aSecondDeviceWithTheSameCodeNeverReceivesTheVault() async throws {
        let mac = try Device("Mac"), phone = try Device("iPhone", password: nil), second = try Device("Second", password: nil)
        let invite = await mac.invite()
        let once = Once()
        let (h1, j1) = await run({ try await mac.host(invite, over: $0) { await once.take() } },
                                 { try await phone.join(invite.encoded, over: $0) })
        #expect(try h1.get().id == phone.info.id)
        #expect(try j1.get().id == mac.info.id)

        let (h2, j2) = await run({ try await mac.host(invite, over: $0) { await once.take() } },
                                 { try await second.join(invite.encoded, over: $0) })
        #expect(failure(h2) == .inviteExpired)
        #expect(failure(j2) == .rejectedByPeer(.inviteExpired))
        #expect(await second.passwordKey == nil, "the refused device must not have received the vault identity")
        #expect(await mac.state.pairedDevices.count == 1)
    }
}

private actor Once {
    private var free = true
    func take() -> Bool {
        defer { free = false }
        return free
    }
}
