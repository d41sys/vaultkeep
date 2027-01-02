import Foundation
import VaultCore

/// What the app persists between syncs (e.g. in the Keychain, since it holds pairing keys).
public struct SyncState: Codable, Equatable, Sendable {
    public private(set) var pairedDevices: [UUID: PairedDevice] = [:]
    /// Per paired device: the value of its `UnlockedVault.sequence` up to which this device holds all its changes.
    public private(set) var watermarks: [UUID: UInt64] = [:]
    /// Missing in what a version stored that could not receive large records.
    private let hasLargeRecords = true

    public init() {}

    /// Peers left large records out for a version that could not receive them, and its watermarks do not tell. So
    /// they are not taken over, and the next syncs pull everything again.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pairedDevices = try values.decode([UUID: PairedDevice].self, forKey: .pairedDevices)
        if try values.decodeIfPresent(Bool.self, forKey: .hasLargeRecords) == true {
            watermarks = try values.decode([UUID: UInt64].self, forKey: .watermarks)
        }
    }

    /// Adds or re-pairs a device. Re-pairing restarts from a full exchange.
    public mutating func add(_ device: PairedDevice) {
        pairedDevices[device.id] = device
        watermarks[device.id] = 0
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
        watermarks[summary.peerID] = summary.peerWatermark
    }
}

public struct SyncSummary: Equatable, Sendable {
    public var peerID: UUID
    public var recordsSent: Int
    public var recordsReceived: Int
    /// Records left out because they are too large for the version of VaultKeep on the peer.
    public var recordsHeldBack: Int
    /// The peer can receive records of any size.
    public var peerTakesLargeRecords: Bool
    /// Records whose local state changed by merging what the peer sent.
    public var changedIDs: Set<UUID>
    /// The peer's master-password wrapping replaced the local one.
    public var passwordChanged: Bool
    /// Pass to `SyncState.record` so the next sync with this peer pulls only newer changes.
    public var peerWatermark: UInt64
}

/// One bidirectional incremental sync over an authenticated session. Both devices run `sync` at the same time.
///
/// Wire exchange (each side sends, in order): `hello` {device, vault, sequence I last pulled from you, that I take
/// parts}; the record batches of `changes(since:)` that the peer asked for; `end` {record count, passwordKey, sequence};
/// after merging and saving, `ack` {the sequence the peer may resume from}. A vault id mismatch aborts on both sides.
///
/// `ack` is the post-merge sequence when nothing else touched the vault during the sync, because records merged
/// from the peer equal what the peer computes from our batch (merge is commutative), so echoing them back is
/// pointless. If the vault changed in between (a user edit, another sync) it is the pre-sync sequence, so those
/// changes still reach the peer next time. It is fixed before the save, which can itself pick up changes another
/// process wrote to the file: the peer was not sent those.
///
/// A record too large for one frame goes in several: all but the last are marked as parts. Versions up to 0.2 do not
/// know parts and do not say in `hello` that they take them, so such a record is left out for them.
///
/// The save comes before the `ack` and before the caller can record the peer's watermark. A device that quits right
/// after either of them therefore still has what it received, and never reuses a sequence number the peer was told.
///
/// Concurrency: `UnlockedVault` is not Sendable, so `sync` runs on the caller's actor (`isolation` defaults to
/// `#isolation`, e.g. the MainActor that owns the vault). Vault reads and the merge happen synchronously on that
/// actor; only encoded bytes cross to the session.
public enum SyncEngine {
    /// Default size of one record batch; a single record larger than this still goes alone.
    public static let defaultBatchSize = 256 * 1024

    enum Control: Codable {
        /// `takesParts` is missing from a version that does not know parts.
        case hello(device: UUID, vault: UUID, pulled: UInt64, takesParts: Bool?)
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
    /// The beginning of a `recordsTag` message that did not fit in a frame; more of it follows.
    static let partTag: UInt8 = 2

    /// What the peer sent between its `hello` and its `ack`.
    private struct Incoming: Sendable {
        var records: [Credential]
        var passwordKey: Versioned<PasswordWrappedKey>
    }

    /// `save` writes the vault to disk. It is called whenever the vault has unsaved changes after merging, also if
    /// this sync brought nothing new: an earlier one may have been interrupted, or its save may have failed. If it
    /// throws, the sync ends without an acknowledgement.
    public static func sync(_ vault: UnlockedVault, over session: SecureSession, state: SyncState,
                            batchSize: Int = defaultBatchSize,
                            isolation: isolated (any Actor)? = #isolation,
                            save: () throws -> Void) async throws -> SyncSummary {
        let peer = session.peerDeviceID
        try await session.send(encode(.hello(device: session.localDeviceID, vault: vault.vaultID,
                                             pulled: state.watermark(for: peer), takesParts: true)))
        guard case let .hello(peerDevice, peerVault, pulled, takesParts) = try await receiveControl(from: session) else {
            throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
        }
        guard peerDevice == peer else {
            throw try await abort(session, .unexpectedDevice, SyncError.unexpectedDevice(peerDevice))
        }
        guard peerVault == vault.vaultID else { throw try await abort(session, .vaultMismatch, SyncError.vaultMismatch) }

        let sentSequence = vault.sequence
        // A peer ahead of us means this vault was restored from an older copy; resend everything.
        let outgoing = vault.changes(since: pulled <= sentSequence ? pulled : 0)
        let peerTakesParts = takesParts == true
        let (frames, heldBack) = try batches(outgoing, limit: batchSize, inParts: peerTakesParts)
        let sentCount = outgoing.count - heldBack
        let end = try encode(.end(records: sentCount, passwordKey: vault.passwordKey, sequence: sentSequence))

        let incoming = try await exchange(frames + [end], over: session)

        let beforeMerge = vault.sequence
        let changed = vault.merge(incoming.records)
        let passwordChanged = vault.mergePasswordKey(incoming.passwordKey)
        let resumeFrom = beforeMerge == sentSequence ? vault.sequence : sentSequence
        if vault.hasUnsavedChanges { try save() }
        try await session.send(encode(.ack(sequence: resumeFrom)))
        switch try await receiveControl(from: session) {
        case let .ack(peerWatermark):
            return SyncSummary(peerID: peer, recordsSent: sentCount, recordsReceived: incoming.records.count,
                               recordsHeldBack: heldBack, peerTakesLargeRecords: peerTakesParts,
                               changedIDs: changed, passwordChanged: passwordChanged, peerWatermark: peerWatermark)
        case let .abort(reason):
            throw SyncError.rejectedByPeer(reason)
        default:
            throw SyncError.malformedMessage
        }
    }

    /// Sends `frames` while receiving what the peer sends. If either fails, the other ends too: the peer may be
    /// waiting for what was not sent.
    private static func exchange(_ frames: [Data], over session: SecureSession) async throws -> Incoming {
        try await withThrowingTaskGroup(of: Incoming?.self) { group in
            group.addTask {
                for frame in frames { try await session.send(frame) }
                return nil
            }
            group.addTask { try await receiveChanges(from: session) }
            var incoming: Incoming?
            while let result = try await group.next() {
                if let result { incoming = result }
            }
            guard let incoming else { throw SyncError.malformedMessage }
            return incoming
        }
    }

    private static func receiveChanges(from session: SecureSession) async throws -> Incoming {
        var received: [Credential] = []
        while true {
            switch try await receive(from: session) {
            case let .records(batch):
                received += batch
            case let .control(.end(count, passwordKey, _)):
                guard count == received.count else {
                    throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
                }
                return Incoming(records: received, passwordKey: passwordKey)
            case let .control(.abort(reason)):
                throw SyncError.rejectedByPeer(reason)
            case .control:
                throw try await abort(session, .protocolViolation, SyncError.malformedMessage)
            }
        }
    }

    /// Tells the peer why we stop, then returns `error` for the caller to throw.
    private static func abort(_ session: SecureSession, _ reason: RejectReason, _ error: SyncError) async throws -> SyncError {
        try await session.send(encode(.abort(reason)))
        return error
    }

    /// Splits records into `[recordsTag] + JSON array` payloads of at most `limit` bytes where possible. One that does
    /// not fit in a frame is sent in parts, or counted in `heldBack` and left out if not `inParts`.
    private static func batches(_ records: [Credential], limit: Int,
                                inParts: Bool) throws -> (frames: [Data], heldBack: Int) {
        let encoder = JSONEncoder()
        var frames: [Data] = []
        var heldBack = 0
        var current = Data([recordsTag, UInt8(ascii: "[")])
        var count = 0
        func flush() {
            guard count > 0 else { return }
            current.append(UInt8(ascii: "]"))
            appendInParts(current, to: &frames)
            current = Data([recordsTag, UInt8(ascii: "[")])
            count = 0
        }
        for record in records {
            let json = try encoder.encode(record)
            // +3: the tag and the brackets.
            if !inParts, json.count + 3 > SecureSession.maxPayloadSize {
                heldBack += 1
                continue
            }
            // +2: the separating comma and the closing bracket.
            if count > 0, current.count + json.count + 2 > limit { flush() }
            if count > 0 { current.append(UInt8(ascii: ",")) }
            current.append(json)
            count += 1
        }
        flush()
        return (frames, heldBack)
    }

    private static func appendInParts(_ message: Data, to frames: inout [Data]) {
        guard message.count > SecureSession.maxPayloadSize else {
            frames.append(message)
            return
        }
        let size = SecureSession.maxPayloadSize - 1
        var rest = message.dropFirst()
        while rest.count > size {
            var part = Data([partTag])
            part.append(rest.prefix(size))
            frames.append(part)
            rest = rest.dropFirst(size)
        }
        var last = Data([recordsTag])
        last.append(rest)
        frames.append(last)
    }

    static func encode(_ control: Control) throws -> Data {
        var data = Data([controlTag])
        data.append(try JSONEncoder().encode(control))
        return data
    }

    static func receive(from session: SecureSession) async throws -> Message {
        var data = try await session.receive()
        // No limit: a paired device could as well send records without end.
        var parts = Data()
        while data.first == partTag {
            parts.append(data.dropFirst())
            data = try await session.receive()
        }
        do {
            switch data.first {
            case controlTag where parts.isEmpty:
                return .control(try JSONDecoder().decode(Control.self, from: data.dropFirst()))
            case recordsTag where parts.isEmpty:
                return .records(try JSONDecoder().decode([Credential].self, from: data.dropFirst()))
            case recordsTag:
                parts.append(data.dropFirst())
                return .records(try JSONDecoder().decode([Credential].self, from: parts))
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
