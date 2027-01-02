import CryptoKit
import Foundation
import Synchronization

/// An ordered, reliable message pipe to one peer (e.g. an MCSession peer or a socket).
/// It carries no security of its own: pairing and sessions authenticate and encrypt on top of it.
public protocol SyncChannel: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
}

public enum SyncError: Error, Equatable, Sendable {
    /// Key confirmation or frame decryption failed: wrong pairing secret or key, or tampering.
    case authenticationFailed
    /// A frame arrived with a counter other than the next expected one (replayed, dropped or reordered).
    case outOfOrderFrame
    case frameTooLarge
    case malformedMessage
    case unsupportedVersion(Int)
    case inviteExpired
    case invalidInvite
    /// The peer is not a paired device (session) or not the device the invite names (pairing).
    case unknownDevice(UUID)
    case unexpectedDevice(UUID)
    /// The joining device has the id of the device whose code it entered, as one that was set up from it can have.
    case sameDevice
    /// The two devices hold different vaults.
    case vaultMismatch
    /// The peer aborted the exchange and said why.
    case rejectedByPeer(RejectReason)
    case channelClosed
    /// The peer did not finish pairing or the handshake in time.
    case timedOut
}

/// Why a device aborted a handshake or exchange; sent to the peer so both sides fail instead of one waiting forever.
public enum RejectReason: String, Codable, Sendable {
    case authenticationFailed, unknownDevice, unexpectedDevice, inviteExpired, vaultMismatch, protocolViolation
}

/// A device's long-term identity, generated once per install and device.
public struct DeviceInfo: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) { self.id = id; self.name = name }
}

extension DeviceInfo {
    private static let idKey = "VaultKeepDeviceID"
    private static let hardwareKey = "VaultKeepDeviceHardware"

    /// The id in `defaults`, or a new one if there is none or it was made on other hardware: a migration or a backup
    /// takes the settings along, and two devices with one id cannot sync. `hardware` names this device and no other; it
    /// is stored only as a hash. Without it, or for an id from before the hash was kept, the id stays.
    public static func id(in defaults: UserDefaults, hardware: String?) -> UUID {
        let hash = hardware.map { Data(SHA256.hash(data: Data("vaultkeep.device|\($0)".utf8))).base64EncodedString() }
        let storedHash = defaults.string(forKey: hardwareKey)
        let hasMoved = hash != nil && storedHash != nil && hash != storedHash
        if let hash, hash != storedHash { defaults.set(hash, forKey: hardwareKey) }
        if !hasMoved, let id = defaults.string(forKey: idKey).flatMap(UUID.init(uuidString:)) { return id }
        let id = UUID()
        store(id, in: defaults)
        return id
    }

    /// Nil has the next launch make a new id.
    public static func store(_ id: UUID?, in defaults: UserDefaults) {
        if let id { defaults.set(id.uuidString, forKey: idKey) } else { defaults.removeObject(forKey: idKey) }
    }
}

/// Single-consumer FIFO of received messages, the receiving half of a channel.
/// `take()` suspends until a message arrives, the mailbox closes, or the task is cancelled.
///
/// A peer that sends faster than the receiver reads, or that sends while nobody reads at all, cannot grow memory
/// without bound: past `limit` buffered bytes the mailbox drops what it holds and closes.
final class Mailbox: Sendable {
    static let defaultLimit = 64 * 1024 * 1024

    private struct State {
        var buffer: [Data] = []
        var head = 0
        var bufferedBytes = 0
        var waiter: CheckedContinuation<Data, Error>?
        var closed = false
    }

    private let state = Mutex(State())
    private let limit: Int

    init(limit: Int = Mailbox.defaultLimit) {
        self.limit = limit
    }

    func put(_ data: Data) {
        let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
            guard !s.closed else { return nil }
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            guard s.bufferedBytes + data.count <= limit else {
                s.closed = true
                s.buffer = []
                s.head = 0
                s.bufferedBytes = 0
                return nil
            }
            s.buffer.append(data)
            s.bufferedBytes += data.count
            return nil
        }
        waiter?.resume(returning: data)
    }

    /// Messages already buffered are still delivered; afterwards `take()` throws `channelClosed`.
    func close() {
        let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
            s.closed = true
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(throwing: SyncError.channelClosed)
    }

    func take() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                let ready = state.withLock { s -> Result<Data, Error>? in
                    if s.head < s.buffer.count {
                        let data = s.buffer[s.head]
                        s.head += 1
                        s.bufferedBytes -= data.count
                        if s.head == s.buffer.count { s.buffer.removeAll(keepingCapacity: true); s.head = 0 }
                        return .success(data)
                    }
                    if s.closed { return .failure(SyncError.channelClosed) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    precondition(s.waiter == nil, "Mailbox supports one receiver at a time")
                    s.waiter = c
                    return nil
                }
                if let ready { c.resume(with: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
                defer { s.waiter = nil }
                return s.waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
