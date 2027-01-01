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
///
/// A peer that sends faster than the receiver reads, or that sends while nobody reads at all, cannot grow memory
/// without bound: past `limit` buffered bytes or `maxMessages` queued frames, or on any single frame larger than
/// `limit`, the mailbox drops what it holds and closes.
final class Mailbox: Sendable {
    static let defaultLimit = 64 * 1024 * 1024
    static let defaultMaxMessages = 4_096

    private struct State {
        var buffer: [Data] = []
        var head = 0
        var bufferedBytes = 0
        var nextWaiterID: UInt64 = 1
        var waiter: (id: UInt64, continuation: CheckedContinuation<Data, Error>)?
        var closed = false

        mutating func abortAndDrain() -> CheckedContinuation<Data, Error>? {
            closed = true
            buffer.removeAll(keepingCapacity: false)
            head = 0
            bufferedBytes = 0
            let continuation = waiter?.continuation
            waiter = nil
            return continuation
        }
    }

    private enum PutAction: Sendable {
        case none
        case deliver(CheckedContinuation<Data, Error>, Data)
        case fail(CheckedContinuation<Data, Error>, SyncError)
    }

    private let state = Mutex(State())
    private let limit: Int
    private let maxMessages: Int

    init(limit: Int = Mailbox.defaultLimit, maxMessages: Int = Mailbox.defaultMaxMessages) {
        self.limit = max(1, limit)
        self.maxMessages = max(1, maxMessages)
    }

    var storageCapacity: Int {
        state.withLock { $0.buffer.capacity }
    }

    var hasWaiter: Bool {
        state.withLock { $0.waiter != nil }
    }

    func put(_ data: Data) {
        let action = state.withLock { s -> PutAction in
            guard !s.closed else { return .none }
            guard data.count <= limit else {
                if let continuation = s.abortAndDrain() {
                    return .fail(continuation, .channelClosed)
                }
                return .none
            }
            if let w = s.waiter {
                s.waiter = nil
                return .deliver(w.continuation, data)
            }
            let pendingCount = s.buffer.count - s.head
            guard pendingCount < maxMessages, data.count <= limit - s.bufferedBytes else {
                if let continuation = s.abortAndDrain() {
                    return .fail(continuation, .channelClosed)
                }
                return .none
            }
            s.buffer.append(data)
            s.bufferedBytes += data.count
            return .none
        }
        switch action {
        case .none:
            break
        case let .deliver(continuation, payload):
            continuation.resume(returning: payload)
        case let .fail(continuation, error):
            continuation.resume(throwing: error)
        }
    }

    /// Messages already buffered are still delivered; afterwards `take()` throws `channelClosed`.
    func close() {
        let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
            s.closed = true
            let continuation = s.waiter?.continuation
            s.waiter = nil
            return continuation
        }
        waiter?.resume(throwing: SyncError.channelClosed)
    }

    func take() async throws -> Data {
        let waiterID = state.withLock { s -> UInt64 in
            let id = s.nextWaiterID
            s.nextWaiterID &+= 1
            return id
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                let ready = state.withLock { s -> Result<Data, Error>? in
                    if s.head < s.buffer.count {
                        let data = s.buffer[s.head]
                        s.buffer[s.head] = Data()
                        s.head += 1
                        s.bufferedBytes -= data.count
                        if s.head == s.buffer.count {
                            s.buffer.removeAll(keepingCapacity: s.buffer.capacity <= 256)
                            s.head = 0
                        } else if s.head >= 64 && s.head * 2 >= s.buffer.count {
                            s.buffer.removeFirst(s.head)
                            s.head = 0
                        }
                        return .success(data)
                    }
                    if s.closed { return .failure(SyncError.channelClosed) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    precondition(s.waiter == nil, "Mailbox supports one receiver at a time")
                    s.waiter = (id: waiterID, continuation: c)
                    return nil
                }
                if let ready { c.resume(with: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { s -> CheckedContinuation<Data, Error>? in
                guard let w = s.waiter, w.id == waiterID else { return nil }
                s.waiter = nil
                return w.continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
