import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

// MARK: - Test Channels & Helpers

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private final class TestChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<TestChannel?>(nil)
    private let sentCount = Mutex(0)

    static func pair() -> (TestChannel, TestChannel) {
        let a = TestChannel(), b = TestChannel()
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

    func hangUp() { peer.withLock { $0 }?.inbox.close() }
}

/// Wraps a `TestChannel` to inject failures or measure concurrent send overlap.
private final class ControlledChannel: SyncChannel {
    struct State {
        var inFlightSends = 0
        var maxConcurrentSends = 0
        var sendAttempts = 0
        var failSendAfter: Int?
        var failNextReceive = false
    }

    let base: TestChannel
    private let state = Mutex(State())
    private let sendDelay: Duration?
    private let cancelFailsSend: Bool

    init(base: TestChannel, sendDelay: Duration? = nil, cancelFailsSend: Bool = false,
         failSendAfter: Int? = nil, failNextReceive: Bool = false) {
        self.base = base
        self.sendDelay = sendDelay
        self.cancelFailsSend = cancelFailsSend
        state.withLock {
            $0.failSendAfter = failSendAfter
            $0.failNextReceive = failNextReceive
        }
    }

    var maxConcurrentSends: Int { state.withLock { $0.maxConcurrentSends } }
    var sendAttempts: Int { state.withLock { $0.sendAttempts } }

    func send(_ data: Data) async throws {
        let shouldFail = state.withLock { s -> Bool in
            s.sendAttempts += 1
            s.inFlightSends += 1
            if s.inFlightSends > s.maxConcurrentSends {
                s.maxConcurrentSends = s.inFlightSends
            }
            if let limit = s.failSendAfter, s.sendAttempts > limit {
                return true
            }
            return false
        }
        defer { state.withLock { $0.inFlightSends -= 1 } }
        if shouldFail { throw SyncError.channelClosed }
        if let sendDelay {
            if cancelFailsSend {
                try await Task.sleep(for: sendDelay)
            } else {
                try? await Task.sleep(for: sendDelay)
            }
        }
        try await base.send(data)
    }

    func receive() async throws -> Data {
        let shouldFail = state.withLock { s -> Bool in
            guard s.failNextReceive else { return false }
            s.failNextReceive = false
            return true
        }
        if shouldFail { throw SyncError.channelClosed }
        return try await base.receive()
    }
}

private func runBoth<A: Sendable, B: Sendable>(
    _ a: @escaping @Sendable (TestChannel) async throws -> A,
    _ b: @escaping @Sendable (TestChannel) async throws -> B
) async -> (Result<A, Error>, Result<B, Error>) {
    let (ca, cb) = TestChannel.pair()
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

private func syncError<T>(_ result: Result<T, Error>) -> SyncError? {
    if case let .failure(error) = result { return error as? SyncError }
    return nil
}

private func makeSessionPair(
    localID: UUID = UUID(),
    peerID: UUID = UUID(),
    key: Data = randomBytes(32),
    localChannel: (any SyncChannel)? = nil,
    peerChannel: (any SyncChannel)? = nil
) async throws -> (SecureSession, SecureSession, TestChannel, TestChannel) {
    let (ca, cb) = TestChannel.pair()
    let chA: any SyncChannel = localChannel ?? ca
    let chB: any SyncChannel = peerChannel ?? cb
    let now = Date()
    async let sa = SecureSession.initiate(
        over: chA,
        as: localID,
        to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
    )
    async let sb = SecureSession.accept(
        over: chB,
        as: peerID,
        pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
    )
    return (try await sa, try await sb, ca, cb)
}

private func encodeRecordsFrame(_ records: [Credential]) throws -> Data {
    var payload = Data([SyncEngine.recordsTag])
    payload.append(try JSONEncoder().encode(records))
    return payload
}

// MARK: - SyncEngine DoS & Abort Ordering Tests

@Suite struct SyncEngineHardeningTests {
    @Test func constantsAndBatchSizeClamping() throws {
        #expect(SyncEngine.maxFramesPerSync == 10_000)
        #expect(SyncEngine.maxRecordsPerSync == 100_000)
        #expect(SyncEngine.defaultBatchSize == 256 * 1024)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for i in 0 ..< 5 {
            vault.add(CredentialDraft(title: "item-\(i)", urls: ["https://item\(i).example"], username: "u", password: "p"))
        }
        let records = vault.changes(since: 0)

        // Zero or negative batchSize clamps to 1 byte, putting each record in its own frame.
        let onePerFrameZero = try SyncEngine.batches(records, limit: 0)
        let onePerFrameNeg = try SyncEngine.batches(records, limit: -50)
        #expect(onePerFrameZero.count == records.count)
        #expect(onePerFrameNeg.count == records.count)

        // Huge batchSize clamps to SecureSession.maxPayloadSize so no frame exceeds it.
        let clampedHuge = try SyncEngine.batches(records, limit: Int.max)
        #expect(clampedHuge.count == 1)
        #expect(clampedHuge[0].count <= SecureSession.maxPayloadSize)
    }

    @Test func emptyRecordsBatchIsRejectedWithAbort() async throws {
        let localID = UUID(), peerID = UUID()
        let (localSession, peerSession, localChannel, _) = try await makeSessionPair(localID: localID, peerID: peerID)
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let vaultID = vault.vaultID
        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: randomBytes(32), pairedAt: Date()))

        async let peerSide: SyncEngine.Message = {
            _ = try await SyncEngine.receive(from: peerSession) // local hello
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            // Malicious empty batch.
            try await peerSession.send(Data([SyncEngine.recordsTag]) + Data("[]".utf8))
            // Drain frames until abort arrives.
            while true {
                let message = try await SyncEngine.receive(from: peerSession)
                if case .control(.abort) = message { return message }
            }
        }()

        let syncResult = await Result {
            defer { localChannel.hangUp() }
            return try await SyncEngine.sync(vault, over: localSession, state: state)
        }
        #expect(syncError(syncResult) == .malformedMessage)

        let peerMsg = try await peerSide
        if case let .control(.abort(reason)) = peerMsg {
            #expect(reason == .protocolViolation)
        } else {
            Issue.record("Expected protocolViolation abort from local side")
        }
    }

    @Test func frameQuotaExceededIsRejected() async throws {
        let localID = UUID(), peerID = UUID()
        let (localSession, peerSession, localChannel, _) = try await makeSessionPair(localID: localID, peerID: peerID)
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let peerVault = UnlockedVault.join(vault.identity)
        let sample = peerVault.add(CredentialDraft(title: "r", urls: [], username: "u", password: "p"))
        let vaultID = vault.vaultID
        let peerPwdKey = peerVault.passwordKey
        let singleBatch = try encodeRecordsFrame([sample])

        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: randomBytes(32), pairedAt: Date()))

        async let peerSide: RejectReason? = {
            _ = try await SyncEngine.receive(from: peerSession) // local hello
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            // Send 4 single-record frames when maxFrames is 3.
            for _ in 0 ..< 4 {
                try await peerSession.send(singleBatch)
            }
            try? await peerSession.send(SyncEngine.encode(.end(records: 4, passwordKey: peerPwdKey, sequence: 1)))
            while let msg = try? await SyncEngine.receive(from: peerSession) {
                if case let .control(.abort(reason)) = msg { return reason }
            }
            return nil
        }()

        let result = await Result {
            defer { localChannel.hangUp() }
            return try await SyncEngine.runSync(vault, over: localSession, state: state, maxFrames: 3, maxRecords: 100)
        }
        #expect(syncError(result) == .malformedMessage)
        #expect(try await peerSide == .protocolViolation)
        #expect(vault.credentials.isEmpty)
    }

    @Test func recordQuotaExceededIsRejectedOverflowSafely() async throws {
        let localID = UUID(), peerID = UUID()
        let (localSession, peerSession, localChannel, _) = try await makeSessionPair(localID: localID, peerID: peerID)
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let peerVault = UnlockedVault.join(vault.identity)
        let recs = (0 ..< 3).map {
            peerVault.add(CredentialDraft(title: "r\($0)", urls: [], username: "u", password: "p"))
        }
        let batchOf3 = try encodeRecordsFrame(recs)
        let vaultID = vault.vaultID
        let peerPwdKey = peerVault.passwordKey

        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: randomBytes(32), pairedAt: Date()))

        async let peerSide: RejectReason? = {
            _ = try await SyncEngine.receive(from: peerSession) // local hello
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            // Two batches of 3 = 6 records > maxRecords (5).
            try await peerSession.send(batchOf3)
            try await peerSession.send(batchOf3)
            try? await peerSession.send(SyncEngine.encode(.end(records: 6, passwordKey: peerPwdKey, sequence: 3)))
            while let msg = try? await SyncEngine.receive(from: peerSession) {
                if case let .control(.abort(reason)) = msg { return reason }
            }
            return nil
        }()

        let result = await Result {
            defer { localChannel.hangUp() }
            return try await SyncEngine.runSync(vault, over: localSession, state: state, maxFrames: 10, maxRecords: 5)
        }
        #expect(syncError(result) == .malformedMessage)
        #expect(try await peerSide == .protocolViolation)
        #expect(vault.credentials.isEmpty)
    }

    @Test func abortDuringActiveSendNeverOverlapsSessionSend() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        let controlledA = ControlledChannel(base: rawA, sendDelay: .milliseconds(2))
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: controlledA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: rawB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for i in 0 ..< 20 {
            vault.add(CredentialDraft(title: "entry-\(i)", urls: ["https://e\(i).example"], username: "u", password: "p"))
        }
        let vaultID = vault.vaultID
        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now))

        async let peerSide: RejectReason? = {
            _ = try await SyncEngine.receive(from: peerSession) // local hello
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            // Trigger abort on local side while local sendTask is actively sending 20 frames.
            try await peerSession.send(Data([SyncEngine.recordsTag]) + Data("[]".utf8))
            while let msg = try? await SyncEngine.receive(from: peerSession) {
                if case let .control(.abort(reason)) = msg { return reason }
            }
            return nil
        }()

        let result = await Result {
            defer { rawA.hangUp() }
            return try await SyncEngine.sync(vault, over: localSession, state: state, batchSize: 1)
        }
        #expect(syncError(result) == .malformedMessage)
        #expect(try await peerSide == .protocolViolation)
        #expect(controlledA.maxConcurrentSends == 1)
    }

    @Test func cancellationDuringInFlightSendLatchesSessionWithoutMaskingError() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        let controlledA = ControlledChannel(base: rawA, sendDelay: .milliseconds(5), cancelFailsSend: true)
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: controlledA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: rawB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for i in 0 ..< 20 {
            vault.add(CredentialDraft(title: "entry-\(i)", urls: [], username: "u", password: "p"))
        }
        let vaultID = vault.vaultID
        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now))

        async let peerSide: Void = {
            _ = try await SyncEngine.receive(from: peerSession)
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            try await peerSession.send(Data([SyncEngine.recordsTag]) + Data("[]".utf8))
        }()

        let result = await Result {
            defer { rawA.hangUp() }
            return try await SyncEngine.sync(vault, over: localSession, state: state, batchSize: 1)
        }
        try await peerSide
        #expect(syncError(result) == .malformedMessage)
        #expect(controlledA.maxConcurrentSends == 1)
    }

    @Test func peerAbortStopsSendingCleanly() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        let controlledA = ControlledChannel(base: rawA, sendDelay: .milliseconds(2))
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: controlledA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: rawB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for i in 0 ..< 20 {
            vault.add(CredentialDraft(title: "entry-\(i)", urls: [], username: "u", password: "p"))
        }
        let vaultID = vault.vaultID
        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now))

        async let peerSide: Void = {
            _ = try await SyncEngine.receive(from: peerSession)
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))
            try await peerSession.send(SyncEngine.encode(.abort(.protocolViolation)))
        }()

        let result = await Result {
            try await SyncEngine.sync(vault, over: localSession, state: state, batchSize: 1)
        }
        try await peerSide
        #expect(syncError(result) == .rejectedByPeer(.protocolViolation))
        #expect(controlledA.maxConcurrentSends == 1)
    }

    @Test func bestEffortAbortDoesNotMaskOriginalSyncError() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        // Allow handshake (2 sends: Hello + Finish) + 1 sync hello send = 3 sends; fail the 4th send (the abort frame).
        let controlledA = ControlledChannel(base: rawA, failSendAfter: 3)
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: controlledA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: rawB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        var state = SyncState()
        state.add(PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now))

        async let peerSide: Void = {
            _ = try await SyncEngine.receive(from: peerSession)
            // Wrong vault ID forces local side to abort, whose send fails on controlledA.
            try await peerSession.send(SyncEngine.encode(.hello(device: peerID, vault: UUID(), pulled: 0)))
        }()

        let result = await Result {
            try await SyncEngine.sync(vault, over: localSession, state: state)
        }
        try await peerSide
        #expect(syncError(result) == .vaultMismatch)
    }
}

// MARK: - SecureSession & Handshake Hardening Tests

@Suite struct SecureSessionHardeningTests {
    @Test func sendFailureLatchesSession() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        // Handshake sends 2 messages (Hello, Finish); 3rd send (first SecureSession.send) fails.
        let controlledA = ControlledChannel(base: rawA, failSendAfter: 2)
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: controlledA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: rawB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        await #expect(throws: SyncError.channelClosed) {
            try await localSession.send(Data("first".utf8))
        }
        let attemptsAfterFirstFailure = controlledA.sendAttempts
        // Session is now latched as failed for both send and receive.
        await #expect(throws: SyncError.authenticationFailed) {
            try await localSession.send(Data("second".utf8))
        }
        #expect(controlledA.sendAttempts == attemptsAfterFirstFailure)

        try await peerSession.send(Data("from-peer".utf8))
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await localSession.receive()
        }
    }

    @Test func receiveFailureLatchesSession() async throws {
        let localID = UUID(), peerID = UUID()
        let (rawA, rawB) = TestChannel.pair()
        let controlledB = ControlledChannel(base: rawB)
        let key = randomBytes(32)
        let now = Date()

        async let sa = SecureSession.initiate(
            over: rawA,
            as: localID,
            to: PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: now)
        )
        async let sb = SecureSession.accept(
            over: controlledB,
            as: peerID,
            pairedDevices: [localID: PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: now)]
        )
        let (localSession, peerSession) = try await (sa, sb)

        // Close rawB's inbox so channel.receive() throws channelClosed.
        rawA.hangUp()
        await #expect(throws: SyncError.channelClosed) {
            _ = try await peerSession.receive()
        }
        // Session must now stay latched failed even for send and subsequent receive.
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await peerSession.receive()
        }
        await #expect(throws: SyncError.authenticationFailed) {
            try await peerSession.send(Data("after-failure".utf8))
        }
        _ = localSession
    }

    @Test func oversizedSendDoesNotLatchOrAdvanceCounter() async throws {
        let (localSession, peerSession, _, _) = try await makeSessionPair()
        await #expect(throws: SyncError.frameTooLarge) {
            try await localSession.send(Data(count: SecureSession.maxPayloadSize + 1))
        }
        // Session remains usable and counter stayed at 0.
        try await localSession.send(Data("ok".utf8))
        #expect(try await peerSession.receive() == Data("ok".utf8))
    }

    @Test func counterOverflowGuardsPreventTrapAndLatchFailure() async throws {
        let (ca, _) = TestChannel.pair()
        let key = SymmetricKey(size: .bits256)
        let sendMaxed = SecureSession(channel: ca, local: UUID(), peer: UUID(),
                                      sendKey: key, receiveKey: key, sendCounter: UInt64.max)
        await #expect(throws: SyncError.authenticationFailed) {
            try await sendMaxed.send(Data("overflow".utf8))
        }
        #expect(ca.sent == 0)

        let recvMaxed = SecureSession(channel: ca, local: UUID(), peer: UUID(),
                                      sendKey: key, receiveKey: key, receiveCounter: UInt64.max)
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await recvMaxed.receive()
        }
    }

    @Test func selfHandshakeRejectedByInitiatorWithoutSending() async throws {
        let sameID = UUID()
        let (ca, _) = TestChannel.pair()
        let peer = PairedDevice(id: sameID, name: "Self", pairingKey: randomBytes(32), pairedAt: Date())
        await #expect(throws: SyncError.unexpectedDevice(sameID)) {
            _ = try await SecureSession.initiate(over: ca, as: sameID, to: peer)
        }
        #expect(ca.sent == 0)
    }

    @Test func selfHandshakeRejectedByResponderWithUnexpectedDevice() async throws {
        let sameID = UUID()
        let key = randomBytes(32)
        let paired = [sameID: PairedDevice(id: sameID, name: "Self", pairingKey: key, pairedAt: Date())]
        let (resResponder, resPeer) = await runBoth(
            { ch in
                try await SecureSession.accept(over: ch, as: sameID, pairedDevices: paired)
            },
            { ch in
                let eph = Curve25519.KeyAgreement.PrivateKey()
                let hello = Handshake.Hello(version: Handshake.version, device: sameID,
                                            ephemeral: eph.publicKey.rawRepresentation)
                try await ch.send(Handshake.encode(hello))
                return try Handshake.decode(Handshake.Reply.self, from: await ch.receive())
            }
        )
        #expect(syncError(resResponder) == .unexpectedDevice(sameID))
        if case let .success(.reject(reason)) = resPeer {
            #expect(reason == .unexpectedDevice)
        } else {
            Issue.record("Expected responder to reject self-handshake with unexpectedDevice")
        }
    }

    @Test func non32BytePSKRejectedByInitiatorAndResponder() async throws {
        let a = UUID(), b = UUID()
        let (ca, _) = TestChannel.pair()
        for badLen in [0, 16, 31, 33, 64] {
            let badPeer = PairedDevice(id: b, name: "B", pairingKey: Data(repeating: 1, count: badLen), pairedAt: Date())
            await #expect(throws: SyncError.authenticationFailed) {
                _ = try await SecureSession.initiate(over: ca, as: a, to: badPeer)
            }
            #expect(ca.sent == 0)
        }

        // Responder with non-32-byte key in pairedDevices rejects with authenticationFailed.
        let badPaired = [a: PairedDevice(id: a, name: "A", pairingKey: Data(repeating: 2, count: 16), pairedAt: Date())]
        let validPeer = PairedDevice(id: b, name: "B", pairingKey: randomBytes(32), pairedAt: Date())
        let (rAccept, rInit) = await runBoth(
            { try await SecureSession.accept(over: $0, as: b, pairedDevices: badPaired) },
            { try await SecureSession.initiate(over: $0, as: a, to: validPeer) }
        )
        #expect(syncError(rAccept) == .authenticationFailed)
        #expect(syncError(rInit) == .rejectedByPeer(.authenticationFailed))

        // Handshake.respond also rejects a non-32-byte SymmetricKey returned directly by the psk closure.
        let (rDirectRespond, rDirectInit) = await runBoth(
            { ch in
                try await Handshake.respond(over: ch, purpose: .session, local: b) { _ throws(SyncError) in
                    SymmetricKey(data: Data(repeating: 3, count: 16))
                }
            },
            { ch in
                try await Handshake.initiate(over: ch, purpose: .session, local: a, peer: b,
                                             psk: SymmetricKey(size: .bits256))
            }
        )
        #expect(syncError(rDirectRespond) == .authenticationFailed)
        #expect(syncError(rDirectInit) == .rejectedByPeer(.authenticationFailed))
    }

    @Test func handshakeRespondRejectReasonMapping() async throws {
        let a = UUID(), b = UUID()
        let cases: [(SyncError, RejectReason)] = [
            (.inviteExpired, .inviteExpired),
            (.authenticationFailed, .authenticationFailed),
            (.unknownDevice(a), .unknownDevice),
            (.vaultMismatch, .unknownDevice),
        ]
        for (thrown, expectedReason) in cases {
            let (rResp, rInit) = await runBoth(
                { ch in
                    try await Handshake.respond(over: ch, purpose: .session, local: b) { _ throws(SyncError) in
                        throw thrown
                    }
                },
                { ch in
                    try await Handshake.initiate(over: ch, purpose: .session, local: a, peer: b,
                                                 psk: SymmetricKey(size: .bits256))
                }
            )
            #expect(syncError(rResp) == thrown)
            #expect(syncError(rInit) == .rejectedByPeer(expectedReason))
        }
    }
}

// MARK: - Pairing Validation & Clock Injection Tests

@Suite struct PairingHardeningTests {
    @Test func qrPayloadSizeCapAndStrictBase64URL() throws {
        #expect(PairingInvite.maxQRPayloadBytes == 4096)

        let oversized = PairingInvite.scheme + String(repeating: "A", count: PairingInvite.maxQRPayloadBytes)
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: oversized) }

        // Reject standard base64 chars, padding, whitespace, invalid length mod 4 == 1, empty.
        let validInvite = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Mac"))
        let validEncoded = validInvite.encoded
        let body = String(validEncoded.dropFirst(PairingInvite.scheme.count))

        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme) }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme + "A") }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: validEncoded + "=") }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: validEncoded + " ") }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme + "\n" + body) }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme + "+" + String(body.dropFirst())) }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme + "/" + String(body.dropFirst())) }
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: PairingInvite.scheme + "é" + String(body.dropFirst())) }

        // Valid payload still round-trips.
        let parsed = try PairingInvite(scanned: validEncoded)
        #expect(parsed.deviceID == validInvite.deviceID)
        #expect(parsed.deviceName == "Mac")
    }

    @Test func deviceNameValidation() throws {
        // Valid names including UTF-8, spaces, apostrophes, and exact max length.
        #expect(PairingInvite.isValidDeviceName("Mac"))
        #expect(PairingInvite.isValidDeviceName("Alice's MacBook Pro"))
        #expect(PairingInvite.isValidDeviceName("Dũng's iPhone"))
        #expect(PairingInvite.isValidDeviceName("日本語のMac"))
        #expect(PairingInvite.isValidDeviceName(String(repeating: "a", count: 100)))

        // Empty, whitespace-only, oversized.
        #expect(!PairingInvite.isValidDeviceName(""))
        #expect(!PairingInvite.isValidDeviceName("   "))
        #expect(!PairingInvite.isValidDeviceName("\t\n"))
        #expect(!PairingInvite.isValidDeviceName(String(repeating: "a", count: 101)))

        // C0 controls, DEL, C1 controls.
        #expect(!PairingInvite.isValidDeviceName("Mac\u{0000}Book"))
        #expect(!PairingInvite.isValidDeviceName("Mac\nBook"))
        #expect(!PairingInvite.isValidDeviceName("Mac\u{001F}Book"))
        #expect(!PairingInvite.isValidDeviceName("Mac\u{007F}Book"))
        #expect(!PairingInvite.isValidDeviceName("Mac\u{0080}Book"))
        #expect(!PairingInvite.isValidDeviceName("Mac\u{009F}Book"))

        // BiDi override/isolate/mark scalars.
        let bidiScalars: [UnicodeScalar] = [
            "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
            "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
            "\u{200E}", "\u{200F}", "\u{061C}",
        ]
        for scalar in bidiScalars {
            #expect(!PairingInvite.isValidDeviceName("Mac\(scalar)Book"))
        }

        // Scanned QR carrying an invalid device name is rejected.
        let poisoned = PairingInvite(inviter: DeviceInfo(id: UUID(), name: "Mac\u{202E}Spoof"))
        #expect(throws: SyncError.invalidInvite) { try PairingInvite(scanned: poisoned.encoded) }
    }

    @Test func hostAndJoinValidateSecretAndVaultKeyLengths() async throws {
        let hostVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let joinerInfo = DeviceInfo(id: UUID(), name: "iPhone")
        let (ca, _) = TestChannel.pair()

        // Host rejects bad invite secret before handshake.
        var badSecretInvite = PairingInvite(inviter: hostInfo)
        badSecretInvite.secret = Data(repeating: 1, count: 16)
        await #expect(throws: SyncError.invalidInvite) {
            _ = try await Pairing.host(badSecretInvite, identity: hostVault.identity, over: ca)
        }
        #expect(ca.sent == 0)

        // Host rejects bad vaultKey length before handshake.
        let goodInvite = PairingInvite(inviter: hostInfo)
        var mutableBadIdentity = hostVault.identity
        mutableBadIdentity.vaultKey = Data(repeating: 2, count: 16)
        let badIdentity = mutableBadIdentity
        await #expect(throws: SyncError.malformedMessage) {
            _ = try await Pairing.host(goodInvite, identity: badIdentity, over: ca)
        }
        #expect(ca.sent == 0)

        // Join rejects bad invite secret before handshake.
        await #expect(throws: SyncError.invalidInvite) {
            _ = try await Pairing.join(badSecretInvite, as: joinerInfo, currentVaultID: nil, over: ca)
        }
        #expect(ca.sent == 0)

        // Join rejects a malicious host sending a non-32-byte vaultKey in .welcome.
        let (rHost, rJoin) = await runBoth(
            { ch in
                let secret = SymmetricKey(data: goodInvite.secret)
                let outcome = try await Handshake.respond(over: ch, purpose: .pairing, local: hostInfo.id) { _ throws(SyncError) in secret }
                _ = try await outcome.session.receive() // .request
                try await outcome.session.send(JSONEncoder().encode(Pairing.Message.welcome(name: "Mac", identity: badIdentity)))
                return try JSONDecoder().decode(Pairing.Message.self, from: await outcome.session.receive())
            },
            { ch in
                try await Pairing.join(goodInvite, as: joinerInfo, currentVaultID: nil, over: ch)
            }
        )
        #expect(syncError(rJoin) == .malformedMessage)
        if case let .success(.refuse(reason)) = rHost {
            #expect(reason == .protocolViolation)
        } else {
            Issue.record("Expected joiner to refuse invalid vaultKey with protocolViolation")
        }
    }

    @Test func selfPairingRejectedOnBothJoinAndHost() async throws {
        let hostVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostIdentity = hostVault.identity
        let sameID = UUID()
        let hostInfo = DeviceInfo(id: sameID, name: "Mac")
        let invite = PairingInvite(inviter: hostInfo)

        // Join refuses self-pairing before touching channel.
        let (ca, _) = TestChannel.pair()
        await #expect(throws: SyncError.unexpectedDevice(sameID)) {
            _ = try await Pairing.join(invite, as: hostInfo, currentVaultID: nil, over: ca)
        }
        #expect(ca.sent == 0)

        // Host refuses a raw peer initiating pairing with the host's own device ID.
        let (rHost, rPeer) = await runBoth(
            { ch in
                try await Pairing.host(invite, identity: hostIdentity, over: ch)
            },
            { ch in
                let eph = Curve25519.KeyAgreement.PrivateKey()
                let hello = Handshake.Hello(version: Handshake.version, device: sameID,
                                            ephemeral: eph.publicKey.rawRepresentation)
                try await ch.send(Handshake.encode(hello))
                return try Handshake.decode(Handshake.Reply.self, from: await ch.receive())
            }
        )
        #expect(syncError(rHost) == .unexpectedDevice(sameID))
        if case let .success(.reject(reason)) = rPeer {
            #expect(reason == .unexpectedDevice)
        } else {
            Issue.record("Expected host to reject self-pairing with unexpectedDevice")
        }
    }

    @Test func pairingRejectsInvalidPeerDeviceNames() async throws {
        let hostVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostIdentity = hostVault.identity
        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let invite = PairingInvite(inviter: hostInfo)

        // Joiner sends BiDi name -> Host refuses with protocolViolation.
        let badJoiner = DeviceInfo(id: UUID(), name: "iPhone\u{202E}Fake")
        let (rHost1, rJoin1) = await runBoth(
            { try await Pairing.host(invite, identity: hostIdentity, over: $0) },
            { try await Pairing.join(invite, as: badJoiner, currentVaultID: nil, over: $0) }
        )
        #expect(syncError(rHost1) == .malformedMessage)
        #expect(syncError(rJoin1) == .rejectedByPeer(.protocolViolation))

        // Malicious host sends control-character name in .welcome -> Joiner refuses with protocolViolation.
        let goodJoiner = DeviceInfo(id: UUID(), name: "iPhone")
        let (rHost2, rJoin2) = await runBoth(
            { ch in
                let secret = SymmetricKey(data: invite.secret)
                let outcome = try await Handshake.respond(over: ch, purpose: .pairing, local: hostInfo.id) { _ throws(SyncError) in secret }
                _ = try await outcome.session.receive() // .request
                try await outcome.session.send(JSONEncoder().encode(Pairing.Message.welcome(name: "Mac\u{0007}", identity: hostIdentity)))
                return try JSONDecoder().decode(Pairing.Message.self, from: await outcome.session.receive())
            },
            { try await Pairing.join(invite, as: goodJoiner, currentVaultID: nil, over: $0) }
        )
        #expect(syncError(rJoin2) == .malformedMessage)
        if case let .success(.refuse(reason)) = rHost2 {
            #expect(reason == .protocolViolation)
        } else {
            Issue.record("Expected joiner to refuse invalid host deviceName with protocolViolation")
        }
    }

    @Test func injectableNowControlsExpiryAndPairedAtDeterministically() async throws {
        let hostVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostIdentity = hostVault.identity
        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let joinerInfo = DeviceInfo(id: UUID(), name: "iPhone")

        // Use a historical fixed clock so wall-clock Date() would consider the invite expired.
        let issuedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let pairTime = issuedAt.addingTimeInterval(60)
        let expiredTime = issuedAt.addingTimeInterval(PairingInvite.lifetime)
        let invite = PairingInvite(inviter: hostInfo, now: issuedAt)

        // Pairing succeeds at pairTime and stamps pairedAt == pairTime on both sides.
        let (rHost, rJoin) = await runBoth(
            { try await Pairing.host(invite, identity: hostIdentity, over: $0, now: pairTime) },
            { try await Pairing.join(invite, as: joinerInfo, currentVaultID: nil, over: $0, now: pairTime) }
        )
        let hostDevice = try rHost.get()
        let joinResult = try rJoin.get()
        #expect(hostDevice.pairedAt == pairTime)
        #expect(joinResult.device.pairedAt == pairTime)

        // Host respects injected `now` at exact expiry boundary even if joiner's clock says it's still valid.
        let (rHostExp, rJoinExp) = await runBoth(
            { try await Pairing.host(invite, identity: hostIdentity, over: $0, now: expiredTime) },
            { try await Pairing.join(invite, as: joinerInfo, currentVaultID: nil, over: $0, now: pairTime) }
        )
        #expect(syncError(rHostExp) == .inviteExpired)
        #expect(syncError(rJoinExp) == .rejectedByPeer(.inviteExpired))
    }
}
