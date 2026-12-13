import Foundation
import VaultCore

/// What the app persists between syncs (e.g. in the Keychain, since it holds pairing keys).
public struct SyncState: Codable, Equatable, Sendable {
    public private(set) var pairedDevices: [UUID: PairedDevice] = [:]
    /// Per paired device: the value of its `UnlockedVault.sequence` up to which this device holds all its changes.
    public private(set) var watermarks: [UUID: UInt64] = [:]

    public init() {}

    /// Adds or re-pairs a device. Re-pairing restarts from a full exchange.
    public mutating func add(_ device: PairedDevice) {
        pairedDevices[device.id] = device
        watermarks[device.id] = 0
    }

    public mutating func remove(_ deviceID: UUID) {
        pairedDevices[deviceID] = nil
        watermarks[deviceID] = nil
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
    /// Records whose local state changed by merging what the peer sent.
    public var changedIDs: Set<UUID>
    /// The peer's master-password wrapping replaced the local one.
    public var passwordChanged: Bool
    /// Pass to `SyncState.record` so the next sync with this peer pulls only newer changes.
    public var peerWatermark: UInt64
}

/// One bidirectional incremental sync over an authenticated session. Both devices run `sync` at the same time.
///
/// Wire exchange (each side sends, in order): `hello` {device, vault, sequence I last pulled from you};
/// the record batches of `changes(since:)` that the peer asked for; `end` {record count, passwordKey, sequence};
/// after merging, `ack` {the sequence the peer may resume from}. A vault id mismatch aborts on both sides.
///
/// `ack` is the post-merge sequence when nothing else touched the vault during the sync, because records merged
/// from the peer equal what the peer computes from our batch (merge is commutative), so echoing them back is
/// pointless. If the vault changed in between (a user edit, another sync) it is the pre-sync sequence, so those
/// changes still reach the peer next time.
///
/// Concurrency: `UnlockedVault` is not Sendable, so `sync` runs on the caller's actor (`isolation` defaults to
/// `#isolation`, e.g. the MainActor that owns the vault). Vault reads and the merge happen synchronously on that
/// actor; only encoded bytes cross to the session.
public enum SyncEngine {
    /// Default size of one record batch; a single record larger than this still goes alone in its own frame.
    public static let defaultBatchSize = 256 * 1024
    /// Upper bound on record-batch frames accepted in one sync round.
    public static let maxFramesPerSync = 10_000
    /// Upper bound on total records accepted in one sync round.
    public static let maxRecordsPerSync = 100_000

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

    public static func sync(_ vault: UnlockedVault, over session: SecureSession, state: SyncState,
                            batchSize: Int = defaultBatchSize,
                            isolation: isolated (any Actor)? = #isolation) async throws -> SyncSummary {
        try await runSync(vault, over: session, state: state, batchSize: batchSize,
                          maxFrames: Self.maxFramesPerSync, maxRecords: Self.maxRecordsPerSync,
                          isolation: isolation)
    }

    static func runSync(_ vault: UnlockedVault, over session: SecureSession, state: SyncState,
                        batchSize: Int = defaultBatchSize, maxFrames: Int, maxRecords: Int,
                        isolation: isolated (any Actor)? = #isolation) async throws -> SyncSummary {
        let clampedBatchSize = max(1, min(batchSize, SecureSession.maxPayloadSize))
        let peer = session.peerDeviceID
        try await session.send(encode(.hello(device: session.localDeviceID, vault: vault.vaultID,
                                             pulled: state.watermark(for: peer))))
        guard case let .hello(peerDevice, peerVault, pulled) = try await receiveControl(from: session) else {
            throw await abort(session, .protocolViolation, SyncError.malformedMessage)
        }
        guard peerDevice == peer else {
            throw await abort(session, .unexpectedDevice, SyncError.unexpectedDevice(peerDevice))
        }
        guard peerVault == vault.vaultID else { throw await abort(session, .vaultMismatch, SyncError.vaultMismatch) }

        let sentSequence = vault.sequence
        // A peer ahead of us means this vault was restored from an older copy; resend everything.
        let outgoing = vault.changes(since: pulled <= sentSequence ? pulled : 0)
        var frames = try batches(outgoing, limit: clampedBatchSize)
        frames.append(try encode(.end(records: outgoing.count, passwordKey: vault.passwordKey, sequence: sentSequence)))

        let sendTask = Task { try await send(frames, over: session) }
        defer { sendTask.cancel() }
        func stopSending() async {
            sendTask.cancel()
            _ = await sendTask.result
        }

        var received: [Credential] = []
        var framesReceived = 0
        let peerPasswordKey: Versioned<PasswordWrappedKey>
        receiving: while true {
            switch try await receive(from: session) {
            case let .records(batch):
                framesReceived += 1
                guard !batch.isEmpty,
                      framesReceived <= maxFrames,
                      batch.count <= maxRecords - received.count else {
                    await stopSending()
                    throw await abort(session, .protocolViolation, SyncError.malformedMessage)
                }
                received += batch
            case let .control(.end(count, passwordKey, _)):
                guard count == received.count else {
                    await stopSending()
                    throw await abort(session, .protocolViolation, SyncError.malformedMessage)
                }
                peerPasswordKey = passwordKey
                break receiving
            case let .control(.abort(reason)):
                await stopSending()
                throw SyncError.rejectedByPeer(reason)
            case .control:
                await stopSending()
                throw await abort(session, .protocolViolation, SyncError.malformedMessage)
            }
        }
        try await sendTask.value

        let beforeMerge = vault.sequence
        let changed = vault.merge(received)
        let passwordChanged = vault.mergePasswordKey(peerPasswordKey)
        let resumeFrom = beforeMerge == sentSequence ? vault.sequence : sentSequence
        try await session.send(encode(.ack(sequence: resumeFrom)))
        switch try await receiveControl(from: session) {
        case let .ack(peerWatermark):
            return SyncSummary(peerID: peer, recordsSent: outgoing.count, recordsReceived: received.count,
                               changedIDs: changed, passwordChanged: passwordChanged, peerWatermark: peerWatermark)
        case let .abort(reason):
            throw SyncError.rejectedByPeer(reason)
        default:
            throw SyncError.malformedMessage
        }
    }

    private static func send(_ frames: [Data], over session: SecureSession) async throws {
        for frame in frames {
            try Task.checkCancellation()
            try await session.send(frame)
        }
    }

    /// Tells the peer why we stop (best-effort), then returns `error` for the caller to throw.
    private static func abort(_ session: SecureSession, _ reason: RejectReason, _ error: SyncError) async -> SyncError {
        if let frame = try? encode(.abort(reason)) {
            try? await session.send(frame)
        }
        return error
    }

    /// Splits records into `[recordsTag] + JSON array` payloads of at most `limit` bytes where possible.
    static func batches(_ records: [Credential], limit: Int) throws -> [Data] {
        let clampedLimit = max(1, min(limit, SecureSession.maxPayloadSize))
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
            if count > 0, current.count + json.count + 2 > clampedLimit { flush() }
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
