#if os(macOS)
import Darwin
import Dispatch
import Foundation
import Synchronization

/// Errors thrown when starting or managing `SSHAgentSocketServer`.
public enum SSHAgentSocketError: Error, Equatable, Sendable {
    /// Another live agent already owns the socket path.
    case alreadyRunning
    /// The socket path already exists and is not a Unix domain socket.
    case pathOccupied
    /// Socket path is empty or exceeds `sockaddr_un.sun_path` capacity (< 104 UTF-8 bytes).
    case pathTooLong
    /// Parent directory is a symlink, not owned by the current user, or has the sticky bit set.
    case insecureParentDirectory
    /// Underlying POSIX system call failed.
    case system(call: String, errno: Int32)
}

/// Hardened local Unix-domain socket server speaking `draft-miller-ssh-agent` big-endian framing.
///
/// Security invariants:
/// - Explicit `path` with strict UTF-8 length `< 104` bytes (`sockaddr_un.sun_path`).
/// - Parent directory verified as non-symlink, user-owned, non-sticky, and mode `0700`.
/// - Socket file permissions tightened to `0600` BEFORE `listen()`.
/// - Every accepted peer verified via `getpeereid` (`euid == geteuid()`), `LOCAL_PEERPID`, and optional `proc_pidpath`.
/// - `FD_CLOEXEC`, `SO_NOSIGPIPE`, `SO_RCVTIMEO = 30s`, `SO_SNDTIMEO = 30s`, max 16 concurrent connections.
/// - Cleanup checks `(st_dev, st_ino)` before calling `unlink()`.
public final class SSHAgentSocketServer: Sendable {
    public typealias Handler = @Sendable (Data, SSHAgentPeerInfo) async -> Data

    public static let maxConnections = 16
    public static let socketIOTimeoutSeconds = 30
    public static let maxMessageLength = SSHAgentProtocol.maxMessageLength
    private static let procPidPathBufferSize = 4096

    public let path: String
    private let handler: Handler
    private let state = Mutex(State())

    private struct State {
        var source: (any DispatchSourceRead)?
        var socketFile: (dev: dev_t, ino: ino_t)?
        var connections: Set<Int32> = []
    }

    /// Creates a server bound to `path`. Does not touch the filesystem until `start()` is called.
    public init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    /// Convenience initializer routing incoming framed messages directly through `SSHAgentProtocol`.
    public convenience init(
        path: String,
        listIdentities: @escaping @Sendable () async -> [SSHAgentIdentity],
        sign: @escaping @Sendable (SSHAgentSignRequest) async -> Data?
    ) {
        self.init(path: path) { message, peer in
            await SSHAgentProtocol.handle(
                message: message,
                peer: peer,
                listIdentities: listIdentities,
                sign: sign
            )
        }
    }

    deinit {
        stop()
    }

    /// Ensures the parent directory is hardened (`0700`, owned, non-sticky), removes any stale socket,
    /// binds with `0600` permissions before `listen()`, and begins accepting connections.
    public func start() throws(SSHAgentSocketError) {
        let alreadyStarted = state.withLock { $0.source != nil }
        guard !alreadyStarted else { throw .alreadyRunning }

        let address = try UnixSocketAddress(path)
        try prepareParentDirectory(for: path)
        try removeStaleSocket(address)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .system(call: "socket", errno: errno) }
        func fail(_ call: String, unlinkSocket: Bool = false) -> SSHAgentSocketError {
            let err = errno
            if unlinkSocket { _ = Darwin.unlink(path) }
            _ = Darwin.close(fd)
            return .system(call: call, errno: err)
        }

        guard Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw fail("fcntl(FD_CLOEXEC)")
        }
        guard address.withSockaddr({ Darwin.bind(fd, $0, $1) }) == 0 else {
            throw fail("bind")
        }
        // Restrict mode to owner-only BEFORE listen() so no unauthorized process can ever connect.
        guard Darwin.chmod(path, 0o600) == 0 else {
            throw fail("chmod", unlinkSocket: true)
        }
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw fail("lstat", unlinkSocket: true)
        }
        guard Darwin.listen(fd, 16) == 0 else {
            throw fail("listen", unlinkSocket: true)
        }
        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw fail("fcntl(O_NONBLOCK)", unlinkSocket: true)
        }

        let acceptQueue = DispatchQueue(label: "dev.vaultkeep.ssh-agent.accept")
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(listenerFD: fd)
        }
        source.setCancelHandler {
            _ = Darwin.close(fd)
        }

        let installed = state.withLock { s -> Bool in
            guard s.source == nil else { return false }
            s.source = source
            s.socketFile = (st.st_dev, st.st_ino)
            return true
        }
        guard installed else {
            source.cancel()
            _ = Darwin.unlink(path)
            throw .alreadyRunning
        }

        source.resume()
    }

    /// Stops accepting connections, shuts down open client sockets, and unlinks the socket file
    /// only if `(st_dev, st_ino)` still matches the file this server created.
    public func stop() {
        let (source, socketFile) = state.withLock { s in
            defer {
                s.source = nil
                s.socketFile = nil
            }
            for fd in s.connections {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
            return (s.source, s.socketFile)
        }
        source?.cancel()

        if let socketFile {
            var st = stat()
            if Darwin.lstat(path, &st) == 0,
               st.st_dev == socketFile.dev,
               st.st_ino == socketFile.ino {
                _ = Darwin.unlink(path)
            }
        }
    }

    // MARK: Filesystem Preparation

    private func prepareParentDirectory(for socketPath: String) throws(SSHAgentSocketError) {
        let parent = (socketPath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { throw .insecureParentDirectory }

        var st = stat()
        if Darwin.lstat(parent, &st) != 0 {
            do {
                try FileManager.default.createDirectory(
                    atPath: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                let posix = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
                throw .system(call: "mkdir", errno: posix ?? Int32((error as NSError).code))
            }
            guard Darwin.lstat(parent, &st) == 0 else {
                throw .system(call: "lstat(parent)", errno: errno)
            }
        }

        // Parent directory must be a real directory (not a symlink), owned by current effective UID, and non-sticky.
        guard (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == Darwin.geteuid(),
              (st.st_mode & S_ISVTX) == 0 else {
            throw .insecureParentDirectory
        }

        if (st.st_mode & 0o777) != 0o700 {
            guard Darwin.chmod(parent, 0o700) == 0 else {
                throw .system(call: "chmod(parent)", errno: errno)
            }
        }
    }

    private func removeStaleSocket(_ address: UnixSocketAddress) throws(SSHAgentSocketError) {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw .pathOccupied }

        let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw .system(call: "socket(probe)", errno: errno) }
        defer { _ = Darwin.close(probe) }

        if address.withSockaddr({ Darwin.connect(probe, $0, $1) }) == 0 {
            throw .alreadyRunning
        }
        guard Darwin.unlink(path) == 0 else {
            throw .system(call: "unlink(stale)", errno: errno)
        }
    }

    // MARK: Connection Lifecycle

    private func acceptPending(listenerFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenerFD, nil, nil)
            guard clientFD >= 0 else { return }

            guard let peer = verifyAndInspectPeer(fd: clientFD) else {
                _ = Darwin.close(clientFD)
                continue
            }

            let admitted = state.withLock { s -> Bool in
                guard s.source != nil, s.connections.count < Self.maxConnections else { return false }
                s.connections.insert(clientFD)
                return true
            }
            guard admitted else {
                _ = Darwin.close(clientFD)
                continue
            }

            configureClientSocket(clientFD)
            serve(fd: clientFD, peer: peer)
        }
    }

    private func verifyAndInspectPeer(fd: Int32) -> SSHAgentPeerInfo? {
        var euid = uid_t()
        var egid = gid_t()
        guard Darwin.getpeereid(fd, &euid, &egid) == 0,
              euid == Darwin.geteuid() else {
            return nil
        }

        var pid: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        guard Darwin.getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLength) == 0,
              pid > 0 else {
            return nil
        }

        var pathBuffer = [UInt8](repeating: 0, count: Self.procPidPathBufferSize)
        let pathLen = Darwin.proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        let executablePath: String?
        if pathLen > 0 {
            executablePath = String(bytes: pathBuffer.prefix(Int(pathLen)), encoding: .utf8)
        } else {
            // Gracefully allow nil under App Sandbox where proc_pidpath may be denied.
            executablePath = nil
        }

        return SSHAgentPeerInfo(pid: pid, uid: euid, executablePath: executablePath)
    }

    private func configureClientSocket(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: Self.socketIOTimeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private func serve(fd: Int32, peer: SSHAgentPeerInfo) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let request: Data
            do {
                guard let frame = try SSHAgentFrameIO.readFrame(fd: fd, maxLength: Self.maxMessageLength) else {
                    finish(fd: fd)
                    return
                }
                request = frame
            } catch {
                finish(fd: fd)
                return
            }

            Task { [self] in
                let response = await handler(request, peer)
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        try SSHAgentFrameIO.writeFrame(fd: fd, payload: response, maxLength: Self.maxMessageLength)
                    } catch {
                        finish(fd: fd)
                        return
                    }
                    serve(fd: fd, peer: peer)
                }
            }
        }
    }

    private func finish(fd: Int32) {
        state.withLock { _ = $0.connections.remove(fd) }
        _ = Darwin.close(fd)
    }
}

// MARK: - Big-Endian Framed Stream I/O

internal enum SSHAgentFrameIO {
    static func readFrame(fd: Int32, maxLength: Int = SSHAgentProtocol.maxMessageLength) throws(SSHAgentFramingError) -> Data? {
        guard let header = try readExact(fd: fd, count: 4, allowEOFAtStart: true) else {
            return nil
        }
        let length = try SSHAgentProtocol.decodeFrameLength(header, maxLength: maxLength)
        guard let payload = try readExact(fd: fd, count: length, allowEOFAtStart: false) else {
            throw .truncated
        }
        return payload
    }

    static func writeFrame(fd: Int32, payload: Data, maxLength: Int = SSHAgentProtocol.maxMessageLength) throws(SSHAgentFramingError) {
        let frame = try SSHAgentProtocol.encodeFrame(payload, maxLength: maxLength)
        var offset = 0
        while offset < frame.count {
            let written = frame.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            if written == 0 {
                throw .io(EPIPE)
            }
            offset += written
        }
    }

    private static func readExact(fd: Int32, count: Int, allowEOFAtStart: Bool) throws(SSHAgentFramingError) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress! + offset, count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw .io(errno)
            }
            if n == 0 {
                if offset == 0 && allowEOFAtStart { return nil }
                throw .truncated
            }
            offset += n
        }
        return data
    }
}

// MARK: - Unix Socket Address

private struct UnixSocketAddress {
    private var storage = sockaddr_un()

    init(_ path: String) throws(SSHAgentSocketError) {
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: storage.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { throw .pathTooLong }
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
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
#endif
