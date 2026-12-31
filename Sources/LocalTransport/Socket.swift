import Foundation
import Synchronization

public enum LocalSocketError: Error, Equatable, Sendable {
    /// Nothing is listening at the socket path.
    case appNotRunning
    /// The system refuses this program the folder of the socket, so whether the app is there is not known.
    case folderRefused
    /// Another live server already owns the path.
    case alreadyRunning
    /// The path exists and is not a socket; it is left untouched.
    case pathOccupied
    /// Longer than `sockaddr_un.sun_path` allows.
    case pathTooLong
    case system(call: String, errno: Int32)
}

/// The process at the other end of a connection, as the system reports it once the whole message has arrived.
public struct LocalPeer: Sendable {
    /// The process that last used the other end.
    public let pid: pid_t
    /// Names that process and no later one with the same ID.
    public let auditToken: audit_token_t
    /// Sends a message ahead of the reply, for a client that expects one (`LocalSocketClient.exchange`).
    /// Await it before returning the reply.
    public let notify: @Sendable (Data) async -> Void

    public init(pid: pid_t, auditToken: audit_token_t, notify: @escaping @Sendable (Data) async -> Void = { _ in }) {
        self.pid = pid
        self.auditToken = auditToken
        self.notify = notify
    }
}

/// Owner-only unix stream socket the app listens on. Each connection carries framed requests, answered in order.
/// Only processes running as the same user may connect (file mode 0600, verified again with `getpeereid`).
/// What the messages mean is the caller's business.
///
/// A client keeps the connection open, both directions, until it has its reply: closing it cancels the handler.
public final class LocalSocketServer: Sendable {
    public typealias Handler = @Sendable (_ message: Data, _ peer: LocalPeer) async -> Data
    public static let maxConnections = 16
    /// Idle connections are closed after this long without a request.
    public static let idleTimeout: TimeInterval = 30
    /// A client that takes none of a reply for this long is disconnected.
    public static let writeTimeout: TimeInterval = 10

    public let path: String
    private let handler: Handler
    private let state = Mutex(State())

    private struct State {
        var source: (any DispatchSourceRead)?
        var socketFile: (dev: dev_t, ino: ino_t)?
        var connections: Set<Int32> = []
    }

    private let maxMessageLength: Int
    private let tooLargeReply: Data
    private let writeTimeout: TimeInterval

    /// - Parameters:
    ///   - maxMessageLength: the longest request accepted and reply sent.
    ///   - tooLargeReply: what the client gets, in the caller's own format, when its request or the handler's
    ///     reply is over `maxMessageLength`.
    public init(path: String, maxMessageLength: Int, tooLargeReply: Data,
                writeTimeout: TimeInterval = LocalSocketServer.writeTimeout, handler: @escaping Handler) {
        self.writeTimeout = writeTimeout
        self.path = path
        self.maxMessageLength = maxMessageLength
        self.tooLargeReply = tooLargeReply
        self.handler = handler
    }

    deinit { stop() }

    /// Creates the parent directory (0700) if needed, replaces a stale socket left by a crash, and starts accepting.
    public func start() throws(LocalSocketError) {
        let address = try SocketAddress(path)
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            // Report the POSIX errno (EPERM for a group container without the entitlement), not Cocoa's 513.
            let posix = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
            throw .system(call: "mkdir", errno: posix ?? Int32((error as NSError).code))
        }
        try removeStaleSocket(address)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .system(call: "socket", errno: errno) }
        func fail(_ call: String) -> LocalSocketError {
            let e = errno
            close(fd)
            return .system(call: call, errno: e)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        guard address.withSockaddr({ bind(fd, $0, $1) }) == 0 else { throw fail("bind") }
        // Nobody can connect before listen(), so restricting the mode here leaves no window.
        guard chmod(path, 0o600) == 0 else { unlink(path); throw fail("chmod") }
        var st = stat()
        guard lstat(path, &st) == 0 else { unlink(path); throw fail("lstat") }
        guard listen(fd, 16) == 0 else { unlink(path); throw fail("listen") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "dev.vaultkeep.transport.accept"))
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        state.withLock {
            $0.source = source
            $0.socketFile = (st.st_dev, st.st_ino)
        }
        source.resume()
    }

    /// Stops accepting, closes open connections, which cancels running handlers, and removes the socket file if it is still ours.
    public func stop() {
        let (source, file) = state.withLock { s in
            defer { s.source = nil; s.socketFile = nil }
            // Under the lock, so none of these descriptors can be closed and reused meanwhile.
            for fd in s.connections { shutdown(fd, SHUT_RDWR) }
            return (s.source, s.socketFile)
        }
        source?.cancel()
        var st = stat()
        if let file, lstat(path, &st) == 0, st.st_dev == file.dev, st.st_ino == file.ino { unlink(path) }
    }

    private func removeStaleSocket(_ address: SocketAddress) throws(LocalSocketError) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard st.st_mode & S_IFMT == S_IFSOCK else { throw .pathOccupied }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw .system(call: "socket", errno: errno) }
        defer { close(probe) }
        if address.withSockaddr({ connect(probe, $0, $1) }) == 0 { throw .alreadyRunning }
        unlink(path)
    }

    private func acceptPending(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid = uid_t(), gid = gid_t()
            let admitted = getpeereid(fd, &uid, &gid) == 0 && uid == geteuid() && state.withLock {
                guard $0.source != nil, $0.connections.count < Self.maxConnections else { return false }
                $0.connections.insert(fd)
                return true
            }
            guard admitted else { close(fd); continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setTimeout(fd, SO_RCVTIMEO, Self.idleTimeout)
            // Without it a client that never reads holds its connection, and one of the threads, for good.
            setTimeout(fd, SO_SNDTIMEO, writeTimeout)
            serve(FrameChannel(fd: fd, maxLength: maxMessageLength))
        }
    }

    /// Reads one request on a GCD thread, answers it from the async handler, then waits for the next.
    private func serve(_ channel: FrameChannel) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let request: Data
            do {
                guard let r = try channel.readFrame() else { return finish(channel) }
                request = r
            } catch FramingError.tooLarge {
                try? channel.writeFrame(tooLargeReply)
                return finish(channel)
            } catch {
                return finish(channel)
            }
            // Gone already: nobody to say who it was, or to answer.
            guard let peer = Self.peer(of: channel), let hangUps = Self.hangUpQueue(channel.fd) else {
                return finish(channel)
            }
            let work = Task { [handler] in await handler(request, peer) }
            let watcher = Self.watch(hangUps) { work.cancel() }
            Task { [self] in
                let response = await work.value
                watcher.cancel()
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        try channel.writeFrame(response)
                    } catch FramingError.tooLarge {
                        do { try channel.writeFrame(tooLargeReply) } catch { return finish(channel) }
                    } catch {
                        return finish(channel)
                    }
                    serve(channel)
                }
            }
        }
    }

    private static func peer(of channel: FrameChannel) -> LocalPeer? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(channel.fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        var token = audit_token_t()
        var tokenSize = socklen_t(MemoryLayout<audit_token_t>.size)
        // The sixth word of an audit token is the process ID; it must be the same process.
        guard getsockopt(channel.fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
              token.val.5 == UInt32(pid) else { return nil }
        return LocalPeer(pid: pid, auditToken: token) { message in
            // Off the caller's thread: a client that takes nothing blocks the write until it times out.
            await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    try? channel.writeFrame(message)
                    done.resume()
                }
            }
        }
    }

    /// A kqueue that becomes readable when the client hangs up. A dispatch source on the socket itself cannot
    /// tell that from a next request arriving early, and would fire without end while that stays unread.
    fileprivate static func hangUpQueue(_ fd: Int32) -> Int32? {
        let queue = kqueue()
        guard queue >= 0 else { return nil }
        // EV_CLEAR: reported once per change, not for as long as there are bytes to read.
        var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: 0, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { close(queue); return nil }
        return queue
    }

    /// Calls `onHangUp` when `queue` reports the end of the stream. Cancelling the source closes the queue.
    fileprivate static func watch(_ queue: Int32, on target: DispatchQueue = .global(qos: .userInitiated),
                                  onHangUp: @escaping @Sendable () -> Void) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: queue, queue: target)
        source.setEventHandler {
            var event = kevent()
            var now = timespec()
            if kevent(queue, nil, 0, &event, 1, &now) == 1, event.flags & UInt16(EV_EOF) != 0 { onHangUp() }
        }
        source.setCancelHandler { close(queue) }
        source.resume()
        return source
    }

    private func finish(_ channel: FrameChannel) {
        state.withLock { _ = $0.connections.remove(channel.fd) }
        close(channel.fd)
    }
}

/// Client side of `LocalSocketServer`: one connection per exchange.
public struct LocalSocketClient: Sendable {
    public let path: String

    public let maxMessageLength: Int

    public init(path: String, maxMessageLength: Int) {
        self.path = path
        self.maxMessageLength = maxMessageLength
    }

    /// Sends one framed message and returns the app's reply. Waits as long as the app takes (approval prompts).
    /// Messages for which `isInterim` is true came ahead of the reply and are not returned.
    /// Throws `LocalSocketError.appNotRunning` if nothing is listening or the app goes away mid-exchange,
    /// `.folderRefused` or `.pathTooLong` if the socket cannot be tried at all.
    ///
    /// - Parameter input: where the message came from. If its writer closes it while the app has not replied, the
    ///   connection is given up, which cancels the app's handler. One already closed when the message is sent does not
    ///   count.
    public func exchange(_ message: Data, givingUpWith input: Int32? = nil,
                         isInterim: (Data) -> Bool = { _ in false }) throws -> Data {
        let fd = try connectToApp()
        defer { close(fd) }
        let watched = DispatchQueue(label: "dev.vaultkeep.transport.input")
        let watcher = input.flatMap(Self.openQueue).map { queue in
            LocalSocketServer.watch(queue, on: watched) { _ = shutdown(fd, SHUT_RDWR) }
        }
        // Waits out a running handler, so it cannot shut down a descriptor that has been closed and reused.
        defer { watcher?.cancel(); watched.sync {} }
        let channel = FrameChannel(fd: fd, maxLength: maxMessageLength)
        do {
            try channel.writeFrame(message)
            while let reply = try channel.readFrame() {
                if !isInterim(reply) { return reply }
            }
            throw LocalSocketError.appNotRunning
        } catch let error as FramingError {
            if case .tooLarge = error { throw error }
            throw LocalSocketError.appNotRunning
        }
    }

    /// A hang-up queue for `input`, unless its writer has closed it already.
    private static func openQueue(_ input: Int32) -> Int32? {
        var state = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
        guard poll(&state, 1, 0) >= 0, state.revents & Int16(POLLHUP) == 0 else { return nil }
        return LocalSocketServer.hangUpQueue(input)
    }

    private func connectToApp() throws -> Int32 {
        let address = try SocketAddress(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalSocketError.system(call: "socket", errno: errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if address.withSockaddr({ connect(fd, $0, $1) }) == 0 { return fd }
        let failure = errno
        close(fd)
        throw failure == EACCES || failure == EPERM ? LocalSocketError.folderRefused : .appNotRunning
    }
}

private func setTimeout(_ fd: Int32, _ option: Int32, _ seconds: TimeInterval) {
    var value = timeval(tv_sec: Int(seconds), tv_usec: suseconds_t(seconds.truncatingRemainder(dividingBy: 1) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size))
}

struct SocketAddress {
    private var storage = sockaddr_un()

    init(_ path: String) throws(LocalSocketError) {
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: storage.sun_path)
        guard bytes.count < capacity else { throw .pathTooLong }
        storage.sun_family = sa_family_t(AF_UNIX)
        storage.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &storage.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
    }

    func withSockaddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        var copy = storage
        return withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}
