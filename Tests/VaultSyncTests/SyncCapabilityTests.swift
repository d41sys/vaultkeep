import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private final class MemoryChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<MemoryChannel?>(nil)

    static func pair() -> (MemoryChannel, MemoryChannel) {
        let a = MemoryChannel(), b = MemoryChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    func send(_ data: Data) async throws { peer.withLock { $0 }?.inbox.put(data) }
    func receive() async throws -> Data { try await inbox.take() }
    func hangUp() { peer.withLock { $0 }?.inbox.close() }
}

private actor SyncPeer {
    let info: DeviceInfo
    private(set) var vault: UnlockedVault?
    private(set) var state = SyncState()

    init(_ name: String, password: String? = "pw") throws {
        info = DeviceInfo(id: UUID(), name: name)
        vault = try password.map { try UnlockedVault.create(password: $0, kdf: fastKDF()) }
    }

    @discardableResult
    func add(_ draft: CredentialDraft) -> Credential {
        vault!.add(draft)
    }

    func delete(_ id: UUID) throws {
        try vault!.delete(id)
    }

    func passkeys(forRP rpID: String) -> [Credential] {
        vault?.passkeys(forRelyingParty: rpID) ?? []
    }

    func allRecords() -> [Credential] {
        vault!.changes(since: 0)
    }

    func invite() -> PairingInvite { PairingInvite(inviter: info) }

    func host(_ invite: PairingInvite, over channel: any SyncChannel) async throws -> PairedDevice {
        let paired = try await Pairing.host(invite, identity: vault!.identity, over: channel)
        state.add(paired)
        return paired
    }

    func join(_ encoded: String, over channel: any SyncChannel) async throws -> PairedDevice {
        let result = try await Pairing.join(PairingInvite(scanned: encoded), as: info, currentVaultID: vault?.vaultID, over: channel)
        if vault == nil { vault = UnlockedVault.join(result.identity) }
        state.add(result.device)
        return result.device
    }

    func sync(with peer: UUID, over channel: any SyncChannel) async throws -> SyncSummary {
        let session = info.id.uuidString < peer.uuidString
            ? try await SecureSession.initiate(over: channel, as: info.id, to: state.pairedDevices[peer]!)
            : try await SecureSession.accept(over: channel, as: info.id, pairedDevices: state.pairedDevices)
        let summary = try await SyncEngine.sync(vault!, over: session, state: state)
        state.record(summary)
        return summary
    }
}

private func pair(_ host: SyncPeer, _ joiner: SyncPeer) async throws {
    let invite = await host.invite()
    let (ca, cb) = MemoryChannel.pair()
    async let h = { () async throws in
        defer { ca.hangUp() }
        return try await host.host(invite, over: ca)
    }()
    async let j = { () async throws in
        defer { cb.hangUp() }
        return try await joiner.join(invite.encoded, over: cb)
    }()
    _ = try await (h, j)
}

private func sync(_ a: SyncPeer, _ b: SyncPeer) async throws -> (SyncSummary, SyncSummary) {
    let (ia, ib) = (a.info.id, b.info.id)
    let (ca, cb) = MemoryChannel.pair()
    async let ra = { () async throws in
        defer { ca.hangUp() }
        return try await a.sync(with: ib, over: ca)
    }()
    async let rb = { () async throws in
        defer { cb.hangUp() }
        return try await b.sync(with: ia, over: cb)
    }()
    return try await (ra, rb)
}

/// Wire shape of `SyncEngine.Control` prior to adding `capabilities` to `.hello`.
private enum LegacyControl: Codable, Equatable {
    case hello(device: UUID, vault: UUID, pulled: UInt64)
    case end(records: Int, passwordKey: Versioned<PasswordWrappedKey>, sequence: UInt64)
    case ack(sequence: UInt64)
    case abort(RejectReason)
}

@Suite struct SyncCapabilityTests {
    @Test func helloControlIsBidirectionallyWireCompatible() throws {
        let deviceID = UUID()
        let vaultID = UUID()

        // OLD -> NEW: legacy hello without `capabilities` decodes with capabilities == nil.
        let legacyEncoded = try JSONEncoder().encode(LegacyControl.hello(device: deviceID, vault: vaultID, pulled: 42))
        let decodedByNew = try JSONDecoder().decode(SyncEngine.Control.self, from: legacyEncoded)
        guard case let .hello(d1, v1, p1, caps1) = decodedByNew else {
            Issue.record("Expected .hello from legacy payload")
            return
        }
        #expect(d1 == deviceID)
        #expect(v1 == vaultID)
        #expect(p1 == 42)
        #expect(caps1 == nil)

        // NEW -> OLD: new hello advertising `["passkeys-v1"]` decodes cleanly on legacy peer.
        let newEncoded = try JSONEncoder().encode(
            SyncEngine.Control.hello(device: deviceID, vault: vaultID, pulled: 42, capabilities: SyncEngine.capabilities)
        )
        let decodedByLegacy = try JSONDecoder().decode(LegacyControl.self, from: newEncoded)
        #expect(decodedByLegacy == .hello(device: deviceID, vault: vaultID, pulled: 42))
    }

    @Test func passkeySyncsBetweenPairedDevicesAndReceivingPeerSignsValidAssertion() async throws {
        let mac = try SyncPeer("Mac")
        let phone = try SyncPeer("iPhone", password: nil)
        try await pair(mac, phone)

        let rpID = "passkeys.example"
        let regChallengeHash = Data(SHA256.hash(data: Data("registration-client-data".utf8)))
        let (createdPasskey, _) = try WebAuthn.createPasskey(
            relyingPartyID: rpID,
            userHandle: Data("user-handle-99".utf8),
            userName: "alice@passkeys.example",
            userDisplayName: "Alice",
            clientDataHash: regChallengeHash
        )
        let registeredPublicKey = try WebAuthn.publicKey(for: createdPasskey)

        let added = await mac.add(CredentialDraft(
            title: rpID,
            urls: ["https://\(rpID)"],
            username: "alice@passkeys.example",
            passkey: createdPasskey
        ))

        let (macSummary, phoneSummary) = try await sync(mac, phone)
        #expect(macSummary.peerCapabilities.contains("passkeys-v1"))
        #expect(phoneSummary.peerCapabilities.contains("passkeys-v1"))
        #expect(phoneSummary.recordsReceived == 1)
        #expect(phoneSummary.changedIDs == [added.id])

        // Receiving peer finds the synced passkey and signs a fresh WebAuthn assertion.
        let syncedCredentials = await phone.passkeys(forRP: rpID)
        #expect(syncedCredentials.count == 1)
        let syncedPasskey = try #require(syncedCredentials.first?.passkey.value)
        #expect(syncedPasskey == createdPasskey)

        let assertionHash = Data(SHA256.hash(data: Data("assertion-client-data".utf8)))
        let assertion = try WebAuthn.signAssertion(passkey: syncedPasskey, clientDataHash: assertionHash)
        let derSignature = try P256.Signing.ECDSASignature(derRepresentation: assertion.signature)
        #expect(registeredPublicKey.isValidSignature(derSignature, for: assertion.authenticatorData + assertionHash))

        // Deleting the passkey on Mac wipes its private key in the synced tombstone on iPhone.
        try await mac.delete(added.id)
        _ = try await sync(mac, phone)
        #expect(await phone.passkeys(forRP: rpID).isEmpty)
        let phoneRecords = await phone.allRecords()
        #expect(phoneRecords.count == 1)
        #expect(phoneRecords[0].deleted.value)
        #expect(phoneRecords[0].passkey.value == nil)
    }
}
