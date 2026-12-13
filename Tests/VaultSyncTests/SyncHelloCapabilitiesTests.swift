import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private final class CapMemoryChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<CapMemoryChannel?>(nil)

    static func pair() -> (CapMemoryChannel, CapMemoryChannel) {
        let a = CapMemoryChannel(), b = CapMemoryChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    func send(_ data: Data) async throws {
        peer.withLock { $0 }?.inbox.put(data)
    }

    func receive() async throws -> Data { try await inbox.take() }

    func hangUp() { peer.withLock { $0 }?.inbox.close() }
}

private func runBoth<A: Sendable, B: Sendable>(
    _ a: @escaping @Sendable (CapMemoryChannel) async throws -> A,
    _ b: @escaping @Sendable (CapMemoryChannel) async throws -> B
) async throws -> (A, B) {
    let (ca, cb) = CapMemoryChannel.pair()
    async let ra: A = {
        defer { ca.hangUp() }
        return try await a(ca)
    }()
    async let rb: B = {
        defer { cb.hangUp() }
        return try await b(cb)
    }()
    return try await (ra, rb)
}

private actor CapDevice {
    let info: DeviceInfo
    private(set) var vault: UnlockedVault?
    private(set) var state = SyncState()

    init(_ name: String, password: String? = "pw") throws {
        info = DeviceInfo(id: UUID(), name: name)
        vault = try password.map { try UnlockedVault.create(password: $0, kdf: fastKDF()) }
    }

    @discardableResult
    func add(_ draft: CredentialDraft) -> UUID {
        vault!.add(draft).id
    }

    func update(_ id: UUID, _ mutate: @Sendable (inout CredentialDraft) -> Void) throws {
        var draft = CredentialDraft(vault![id]!)
        mutate(&draft)
        try vault!.update(id, to: draft)
    }

    func delete(_ id: UUID) throws { try vault!.delete(id) }
    func credential(_ id: UUID) -> Credential? { vault?[id] }
    func allRecords() -> [Credential] { vault!.changes(since: 0).sorted { $0.id.uuidString < $1.id.uuidString } }

    func invite() -> PairingInvite { PairingInvite(inviter: info) }

    func host(_ invite: PairingInvite, over channel: any SyncChannel) async throws -> PairedDevice {
        let paired = try await Pairing.host(invite, identity: vault!.identity, over: channel)
        state.add(paired)
        return paired
    }

    func join(_ scanned: String, over channel: any SyncChannel) async throws -> PairedDevice {
        let result = try await Pairing.join(
            PairingInvite(scanned: scanned),
            as: info,
            currentVaultID: vault?.vaultID,
            over: channel
        )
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

@Suite struct SyncHelloCapabilitiesTests {
    @Test func legacyAndModernControlHelloAreBidirectionallyCompatible() throws {
        let deviceID = UUID()
        let vaultID = UUID()

        // 1. Literal legacy v1 JSON lacking "capabilities" decodes cleanly with nil capabilities.
        let legacyJSON = """
        {"hello":{"device":"\(deviceID.uuidString)","vault":"\(vaultID.uuidString)","pulled":7}}
        """
        let decodedLegacy = try JSONDecoder().decode(SyncEngine.Control.self, from: Data(legacyJSON.utf8))
        guard case let .hello(d, v, pulled, capabilities) = decodedLegacy else {
            Issue.record("Expected .hello control message")
            return
        }
        #expect(d == deviceID)
        #expect(v == vaultID)
        #expect(pulled == 7)
        #expect(capabilities == nil)

        // 2. Modern .hello with capabilities encodes cleanly and decodes into both modern and legacy shapes.
        let modern = SyncEngine.Control.hello(
            device: deviceID,
            vault: vaultID,
            pulled: 12,
            capabilities: SyncEngine.supportedCapabilities
        )
        let wireData = try JSONEncoder().encode(modern)
        let decodedModern = try JSONDecoder().decode(SyncEngine.Control.self, from: wireData)
        #expect(decodedModern == modern)

        // Simulate a legacy v1 decoder that only knows device/vault/pulled.
        enum LegacyControl: Decodable, Equatable {
            case hello(device: UUID, vault: UUID, pulled: UInt64)
        }
        let decodedByLegacyPeer = try JSONDecoder().decode(LegacyControl.self, from: wireData)
        #expect(decodedByLegacyPeer == .hello(device: deviceID, vault: vaultID, pulled: 12))
    }

    @Test func twoDeviceSyncAdvertisesCapabilitiesAndTransfersStructuredItemsAndTombstones() async throws {
        let mac = try CapDevice("Mac")
        let phone = try CapDevice("iPhone", password: nil)

        let invite = await mac.invite()
        _ = try await runBoth({ try await mac.host(invite, over: $0) }, { try await phone.join(invite.encoded, over: $0) })

        let expiry = Date(timeIntervalSince1970: 1_900_000_555.75)
        let wifiID = await mac.add(CredentialDraft(
            title: "Studio Wi-Fi",
            password: "wifi-secret-password",
            kind: .wifi,
            wifi: WiFiDetails(ssid: "Studio-5G", security: .wpa, hidden: true)
        ))
        let cardID = await mac.add(CredentialDraft(
            title: "Travel Card",
            kind: .card,
            expiresAt: expiry,
            card: CardDetails(
                cardholderName: "Sam Taylor",
                number: "4111222233334444",
                expiryMonth: 5,
                expiryYear: 2028,
                cvv: "456",
                brand: "Visa"
            )
        ))

        let (macID, phoneID) = (mac.info.id, phone.info.id)
        let (macSummary, phoneSummary) = try await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )

        #expect(macSummary.peerCapabilities.contains("item-kinds-v1"))
        #expect(phoneSummary.peerCapabilities.contains("item-kinds-v1"))

        let syncedWifi = await phone.credential(wifiID)
        #expect(syncedWifi?.kind.value == .wifi)
        #expect(syncedWifi?.wifi.value == WiFiDetails(ssid: "Studio-5G", security: .wpa, hidden: true))
        #expect(syncedWifi?.password.value == "wifi-secret-password")

        let syncedCard = await phone.credential(cardID)
        #expect(syncedCard?.kind.value == .card)
        #expect(syncedCard?.expiresAt.value == Date(timeIntervalSince1970: 1_900_000_555))
        #expect(syncedCard?.card.value?.number == "4111222233334444")
        #expect(syncedCard?.card.value?.cvv == "456")

        // Delete the card on phone while mac edits it concurrently -> synced tombstone wipes all structured fields.
        try await mac.update(cardID) { draft in
            draft.card?.cvv = "999"
        }
        try await phone.delete(cardID)

        _ = try await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )

        let macRecords = await mac.allRecords()
        let phoneRecords = await phone.allRecords()
        #expect(macRecords == phoneRecords)

        let macTombstone = try #require(macRecords.first { $0.id == cardID })
        #expect(macTombstone.deleted.value)
        #expect(macTombstone.kind.value == .login)
        #expect(macTombstone.expiresAt.value == nil)
        #expect(macTombstone.card.value == nil)
        #expect(macTombstone.wifi.value == nil)
        #expect(macTombstone.identity.value == nil)
        #expect(macTombstone.bankAccount.value == nil)
        #expect(macTombstone.password.value.isEmpty)
    }
}
