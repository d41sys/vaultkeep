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
    /// The two devices hold different vaults.
    case vaultMismatch
    /// The peer aborted the exchange and said why.
    case rejectedByPeer(RejectReason)
    case channelClosed
}

/// Why a device aborted a handshake or exchange; sent to the peer so both sides fail instead of one waiting forever.
public enum RejectReason: String, Codable, Sendable {
    case authenticationFailed, unknownDevice, unexpectedDevice, inviteExpired, vaultMismatch, protocolViolation
}

/// A device's long-term identity, generated once per install.
public struct DeviceInfo: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) { self.id = id; self.name = name }
}

/// Single-consumer FIFO of received messages, the receiving half of a channel.
/// `take()` suspends until a message arrives, the mailbox closes, or the task is cancelled.
final class Mailbox: Sendable {
    private struct State {
        var buffer: [Data] = []
        var head = 0
        var waiter: CheckedContinuation<Data, Error>?
        var closed = false
    }

    private let state = Mutex(State())

    func put(_ data: Data) {
        let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
            guard !s.closed else { return nil }
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            s.buffer.append(data)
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
