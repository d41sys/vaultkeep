import Foundation
import Synchronization

public enum BrowserSocketError: Error, Equatable, Sendable {
    /// Nothing is listening at the socket path.
    case appNotRunning
    /// Another live server already owns the path.
    case alreadyRunning
    /// The path exists and is not a socket; it is left untouched.
    case pathOccupied
    /// Longer than `sockaddr_un.sun_path` allows.
    case pathTooLong
    case system(call: String, errno: Int32)
}

/// Owner-only unix stream socket the app listens on. Each connection carries framed requests, answered in order.
/// Only processes running as the same user may connect (file mode 0600, verified again with `getpeereid`).
public final class BrowserSocketServer: Sendable {
    public typealias Handler = @Sendable (Data) async -> Data
    public static let maxConnections = 16
    /// Idle connections are closed after this long without a request.
    public static let idleTimeout: TimeInterval = 30

    public let path: String
    private let handler: Handler
    private let state = Mutex(State())

    private struct State {
        var source: (any DispatchSourceRead)?
        var socketFile: (dev: dev_t, ino: ino_t)?
        var connections: Set<Int32> = []
    }

    public init(path: String = BrowserConfiguration.defaultSocketPath(), handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    deinit { stop() }

    /// Creates the parent directory (0700) if needed, replaces a stale socket left by a crash, and starts accepting.
    public func start() throws(BrowserSocketError) {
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
        func fail(_ call: String) -> BrowserSocketError {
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

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "dev.vaultkeep.browser.accept"))
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        state.withLock {
            $0.source = source
            $0.socketFile = (st.st_dev, st.st_ino)
        }
        source.resume()
    }

    /// Stops accepting, closes open connections and removes the socket file if it is still ours.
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

    private func removeStaleSocket(_ address: SocketAddress) throws(BrowserSocketError) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard st.st_mode & S_IFMT == S_IFSOCK else { throw .pathOccupied }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw .system(call: "socket", errno: errno) }
        defer { close(probe) }
        _ = fcntl(probe, F_SETFD, FD_CLOEXEC)
        if address.withSockaddr({ connect(probe, $0, $1) }) == 0 { throw .alreadyRunning }
        unlink(path)
    }

    internal static func socketTimeoutTimeval(_ seconds: TimeInterval) -> timeval {
        guard seconds.isFinite else {
            return timeval(tv_sec: 0, tv_usec: 1_000)
        }
        let clamped = min(max(seconds, 0.001), 86_400)
        var sec = Int(clamped.rounded(.towardZero))
        var usec = Int32(((clamped - Double(sec)) * 1_000_000).rounded())
        if usec >= 1_000_000 {
            sec += 1
            usec = 0
        }
        if sec == 0 && usec < 1_000 {
            usec = 1_000
        }
        return timeval(tv_sec: sec, tv_usec: usec)
    }

    internal static func configureAcceptedSocket(_ fd: Int32, timeout: TimeInterval = idleTimeout) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeoutVal = socketTimeoutTimeval(timeout)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeoutVal, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeoutVal, socklen_t(MemoryLayout<timeval>.size))
    }

    internal func activeConnectionFDs() -> [Int32] {
        state.withLock { Array($0.connections) }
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
            Self.configureAcceptedSocket(fd)
            serve(FrameChannel(fd: fd))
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
                try? channel.writeFrame(Self.errorMessage(.messageTooLarge))
                return finish(channel)
            } catch {
                return finish(channel)
            }
            Task { [self] in
                let response = await handler(request)
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        try channel.writeFrame(response)
                    } catch FramingError.tooLarge {
                        try? channel.writeFrame(Self.errorMessage(.messageTooLarge))
                    } catch {
                        return finish(channel)
                    }
                    serve(channel)
                }
            }
        }
    }

    private func finish(_ channel: FrameChannel) {
        state.withLock { _ = $0.connections.remove(channel.fd) }
        close(channel.fd)
    }

    static func errorMessage(_ code: BrowserErrorCode) -> Data {
        try! JSONEncoder.browser.encode(BrowserResponse.failure(code))
    }
}

/// Client side of `BrowserSocketServer`, used by the native host: one connection per exchange.
public struct BrowserSocketClient: Sendable {
    /// Tried in order for each exchange; the first that accepts a connection is used.
    public let paths: [String]

    public init(path: String) { paths = [path] }

    public init(paths: [String] = BrowserConfiguration.hostSocketPaths()) { self.paths = paths }

    /// Sends one framed message and returns the app's reply. Waits as long as the app takes (approval prompts).
    /// Throws `BrowserSocketError.appNotRunning` if nothing is listening or the app goes away mid-exchange.
    public func exchange(_ message: Data) throws -> Data {
        let fd = try connectFirst()
        defer { close(fd) }
        let channel = FrameChannel(fd: fd)
        do {
            try channel.writeFrame(message)
            guard let reply = try channel.readFrame() else { throw BrowserSocketError.appNotRunning }
            return reply
        } catch let error as FramingError {
            if case .tooLarge = error { throw error }
            throw BrowserSocketError.appNotRunning
        }
    }

    internal static let sendTimeout: TimeInterval = 5

    internal static func configureClientSocket(_ fd: Int32, sendTimeout: TimeInterval = sendTimeout) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeoutVal = BrowserSocketServer.socketTimeoutTimeval(sendTimeout)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeoutVal, socklen_t(MemoryLayout<timeval>.size))
    }

    internal func connectFirst() throws -> Int32 {
        for path in paths {
            guard let address = try? SocketAddress(path) else { continue }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw BrowserSocketError.system(call: "socket", errno: errno) }
            Self.configureClientSocket(fd)
            if address.withSockaddr({ connect(fd, $0, $1) }) == 0 { return fd }
            close(fd)
        }
        throw BrowserSocketError.appNotRunning
    }
}

/// The native host's loop: frames from Chrome on `input` go to the app unchanged and the app's replies go back on
/// `output`. When the app cannot be reached the reply is `{"error":"app-not-running"}`.
public enum NativeMessagingRelay {
    /// Returns the process exit status: 0 when Chrome closes the pipe, 1 on a protocol violation.
    public static func run(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO,
                           client: BrowserSocketClient = BrowserSocketClient()) -> Int32 {
        let chrome = FrameChannel(fd: input), reply = FrameChannel(fd: output)
        while true {
            let message: Data
            do {
                guard let m = try chrome.readFrame() else { return 0 }
                message = m
            } catch FramingError.tooLarge {
                // The rest of the oversized frame is still in the pipe, so the stream cannot continue.
                try? reply.writeFrame(BrowserSocketServer.errorMessage(.messageTooLarge))
                return 1
            } catch {
                return 1
            }
            let response: Data
            do {
                response = try client.exchange(message)
            } catch FramingError.tooLarge {
                response = BrowserSocketServer.errorMessage(.messageTooLarge)
            } catch {
                response = BrowserSocketServer.errorMessage(.appNotRunning)
            }
            do { try reply.writeFrame(response) } catch { return 1 }
        }
    }
}

struct SocketAddress {
    private var storage = sockaddr_un()

    init(_ path: String) throws(BrowserSocketError) {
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
