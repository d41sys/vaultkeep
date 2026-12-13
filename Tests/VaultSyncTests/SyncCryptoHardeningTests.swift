import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: Data(repeating: 0x42, count: 16))
}

private final class PipeChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<PipeChannel?>(nil)
    private let failNextSend = Mutex(false)
    private let failNextReceive = Mutex(false)

    static func pair() -> (PipeChannel, PipeChannel) {
        let a = PipeChannel(), b = PipeChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    func setFailNextSend(_ value: Bool) { failNextSend.withLock { $0 = value } }
    func setFailNextReceive(_ value: Bool) { failNextReceive.withLock { $0 = value } }

    func send(_ data: Data) async throws {
        let shouldFail = failNextSend.withLock { flag -> Bool in
            let current = flag
            flag = false
            return current
        }
        if shouldFail { throw SyncError.channelClosed }
        peer.withLock { $0 }?.inbox.put(data)
    }

    func receive() async throws -> Data {
        let shouldFail = failNextReceive.withLock { flag -> Bool in
            let current = flag
            flag = false
            return current
        }
        if shouldFail { throw SyncError.channelClosed }
        return try await inbox.take()
    }

    func hangUp() { peer.withLock { $0 }?.inbox.close() }
}

private func makeSessions(
    key: Data = SymmetricKey(size: .bits256).rawData
) async throws -> (SecureSession, SecureSession, PipeChannel, PipeChannel) {
    let a = UUID(), b = UUID()
    let (ca, cb) = PipeChannel.pair()
    async let sa = SecureSession.initiate(over: ca, as: a, to: PairedDevice(id: b, name: "b", pairingKey: key, pairedAt: Date()))
    async let sb = SecureSession.accept(over: cb, as: b,
                                        pairedDevices: [a: PairedDevice(id: a, name: "a", pairingKey: key, pairedAt: Date())])
    return (try await sa, try await sb, ca, cb)
}

@Suite struct SyncCryptoHardeningTests {
    @Test func pairingHostRejectsInvalidVaultKeyLengths() async throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let invite = PairingInvite(inviter: hostInfo)

        for badLength in [0, 16, 31, 33, 64] {
            var badIdentity = vault.identity
            badIdentity.vaultKey = Data(repeating: 0xAA, count: badLength)
            let (ca, _) = PipeChannel.pair()
            await #expect(throws: SyncError.malformedMessage) {
                _ = try await Pairing.host(invite, identity: badIdentity, over: ca)
            }
        }
    }

    @Test func pairingJoinRejectsInvalidVaultKeyLengthFromPeer() async throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let joinerInfo = DeviceInfo(id: UUID(), name: "iPhone")
        let invite = PairingInvite(inviter: hostInfo)

        var badIdentity = vault.identity
        badIdentity.vaultKey = Data(repeating: 0xBB, count: 16)

        let (hostChannel, joinerChannel) = PipeChannel.pair()
        async let fakeHost: Void = {
            defer { hostChannel.hangUp() }
            let secret = SymmetricKey(data: invite.secret)
            let outcome = try await Handshake.respond(over: hostChannel, purpose: .pairing, local: hostInfo.id) { _ in secret }
            let session = outcome.session
            _ = try await session.receive() // .request
            let welcome = try JSONEncoder().encode(Pairing.Message.welcome(name: hostInfo.name, identity: badIdentity))
            try await session.send(welcome)
            let reply = try JSONDecoder().decode(Pairing.Message.self, from: await session.receive())
            guard case .refuse(.protocolViolation) = reply else {
                Issue.record("expected joiner to refuse malformed vault key with protocolViolation")
                return
            }
        }()

        let joinTask = Task {
            defer { joinerChannel.hangUp() }
            return try await Pairing.join(invite, as: joinerInfo, currentVaultID: nil, over: joinerChannel)
        }

        try await fakeHost
        await #expect(throws: SyncError.malformedMessage) {
            _ = try await joinTask.value
        }
    }

    @Test func secureSessionFrameTooLargeOnSendDoesNotLatchFailure() async throws {
        let (a, b, _, _) = try await makeSessions()
        await #expect(throws: SyncError.frameTooLarge) {
            try await a.send(Data(count: SecureSession.maxPayloadSize + 1))
        }
        // Pre-increment rejection must leave the session usable.
        let message = Data("still-healthy".utf8)
        try await a.send(message)
        #expect(try await b.receive() == message)
    }

    @Test func secureSessionLatchesFailureOnSendTransportError() async throws {
        let (a, _, ca, _) = try await makeSessions()
        ca.setFailNextSend(true)
        await #expect(throws: SyncError.channelClosed) {
            try await a.send(Data("first".utf8))
        }
        // Subsequent send must be refused even though the channel would succeed now.
        await #expect(throws: SyncError.authenticationFailed) {
            try await a.send(Data("second".utf8))
        }
        // Receive on the same failed session must also refuse.
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await a.receive()
        }
    }

    @Test func secureSessionLatchesFailureOnReceiveTransportError() async throws {
        let (a, b, _, cb) = try await makeSessions()
        cb.setFailNextReceive(true)
        await #expect(throws: SyncError.channelClosed) {
            _ = try await b.receive()
        }
        // Subsequent send/receive must remain latched failed even if peer sends a valid frame.
        try await a.send(Data("later".utf8))
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await b.receive()
        }
        await #expect(throws: SyncError.authenticationFailed) {
            try await b.send(Data("reply".utf8))
        }
    }

    @Test func secureSessionLatchesOnSendAndReceiveCounterExhaustion() async throws {
        let keyA = SymmetricKey(size: .bits256)
        let keyB = SymmetricKey(size: .bits256)
        let (ca, cb) = PipeChannel.pair()

        let exhaustedSender = SecureSession(channel: ca, local: UUID(), peer: UUID(),
                                            sendKey: keyA, receiveKey: keyB,
                                            sendCounter: .max, receiveCounter: 0)
        await #expect(throws: SyncError.authenticationFailed) {
            try await exhaustedSender.send(Data("overflow".utf8))
        }
        // Stays failed.
        await #expect(throws: SyncError.authenticationFailed) {
            try await exhaustedSender.send(Data("again".utf8))
        }

        let exhaustedReceiver = SecureSession(channel: cb, local: UUID(), peer: UUID(),
                                              sendKey: keyB, receiveKey: keyA,
                                              sendCounter: 0, receiveCounter: .max)
        await #expect(throws: SyncError.authenticationFailed) {
            _ = try await exhaustedReceiver.receive()
        }
        await #expect(throws: SyncError.authenticationFailed) {
            try await exhaustedReceiver.send(Data("after-receive-exhaustion".utf8))
        }
    }

    @Test func pairingAndSyncRoundTripRegressionPasses() async throws {
        let hostVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        hostVault.add(CredentialDraft(title: "VaultKeep", urls: ["https://vaultkeep.example"],
                                      username: "user", password: "secret-password"))
        let hostIdentity = hostVault.identity

        let hostInfo = DeviceInfo(id: UUID(), name: "Mac")
        let joinerInfo = DeviceInfo(id: UUID(), name: "iPhone")
        let invite = PairingInvite(inviter: hostInfo)

        let (pHost, pJoiner) = PipeChannel.pair()
        async let hosted = {
            defer { pHost.hangUp() }
            return try await Pairing.host(invite, identity: hostIdentity, over: pHost)
        }()
        async let joined = {
            defer { pJoiner.hangUp() }
            return try await Pairing.join(PairingInvite(scanned: invite.encoded), as: joinerInfo,
                                          currentVaultID: nil, over: pJoiner)
        }()
        let (pairedJoiner, joinResult) = try await (hosted, joined)
        #expect(joinResult.identity.vaultKey.count == 32)
        #expect(pairedJoiner.pairingKey == joinResult.device.pairingKey)

        var mutableHostState = SyncState()
        mutableHostState.add(pairedJoiner)
        let hostState = mutableHostState
        var mutableJoinerState = SyncState()
        mutableJoinerState.add(joinResult.device)
        let joinerState = mutableJoinerState

        let (sHost, sJoiner) = PipeChannel.pair()
        async let hostSync = {
            defer { sHost.hangUp() }
            let session = try await SecureSession.accept(over: sHost, as: hostInfo.id,
                                                         pairedDevices: hostState.pairedDevices)
            return try await SyncEngine.sync(hostVault, over: session, state: hostState)
        }()
        async let joinerSync: (SyncSummary, [String]) = {
            defer { sJoiner.hangUp() }
            let joinerVault = UnlockedVault.join(joinResult.identity)
            let session = try await SecureSession.initiate(over: sJoiner, as: joinerInfo.id,
                                                           to: joinResult.device)
            let summary = try await SyncEngine.sync(joinerVault, over: session, state: joinerState)
            return (summary, joinerVault.credentials.map(\.title.value))
        }()

        let (_, (joinerSummary, titles)) = try await (hostSync, joinerSync)
        #expect(joinerSummary.recordsReceived == 1)
        #expect(titles == ["VaultKeep"])
    }
}
