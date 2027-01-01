import Foundation
import VaultCore

/// What the app persists between syncs (e.g. in the Keychain, since it holds pairing keys).
public struct SyncState: Codable, Equatable, Sendable {
    public static let pairingKeyLength = 32
    public static let maxPairedDevices = 64
    public static let maxDeviceNameLength = 256

    public enum StateError: Error, Equatable, Sendable {
        case invalidKeyLength(Int)
        case deviceLimitReached(Int)
        case invalidDeviceName
    }

    public private(set) var pairedDevices: [UUID: PairedDevice] = [:]
    /// Per paired device: the value of its `UnlockedVault.sequence` up to which this device holds all its changes.
    public private(set) var watermarks: [UUID: UInt64] = [:]

    private enum CodingKeys: String, CodingKey {
        case pairedDevices, watermarks
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawDevices = try container.decode([UUID: PairedDevice].self, forKey: .pairedDevices)
        let rawWatermarks = try container.decode([UUID: UInt64].self, forKey: .watermarks)

        guard rawDevices.count <= Self.maxPairedDevices else {
            throw DecodingError.dataCorruptedError(
                forKey: .pairedDevices,
                in: container,
                debugDescription: "Paired device count \(rawDevices.count) exceeds maximum of \(Self.maxPairedDevices)."
            )
        }

        for (key, device) in rawDevices {
            guard key == device.id else {
                throw DecodingError.dataCorruptedError(
                    forKey: .pairedDevices,
                    in: container,
                    debugDescription: "Paired device key \(key) does not match device id \(device.id)."
                )
            }
            guard device.pairingKey.count == Self.pairingKeyLength else {
                throw DecodingError.dataCorruptedError(
                    forKey: .pairedDevices,
                    in: container,
                    debugDescription: "Pairing key length \(device.pairingKey.count) does not equal \(Self.pairingKeyLength)."
                )
            }
            guard device.name.count <= Self.maxDeviceNameLength else {
                throw DecodingError.dataCorruptedError(
                    forKey: .pairedDevices,
                    in: container,
                    debugDescription: "Device name length \(device.name.count) exceeds maximum of \(Self.maxDeviceNameLength)."
                )
            }
        }

        pairedDevices = rawDevices
        watermarks = rawWatermarks.filter { rawDevices[$0.key] != nil }
    }

    /// Validates and adds or re-pairs a device atomically. Re-pairing restarts from a full exchange.
    public mutating func addValidated(_ device: PairedDevice) throws(StateError) {
        guard device.pairingKey.count == Self.pairingKeyLength else {
            throw .invalidKeyLength(device.pairingKey.count)
        }
        guard device.name.count <= Self.maxDeviceNameLength else {
            throw .invalidDeviceName
        }
        guard pairedDevices[device.id] != nil || pairedDevices.count < Self.maxPairedDevices else {
            throw .deviceLimitReached(Self.maxPairedDevices)
        }
        pairedDevices[device.id] = device
        watermarks[device.id] = 0
    }

    /// Adds or re-pairs a device. Re-pairing restarts from a full exchange.
    /// Invalid devices are ignored without modifying existing state.
    public mutating func add(_ device: PairedDevice) {
        _ = try? addValidated(device)
    }

    public mutating func remove(_ deviceID: UUID) {
        pairedDevices[deviceID] = nil
        watermarks[deviceID] = nil
    }

    /// Forgets what was pulled from every device, so that the next syncs pull everything again.
    public mutating func resetWatermarks() {
        watermarks = [:]
    }

    public func watermark(for deviceID: UUID) -> UInt64 { watermarks[deviceID] ?? 0 }

    /// Stores the peer's watermark from a completed sync. Ignored for a device unpaired in the meantime.
    public mutating func record(_ summary: SyncSummary) {
        guard pairedDevices[summary.peerID] != nil else { return }
        let current = watermarks[summary.peerID] ?? 0
        watermarks[summary.peerID] = summary.peerReset ? summary.peerWatermark : max(current, summary.peerWatermark)
    }
}

public struct SyncSummary: Equatable, Sendable {
    public var peerID: UUID
    public var recordsSent: Int
    public var recordsReceived: Int
    /// Records whose local state changed by merging what the peer sent.
    public var changedIDs: Set<UUID>
    /// The peer's master-password wrapping replaced the local one.
    public var passwordChanged: Bool
    /// Pass to `SyncState.record` so the next sync with this peer pulls only newer changes.
    public var peerWatermark: UInt64
    /// True when the peer's pre-merge sequence was lower than our stored watermark (e.g., backup restore).
    public var peerReset: Bool = false

    public init(
        peerID: UUID,
        recordsSent: Int,
        recordsReceived: Int,
        changedIDs: Set<UUID>,
        passwordChanged: Bool,
        peerWatermark: UInt64,
        peerReset: Bool = false
    ) {
        self.peerID = peerID
        self.recordsSent = recordsSent
        self.recordsReceived = recordsReceived
        self.changedIDs = changedIDs
        self.passwordChanged = passwordChanged
        self.peerWatermark = peerWatermark
        self.peerReset = peerReset
    }
}

/// One bidirectional incremental sync over an authenticated session. Both devices run `sync` at the same time.
///
/// Wire exchange (each side sends, in order): `hello` {device, vault, sequence I last pulled from you};
/// the record batches of `changes(since:)` that the peer asked for; `end` {record count, passwordKey, sequence};
/// after merging and saving, `ack` {the sequence the peer may resume from}. A vault id mismatch aborts on both sides.
///
/// `ack` is the post-merge sequence when nothing else touched the vault during the sync, because records merged
/// from the peer equal what the peer computes from our batch (merge is commutative), so echoing them back is
/// pointless. If the vault changed in between (a user edit, another sync) it is the pre-sync sequence, so those
/// changes still reach the peer next time. It is fixed before the save, which can itself pick up changes another
/// process wrote to the file: the peer was not sent those.
///
/// The save comes before the `ack` and before the caller can record the peer's watermark. A device that quits right
/// after either of them therefore still has what it received, and never reuses a sequence number the peer was told.
///
/// Concurrency: `UnlockedVault` is not Sendable, so `sync` runs on the caller's actor (`isolation` defaults to
/// `#isolation`, e.g. the MainActor that owns the vault). Vault reads and the merge happen synchronously on that
/// actor; only encoded bytes cross to the session.
public enum SyncEngine {
    /// Default size of one record batch; a single record larger than this still goes alone in its own frame.
    public static let defaultBatchSize = 256 * 1024

    enum Control: Codable {
        case hello(device: UUID, vault: UUID, pulled: UInt64)
        case end(records: Int, passwordKey: Versioned<PasswordWrappedKey>, sequence: UInt64)
        case ack(sequence: UInt64)
        case abort(RejectReason)
    }

    enum Message {
        case control(Control)
        case records([Credential])
    }

    static let controlTag: UInt8 = 0
    static let recordsTag: UInt8 = 1

    /// `save` writes the vault to disk. It is called whenever the vault has unsaved changes after merging, also if
    /// this sync brought nothing new: an earlier one may have been interrupted, or its save may have failed. If it
    /// throws, the sync ends without an acknowledgement.
    public static func sync(_ vault: UnlockedVault, over session: SecureSession, state: SyncState,
                            batchSize: Int = defaultBatchSize,
                            isolation: isolated (any Actor)? = #isolation,
                            save: () throws -> Void) async throws -> SyncSummary {
        let peer = session.peerDeviceID
        let localPulled = state.watermark(for: peer)
        try await session.send(encode(.hello(device: session.localDeviceID, vault: vault.vaultID,
                                             pulled: localPulled)))
        guard case let .hello(peerDevice, peerVault, pulled) = try await receiveControl(from: session) else {
            throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
        }
        guard peerDevice == peer else {
            throw try await abort(session, .unexpectedDevice, SyncError.unexpectedDevice(peerDevice))
        }
        guard peerVault == vault.vaultID else { throw try await abort(session, .vaultMismatch, SyncError.vaultMismatch) }

        let sentSequence = vault.sequence
        // A peer ahead of us means this vault was restored from an older copy; resend everything.
        let outgoing = vault.changes(since: pulled <= sentSequence ? pulled : 0)
        var frames = try batches(outgoing, limit: batchSize)
        frames.append(try encode(.end(records: outgoing.count, passwordKey: vault.passwordKey, sequence: sentSequence)))

        async let sent: Void = send(frames, over: session)
        var received: [Credential] = []
        let peerPasswordKey: Versioned<PasswordWrappedKey>
        let peerSentSequence: UInt64
        receiving: while true {
            switch try await receive(from: session) {
            case let .records(batch):
                received += batch
            case let .control(.end(count, passwordKey, peerSequence)):
                guard count == received.count else {
                    throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
                }
                peerPasswordKey = passwordKey
                peerSentSequence = peerSequence
                break receiving
            case let .control(.abort(reason)):
                throw SyncError.rejectedByPeer(reason)
            case .control:
                throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
            }
        }
        try await sent

        let beforeMerge = vault.sequence
        let changed = vault.merge(received)
        let passwordChanged = vault.mergePasswordKey(peerPasswordKey)
        let resumeFrom = beforeMerge == sentSequence ? vault.sequence : sentSequence
        if vault.hasUnsavedChanges { try save() }
        try await session.send(encode(.ack(sequence: resumeFrom)))
        switch try await receiveControl(from: session) {
        case let .ack(peerWatermark):
            guard peerWatermark >= peerSentSequence else { throw SyncError.malformedMessage }
            return SyncSummary(peerID: peer, recordsSent: outgoing.count, recordsReceived: received.count,
                               changedIDs: changed, passwordChanged: passwordChanged, peerWatermark: peerWatermark,
                               peerReset: peerSentSequence < localPulled)
        case let .abort(reason):
            throw SyncError.rejectedByPeer(reason)
        default:
            throw SyncError.malformedMessage
        }
    }

    private static func send(_ frames: [Data], over session: SecureSession) async throws {
        for frame in frames { try await session.send(frame) }
    }

    /// Tells the peer why we stop, then returns `error` for the caller to throw.
    private static func abort(_ session: SecureSession, _ reason: RejectReason, _ error: SyncError) async throws -> SyncError {
        try await session.send(encode(.abort(reason)))
        return error
    }

    /// Splits records into `[recordsTag] + JSON array` payloads of at most `limit` bytes where possible.
    static func batches(_ records: [Credential], limit: Int) throws -> [Data] {
        let encoder = JSONEncoder()
        var frames: [Data] = []
        var current = Data([recordsTag, UInt8(ascii: "[")])
        var count = 0
        func flush() {
            guard count > 0 else { return }
            current.append(UInt8(ascii: "]"))
            frames.append(current)
            current = Data([recordsTag, UInt8(ascii: "[")])
            count = 0
        }
        for record in records {
            let json = try encoder.encode(record)
            // +2: the separating comma and the closing bracket.
            if count > 0, current.count + json.count + 2 > limit { flush() }
            if count > 0 { current.append(UInt8(ascii: ",")) }
            current.append(json)
            count += 1
        }
        flush()
        return frames
    }

    static func encode(_ control: Control) throws -> Data {
        var data = Data([controlTag])
        data.append(try JSONEncoder().encode(control))
        return data
    }

    static func receive(from session: SecureSession) async throws -> Message {
        let data = try await session.receive()
        do {
            switch data.first {
            case controlTag: return .control(try JSONDecoder().decode(Control.self, from: data.dropFirst()))
            case recordsTag: return .records(try JSONDecoder().decode([Credential].self, from: data.dropFirst()))
            default: throw SyncError.malformedMessage
            }
        } catch {
            throw SyncError.malformedMessage
        }
    }

    private static func receiveControl(from session: SecureSession) async throws -> Control {
        guard case let .control(control) = try await receive(from: session) else { throw SyncError.malformedMessage }
        return control
    }
}
