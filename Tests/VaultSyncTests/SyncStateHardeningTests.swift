import Foundation
import Synchronization
import Testing
@testable import VaultCore
@testable import VaultSync

// MARK: - Helpers

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

private func makeDevice(
    id: UUID = UUID(),
    name: String = "Device",
    keyLength: Int = SyncState.pairingKeyLength,
    pairedAt: Date = Date(timeIntervalSinceReferenceDate: 1_000)
) -> PairedDevice {
    PairedDevice(
        id: id,
        name: name,
        pairingKey: Data(repeating: 0xAB, count: keyLength),
        pairedAt: pairedAt
    )
}

private func makeSummary(
    peerID: UUID,
    peerWatermark: UInt64,
    peerReset: Bool = false
) -> SyncSummary {
    SyncSummary(
        peerID: peerID,
        recordsSent: 0,
        recordsReceived: 0,
        changedIDs: [],
        passwordChanged: false,
        peerWatermark: peerWatermark,
        peerReset: peerReset
    )
}

/// Raw mirror of `SyncState`'s wire layout for constructing malformed serialized payloads in tests.
private struct RawSyncStatePayload: Encodable {
    var pairedDevices: [UUID: PairedDevice]
    var watermarks: [UUID: UInt64]
}

private final class LoopbackChannel: SyncChannel {
    let inbox = Mailbox()
    private let peer = Mutex<LoopbackChannel?>(nil)

    static func pair() -> (LoopbackChannel, LoopbackChannel) {
        let a = LoopbackChannel(), b = LoopbackChannel()
        a.peer.withLock { $0 = b }
        b.peer.withLock { $0 = a }
        return (a, b)
    }

    func send(_ data: Data) async throws {
        peer.withLock { $0 }?.inbox.put(data)
    }

    func receive() async throws -> Data {
        try await inbox.take()
    }

    func hangUp() {
        peer.withLock { $0 }?.inbox.close()
    }
}

private func runBoth<A: Sendable, B: Sendable>(
    _ a: @escaping @Sendable (LoopbackChannel) async throws -> A,
    _ b: @escaping @Sendable (LoopbackChannel) async throws -> B
) async -> (Result<A, Error>, Result<B, Error>) {
    let (ca, cb) = LoopbackChannel.pair()
    async let ra = Task {
        defer { ca.hangUp() }
        return try await a(ca)
    }.result
    async let rb = Task {
        defer { cb.hangUp() }
        return try await b(cb)
    }.result
    return await (ra, rb)
}

private func syncError<T>(_ result: Result<T, Error>) -> SyncError? {
    if case let .failure(error) = result { return error as? SyncError }
    return nil
}

private func isDataCorrupted(_ error: Error) -> Bool {
    if case DecodingError.dataCorrupted = error { return true }
    return false
}

/// Minimal test peer actor supporting vault restore from a serialized backup.
private actor TestDevice {
    let info: DeviceInfo
    private(set) var vault: UnlockedVault
    private(set) var state = SyncState()

    init(_ name: String, vault: UnlockedVault) {
        self.info = DeviceInfo(id: UUID(), name: name)
        self.vault = vault
    }

    func addPaired(_ device: PairedDevice) throws {
        try state.addValidated(device)
    }

    @discardableResult
    func addCredential(_ title: String, password: String = "secret") -> UUID {
        vault.add(CredentialDraft(title: title, urls: ["https://\(title).example"], username: "user", password: password)).id
    }

    func updateCredential(_ id: UUID, password: String) throws {
        var draft = CredentialDraft(vault[id]!)
        draft.password = password
        try vault.update(id, to: draft)
    }

    func password(for id: UUID) -> String? {
        vault[id]?.password.value
    }

    var sequence: UInt64 { vault.sequence }
    var vaultID: UUID { vault.vaultID }
    var passwordKey: Versioned<PasswordWrappedKey> { vault.passwordKey }

    func serializedVault() throws -> Data {
        try vault.serialized()
    }

    func restoreVault(from data: Data, password: String, restoredState: SyncState) throws {
        vault = try UnlockedVault.open(data, password: password)
        state = restoredState
    }

    func syncAsInitiator(with peerID: UUID, over channel: any SyncChannel) async throws -> SyncSummary {
        let session = try await SecureSession.initiate(
            over: channel,
            as: info.id,
            to: state.pairedDevices[peerID]!
        )
        return try await SyncEngine.sync(vault, over: session, state: state)
    }

    func sync(with peerID: UUID, over channel: any SyncChannel) async throws -> SyncSummary {
        let session = info.id.uuidString < peerID.uuidString
            ? try await SecureSession.initiate(over: channel, as: info.id, to: state.pairedDevices[peerID]!)
            : try await SecureSession.accept(over: channel, as: info.id, pairedDevices: state.pairedDevices)
        let summary = try await SyncEngine.sync(vault, over: session, state: state)
        state.record(summary)
        return summary
    }
}

// MARK: - SyncState Decoding & Wire Compatibility

@Suite struct SyncStateDecodingHardeningTests {
    @Test func wireCompatibleFixtureDecodesRoundTripsAndPrunesOrphanedWatermarks() throws {
        // Pre-existing wire format emitted by synthesized Codable for SyncState.
        let pairedID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let orphanID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let fixtureJSON = """
        {"pairedDevices":["11111111-1111-1111-1111-111111111111",{"id":"11111111-1111-1111-1111-111111111111","name":"Mac","pairedAt":1000,"pairingKey":"q6urq6urq6urq6urq6urq6urq6urq6urq6urq6urq6s="}],"watermarks":["11111111-1111-1111-1111-111111111111",42,"22222222-2222-2222-2222-222222222222",99]}
        """

        let decoded = try JSONDecoder().decode(SyncState.self, from: Data(fixtureJSON.utf8))
        #expect(decoded.pairedDevices.count == 1)
        #expect(decoded.pairedDevices[pairedID]?.id == pairedID)
        #expect(decoded.pairedDevices[pairedID]?.name == "Mac")
        #expect(decoded.pairedDevices[pairedID]?.pairingKey == Data(repeating: 0xAB, count: 32))
        #expect(decoded.pairedDevices[pairedID]?.pairedAt == Date(timeIntervalSinceReferenceDate: 1_000))
        #expect(decoded.watermarks == [pairedID: 42])
        #expect(decoded.watermark(for: pairedID) == 42)
        #expect(decoded.watermark(for: orphanID) == 0)

        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(SyncState.self, from: reencoded)
        #expect(roundTripped == decoded)

        let emptyFixture = Data(#"{"pairedDevices":[],"watermarks":[]}"#.utf8)
        let emptyDecoded = try JSONDecoder().decode(SyncState.self, from: emptyFixture)
        #expect(emptyDecoded == SyncState())
    }

    @Test func decodingRejectsMismatchedMapKey() throws {
        let mapKey = UUID()
        let device = makeDevice(id: UUID(), name: "Mismatched")
        let payload = RawSyncStatePayload(pairedDevices: [mapKey: device], watermarks: [mapKey: 5])
        let data = try JSONEncoder().encode(payload)

        do {
            _ = try JSONDecoder().decode(SyncState.self, from: data)
            Issue.record("Expected DecodingError.dataCorrupted for mismatched map key")
        } catch {
            #expect(isDataCorrupted(error))
        }
    }

    @Test(arguments: [0, 16, 31, 33, 64])
    func decodingRejectsInvalidPairingKeyLength(_ length: Int) throws {
        let device = makeDevice(name: "BadKey", keyLength: length)
        let payload = RawSyncStatePayload(pairedDevices: [device.id: device], watermarks: [device.id: 1])
        let data = try JSONEncoder().encode(payload)

        do {
            _ = try JSONDecoder().decode(SyncState.self, from: data)
            Issue.record("Expected DecodingError.dataCorrupted for key length \(length)")
        } catch {
            #expect(isDataCorrupted(error))
        }
    }

    @Test func decodingEnforcesDeviceNameLengthBoundary() throws {
        let maxValid = makeDevice(name: String(repeating: "a", count: SyncState.maxDeviceNameLength))
        let validData = try JSONEncoder().encode(RawSyncStatePayload(
            pairedDevices: [maxValid.id: maxValid],
            watermarks: [maxValid.id: 3]
        ))
        let decoded = try JSONDecoder().decode(SyncState.self, from: validData)
        #expect(decoded.pairedDevices[maxValid.id]?.name.count == SyncState.maxDeviceNameLength)

        let oversized = makeDevice(name: String(repeating: "a", count: SyncState.maxDeviceNameLength + 1))
        let invalidData = try JSONEncoder().encode(RawSyncStatePayload(
            pairedDevices: [oversized.id: oversized],
            watermarks: [oversized.id: 3]
        ))
        do {
            _ = try JSONDecoder().decode(SyncState.self, from: invalidData)
            Issue.record("Expected DecodingError.dataCorrupted for oversized device name")
        } catch {
            #expect(isDataCorrupted(error))
        }
    }

    @Test func decodingEnforcesMaxPairedDevicesLimit() throws {
        var devices: [UUID: PairedDevice] = [:]
        var watermarks: [UUID: UInt64] = [:]
        for i in 0 ..< SyncState.maxPairedDevices {
            let device = makeDevice(name: "Device-\(i)")
            devices[device.id] = device
            watermarks[device.id] = UInt64(i)
        }
        let validData = try JSONEncoder().encode(RawSyncStatePayload(pairedDevices: devices, watermarks: watermarks))
        let decoded = try JSONDecoder().decode(SyncState.self, from: validData)
        #expect(decoded.pairedDevices.count == SyncState.maxPairedDevices)

        let extra = makeDevice(name: "Device-Overflow")
        devices[extra.id] = extra
        let invalidData = try JSONEncoder().encode(RawSyncStatePayload(pairedDevices: devices, watermarks: watermarks))
        do {
            _ = try JSONDecoder().decode(SyncState.self, from: invalidData)
            Issue.record("Expected DecodingError.dataCorrupted for > \(SyncState.maxPairedDevices) devices")
        } catch {
            #expect(isDataCorrupted(error))
        }
    }
}

// MARK: - SyncState Validation & Atomicity

@Suite struct SyncStateMutationHardeningTests {
    @Test func addValidatedAcceptsValidDeviceAndSetsWatermarkZero() throws {
        var state = SyncState()
        let device = makeDevice(name: String(repeating: "x", count: SyncState.maxDeviceNameLength))
        try state.addValidated(device)
        #expect(state.pairedDevices[device.id] == device)
        #expect(state.watermark(for: device.id) == 0)
    }

    @Test(arguments: [0, 16, 31, 33, 64])
    func addValidatedRejectsInvalidKeyLength(_ length: Int) {
        var state = SyncState()
        let bad = makeDevice(name: "BadKey", keyLength: length)
        #expect(throws: SyncState.StateError.invalidKeyLength(length)) {
            try state.addValidated(bad)
        }
        #expect(state.pairedDevices.isEmpty)
        #expect(state.watermarks.isEmpty)
    }

    @Test func addValidatedRejectsOversizedName() {
        var state = SyncState()
        let bad = makeDevice(name: String(repeating: "n", count: SyncState.maxDeviceNameLength + 1))
        #expect(throws: SyncState.StateError.invalidDeviceName) {
            try state.addValidated(bad)
        }
        #expect(state.pairedDevices.isEmpty)
    }

    @Test func capacityLimitBlocksNewDeviceButAllowsRepairingExisting() throws {
        var state = SyncState()
        var firstID: UUID?
        for i in 0 ..< SyncState.maxPairedDevices {
            let device = makeDevice(name: "Peer-\(i)")
            if firstID == nil { firstID = device.id }
            try state.addValidated(device)
        }
        let targetID = try #require(firstID)
        state.record(makeSummary(peerID: targetID, peerWatermark: 25))
        #expect(state.watermark(for: targetID) == 25)

        let overflow = makeDevice(name: "Peer-65")
        #expect(throws: SyncState.StateError.deviceLimitReached(SyncState.maxPairedDevices)) {
            try state.addValidated(overflow)
        }
        #expect(state.pairedDevices.count == SyncState.maxPairedDevices)
        #expect(state.pairedDevices[overflow.id] == nil)

        // Non-throwing add(_:) also refuses overflow silently.
        state.add(overflow)
        #expect(state.pairedDevices.count == SyncState.maxPairedDevices)
        #expect(state.pairedDevices[overflow.id] == nil)

        // Re-pairing an existing device ID at capacity succeeds and resets watermark to 0.
        let repaired = PairedDevice(
            id: targetID,
            name: "Peer-0-Repaired",
            pairingKey: Data(repeating: 0xCD, count: SyncState.pairingKeyLength),
            pairedAt: Date(timeIntervalSinceReferenceDate: 2_000)
        )
        try state.addValidated(repaired)
        #expect(state.pairedDevices.count == SyncState.maxPairedDevices)
        #expect(state.pairedDevices[targetID] == repaired)
        #expect(state.watermark(for: targetID) == 0)
    }

    @Test func malformedRepairLeavesExistingDeviceAndWatermarkUntouched() throws {
        var state = SyncState()
        let original = makeDevice(name: "Original-Mac")
        try state.addValidated(original)
        state.record(makeSummary(peerID: original.id, peerWatermark: 42))

        // Invalid key length on re-pair via addValidated(_:)
        let badKeyRepair = PairedDevice(
            id: original.id,
            name: "Corrupted-Key",
            pairingKey: Data(repeating: 0xEE, count: 16),
            pairedAt: Date(timeIntervalSinceReferenceDate: 3_000)
        )
        #expect(throws: SyncState.StateError.invalidKeyLength(16)) {
            try state.addValidated(badKeyRepair)
        }
        #expect(state.pairedDevices[original.id] == original)
        #expect(state.watermark(for: original.id) == 42)

        // Oversized name on re-pair via addValidated(_:)
        let badNameRepair = PairedDevice(
            id: original.id,
            name: String(repeating: "z", count: SyncState.maxDeviceNameLength + 1),
            pairingKey: Data(repeating: 0xFF, count: SyncState.pairingKeyLength),
            pairedAt: Date(timeIntervalSinceReferenceDate: 3_000)
        )
        #expect(throws: SyncState.StateError.invalidDeviceName) {
            try state.addValidated(badNameRepair)
        }
        #expect(state.pairedDevices[original.id] == original)
        #expect(state.watermark(for: original.id) == 42)

        // Non-throwing add(_:) delegates to addValidated(_:) and preserves existing state on both failures.
        state.add(badKeyRepair)
        #expect(state.pairedDevices[original.id] == original)
        #expect(state.watermark(for: original.id) == 42)

        state.add(badNameRepair)
        #expect(state.pairedDevices[original.id] == original)
        #expect(state.watermark(for: original.id) == 42)
    }

    @Test func recordEnforcesMonotonicityPeerResetAndPairedMembership() throws {
        var state = SyncState()
        let peer = makeDevice(name: "Phone")
        try state.addValidated(peer)

        // Default SyncSummary init sets peerReset == false.
        let initial = SyncSummary(
            peerID: peer.id,
            recordsSent: 1,
            recordsReceived: 1,
            changedIDs: [],
            passwordChanged: false,
            peerWatermark: 10
        )
        #expect(initial.peerReset == false)
        state.record(initial)
        #expect(state.watermark(for: peer.id) == 10)

        // Regression blocked when peerReset == false.
        state.record(makeSummary(peerID: peer.id, peerWatermark: 4, peerReset: false))
        #expect(state.watermark(for: peer.id) == 10)

        // Advances monotonically.
        state.record(makeSummary(peerID: peer.id, peerWatermark: 15, peerReset: false))
        #expect(state.watermark(for: peer.id) == 15)

        // Resets downwards when peerReset == true.
        state.record(makeSummary(peerID: peer.id, peerWatermark: 50, peerReset: false))
        #expect(state.watermark(for: peer.id) == 50)
        state.record(makeSummary(peerID: peer.id, peerWatermark: 12, peerReset: true))
        #expect(state.watermark(for: peer.id) == 12)

        // Ignores unpaired peer IDs regardless of peerReset.
        let strangerID = UUID()
        state.record(makeSummary(peerID: strangerID, peerWatermark: 77, peerReset: false))
        state.record(makeSummary(peerID: strangerID, peerWatermark: 5, peerReset: true))
        #expect(state.watermarks[strangerID] == nil)
        #expect(state.watermark(for: strangerID) == 0)
    }
}

// MARK: - SyncEngine Watermark & Restore Hardening

@Suite struct SyncEngineWatermarkHardeningTests {
    /// Drives a raw peer over `SecureSession` that reports chosen `end.sequence` and `ack.sequence`.
    private func syncAgainstScriptedPeer(
        peerEndSequence: UInt64,
        peerAckSequence: UInt64
    ) async throws -> Result<SyncSummary, Error> {
        let local = TestDevice("Local", vault: try UnlockedVault.create(password: "pw", kdf: fastKDF()))
        let localID = local.info.id
        let peerID = UUID()
        let key = randomBytes(32)
        let vaultID = await local.vaultID
        let passwordKey = await local.passwordKey

        try await local.addPaired(PairedDevice(id: peerID, name: "Peer", pairingKey: key, pairedAt: Date()))
        let peerDevice = PairedDevice(id: localID, name: "Local", pairingKey: key, pairedAt: Date())

        let (localResult, _) = await runBoth(
            { channel in
                try await local.syncAsInitiator(with: peerID, over: channel)
            },
            { channel in
                let session = try await SecureSession.accept(
                    over: channel,
                    as: peerID,
                    pairedDevices: [localID: peerDevice]
                )
                // Exchange hello
                _ = try await SyncEngine.receive(from: session)
                try await session.send(SyncEngine.encode(.hello(device: peerID, vault: vaultID, pulled: 0)))

                // Send empty end with scripted sequence
                try await session.send(SyncEngine.encode(
                    .end(records: 0, passwordKey: passwordKey, sequence: peerEndSequence)
                ))

                // Drain local records + end
                while true {
                    if case .control(.end) = try await SyncEngine.receive(from: session) {
                        break
                    }
                }

                // Receive local ack, reply with scripted ack
                _ = try await SyncEngine.receive(from: session)
                try await session.send(SyncEngine.encode(.ack(sequence: peerAckSequence)))
            }
        )

        return localResult
    }

    @Test func exactEqualityBoundaryAckEqualsEndIsAccepted() async throws {
        let result = try await syncAgainstScriptedPeer(peerEndSequence: 5, peerAckSequence: 5)
        let summary = try result.get()
        #expect(summary.peerWatermark == 5)
        #expect(summary.peerReset == false)
    }

    @Test(arguments: [UInt64(2), UInt64(4)])
    func dishonestPeerAckBelowEndIsRejected(_ ackSequence: UInt64) async throws {
        let result = try await syncAgainstScriptedPeer(peerEndSequence: 5, peerAckSequence: ackSequence)
        #expect(syncError(result) == .malformedMessage)
    }

    @Test func backupRestoreResyncUpdatesWatermarkDownwardsAndConvergesToZeroRecordSync() async throws {
        let macVault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let phoneVault = UnlockedVault.join(macVault.identity)
        let mac = TestDevice("Mac", vault: macVault)
        let phone = TestDevice("Phone", vault: phoneVault)

        let sharedKey = randomBytes(32)
        try await mac.addPaired(PairedDevice(id: phone.info.id, name: "Phone", pairingKey: sharedKey, pairedAt: Date()))
        try await phone.addPaired(PairedDevice(id: mac.info.id, name: "Mac", pairingKey: sharedKey, pairedAt: Date()))

        // Initial seed and sync so both replicas hold the same baseline record.
        let credID = await mac.addCredential("shared", password: "v0")
        let (macID, phoneID) = (mac.info.id, phone.info.id)

        let (r1m, r1p) = await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )
        _ = try r1m.get()
        _ = try r1p.get()

        // Capture a backup of Phone at this low sequence before subsequent edits.
        let backupData = try await phone.serializedVault()
        let backupState = await phone.state
        let backupSequence = await phone.sequence

        // Edit the same credential several times on Phone so Phone's sequence advances well past backupSequence,
        // then sync to Mac so Mac records a high watermark for Phone.
        for i in 1 ... 8 {
            try await phone.updateCredential(credID, password: "v\(i)")
        }
        let (r2m, r2p) = await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )
        let preRestoreMacSummary = try r2m.get()
        _ = try r2p.get()
        let highWatermark = await mac.state.watermark(for: phoneID)
        #expect(preRestoreMacSummary.peerReset == false)
        #expect(highWatermark > backupSequence + 2)
        #expect(await mac.password(for: credID) == "v8")

        // Restore Phone from the older backup.
        try await phone.restoreVault(from: backupData, password: "pw", restoredState: backupState)
        #expect(await phone.sequence == backupSequence)
        #expect(await phone.password(for: credID) == "v0")

        // Resync after restore: Mac detects peerReset == true and lowers its watermark for Phone.
        let (r3m, r3p) = await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )
        let restoreMacSummary = try r3m.get()
        _ = try r3p.get()

        #expect(restoreMacSummary.peerReset == true)
        #expect(restoreMacSummary.peerWatermark < highWatermark)
        #expect(await mac.state.watermark(for: phoneID) == restoreMacSummary.peerWatermark)
        #expect(await phone.password(for: credID) == "v8")

        // Next sync must converge to 0 records transferred in both directions.
        let (r4m, r4p) = await runBoth(
            { try await mac.sync(with: phoneID, over: $0) },
            { try await phone.sync(with: macID, over: $0) }
        )
        let nextMacSummary = try r4m.get()
        let nextPhoneSummary = try r4p.get()

        #expect(nextMacSummary.recordsSent == 0)
        #expect(nextMacSummary.recordsReceived == 0)
        #expect(nextMacSummary.peerReset == false)
        #expect(nextPhoneSummary.recordsSent == 0)
        #expect(nextPhoneSummary.recordsReceived == 0)
        #expect(nextPhoneSummary.peerReset == false)
    }
}
