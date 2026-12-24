import Foundation
import Synchronization
import Testing
@testable import LocalTransport

private let limit = 1 << 20

private func tempSocketPath() -> String {
    // sun_path is 104 bytes; /tmp keeps the path short.
    "/tmp/vkt-\(UUID().uuidString.prefix(8))/test.sock"
}

private func echoServer(_ path: String) -> LocalSocketServer {
    LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data("too large".utf8)) { message, _ in message }
}

// MARK: Framing

@Suite struct FramingTests {
    @Test func roundTripsSeveralFramesInOneBuffer() throws {
        var buffer = try MessageFraming.encode(Data("{\"a\":1}".utf8), maxLength: limit)
            + MessageFraming.encode(Data(), maxLength: limit)
        buffer.append(contentsOf: [0x05, 0, 0]) // start of a third frame's header
        #expect(buffer.prefix(4) == Data([7, 0, 0, 0]))
        #expect(try MessageFraming.decode(&buffer, maxLength: limit) == Data("{\"a\":1}".utf8))
        #expect(try MessageFraming.decode(&buffer, maxLength: limit) == Data())
        #expect(try MessageFraming.decode(&buffer, maxLength: limit) == nil)
        #expect(buffer.count == 3)
    }

    @Test func rejectsOversizeOnEncodeAndOnHeader() throws {
        let big = Data(count: limit + 1)
        #expect(throws: FramingError.tooLarge(big.count)) { try MessageFraming.encode(big, maxLength: limit) }
        #expect(try MessageFraming.encode(Data(count: limit), maxLength: limit).count == limit + 4)
        var header = Data([0x01, 0x00, 0x10, 0x00]) // 1 MiB + 1, body not yet received
        #expect(throws: FramingError.tooLarge(limit + 1)) { try MessageFraming.decode(&header, maxLength: limit) }
    }

    @Test func channelReadsWhatWasWrittenAndReportsTruncation() throws {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        let (r, w) = (FrameChannel(fd: fds[0], maxLength: limit), FrameChannel(fd: fds[1], maxLength: limit))
        try w.writeFrame(Data("hello".utf8))
        #expect(try r.readFrame() == Data("hello".utf8))
        _ = Darwin.write(fds[1], [UInt8]([9, 0, 0, 0, 0x41]), 5)
        close(fds[1])
        #expect(throws: FramingError.truncated) { try r.readFrame() }
        close(fds[0])
    }
}

// MARK: Socket

@Suite struct SocketTests {
    @Test func serverReplacesStaleSocketButNotALiveOneOrAFile() throws {
        let path = tempSocketPath()
        let dir = (path as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // A socket file nobody listens on, as left by a crash.
        let address = try SocketAddress(path)
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(address.withSockaddr { bind(stale, $0, $1) } == 0)
        close(stale)

        let server = echoServer(path)
        try server.start()
        #expect(throws: LocalSocketError.alreadyRunning) { try echoServer(path).start() }
        #expect(try LocalSocketClient(paths: [path], maxMessageLength: limit).exchange(Data("echo".utf8)) == Data("echo".utf8))
        server.stop()

        FileManager.default.createFile(atPath: path, contents: Data("keep".utf8))
        #expect(throws: LocalSocketError.pathOccupied) { try echoServer(path).start() }
        #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
    }

    @Test func handlerIsGivenTheProcessOnTheOtherEnd() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data()) { _, peer in
            Data(String(peer).utf8)
        }
        try server.start()
        defer { server.stop() }
        #expect(try await exchange(path, Data()) == Data(String(getpid()).utf8))
    }

    /// The connection is opened and the request begun by this process, and finished by a child that inherited it.
    @Test func theProcessIsReadAfterTheWholeRequestHasArrived() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data()) { message, peer in
            message + Data(" \(peer)".utf8)
        }
        try server.start()
        defer { server.stop() }
        let fd = try connectRaw(path)
        defer { close(fd) }
        let frame = try MessageFraming.encode(Data("hello".utf8), maxLength: limit)
        send(fd, frame.prefix(6))

        let child = Process(), input = Pipe()
        child.executableURL = URL(filePath: "/bin/cat")
        child.standardInput = input
        child.standardOutput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try child.run()
        defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
        try input.fileHandleForWriting.write(contentsOf: frame.dropFirst(6))

        let reply = try FrameChannel(fd: fd, maxLength: limit).readFrame()
        #expect(reply == Data("hello \(child.processIdentifier)".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func aClientThatDisconnectsCancelsItsHandler() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let (events, event) = AsyncStream.makeStream(of: String.self)
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data()) { message, _ in
            event.yield("started")
            do { try await Task.sleep(for: .seconds(20)) } catch { event.yield("cancelled"); return message }
            event.yield("ran to the end")
            return message
        }
        try server.start()
        defer { server.stop() }
        let fd = try connectRaw(path)
        send(fd, try MessageFraming.encode(Data("prompt".utf8), maxLength: limit))
        var seen = events.makeAsyncIterator()
        #expect(await seen.next() == "started")
        close(fd)
        #expect(await seen.next() == "cancelled")
    }

    @Test(.timeLimit(.minutes(1))) func stoppingTheServerCancelsRunningHandlers() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let (events, event) = AsyncStream.makeStream(of: String.self)
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data()) { message, _ in
            event.yield("started")
            do { try await Task.sleep(for: .seconds(20)) } catch { event.yield("cancelled"); return message }
            event.yield("ran to the end")
            return message
        }
        try server.start()
        let fd = try connectRaw(path)
        defer { close(fd) }
        send(fd, try MessageFraming.encode(Data("prompt".utf8), maxLength: limit))
        var seen = events.makeAsyncIterator()
        #expect(await seen.next() == "started")
        server.stop()
        #expect(await seen.next() == "cancelled")
    }

    @Test func aRequestSentBeforeTheReplyIsNotADisconnect() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data()) { message, _ in
            try? await Task.sleep(for: .milliseconds(200))
            return Task.isCancelled ? Data("cancelled".utf8) : message
        }
        try server.start()
        defer { server.stop() }
        let fd = try connectRaw(path)
        defer { close(fd) }
        send(fd, try MessageFraming.encode(Data("one".utf8), maxLength: limit)
             + MessageFraming.encode(Data("two".utf8), maxLength: limit))
        let channel = FrameChannel(fd: fd, maxLength: limit)
        #expect(try channel.readFrame() == Data("one".utf8))
        #expect(try channel.readFrame() == Data("two".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func clientsThatNeverReadDoNotKeepOthersOut() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let answered = Mutex(0)
        // Larger than a socket buffer, so writing it blocks until the client reads.
        let server = LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data(), writeTimeout: 0.2) { message, _ in
            if message.isEmpty { return Data("served".utf8) }
            answered.withLock { $0 += 1 }
            return Data(count: limit)
        }
        try server.start()
        defer { server.stop() }
        var deaf: [Int32] = []
        defer { deaf.forEach { close($0) } }
        for _ in 0..<LocalSocketServer.maxConnections {
            let fd = try connectRaw(path)
            deaf.append(fd)
            send(fd, try MessageFraming.encode(Data("big".utf8), maxLength: limit))
        }
        while answered.withLock({ $0 }) < deaf.count { try await Task.sleep(for: .milliseconds(10)) }

        // Every connection is taken until the server gives up writing to it.
        var reply: Data?
        let deadline = Date(timeIntervalSinceNow: 20)
        while reply == nil, Date() < deadline {
            reply = try? await exchange(path, Data())
            if reply == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(reply == Data("served".utf8))
    }

    @Test func oversizeRequestAndReplyAreAnsweredInTheCallersWords() async throws {
        let path = tempSocketPath()
        defer { removeDirectory(of: path) }
        let server = LocalSocketServer(path: path, maxMessageLength: 8, tooLargeReply: Data("too big".utf8)) { _, _ in
            Data(count: 9)
        }
        try server.start()
        defer { server.stop() }
        let client = LocalSocketClient(paths: [path], maxMessageLength: 64)
        for request in [Data("short".utf8), Data("far too long".utf8)] {
            let reply = try await Task.detached { try client.exchange(request) }.value
            #expect(reply == Data("too big".utf8))
        }
    }
}

private func removeDirectory(of path: String) {
    try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

/// `LocalSocketClient.exchange` blocks, so it must not run on the threads the handler needs.
private func exchange(_ path: String, _ message: Data) async throws -> Data {
    try await Task.detached { try LocalSocketClient(paths: [path], maxMessageLength: limit).exchange(message) }.value
}

private func connectRaw(_ path: String) throws -> Int32 {
    let address = try SocketAddress(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    try #require(address.withSockaddr { connect(fd, $0, $1) } == 0)
    return fd
}

private func send(_ fd: Int32, _ bytes: Data) {
    let sent = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    #expect(sent == bytes.count)
}
