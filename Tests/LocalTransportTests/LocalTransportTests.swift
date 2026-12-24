import Foundation
import Testing
@testable import LocalTransport

private let limit = 1 << 20

private func tempSocketPath() -> String {
    // sun_path is 104 bytes; /tmp keeps the path short.
    "/tmp/vkt-\(UUID().uuidString.prefix(8))/test.sock"
}

private func echoServer(_ path: String) -> LocalSocketServer {
    LocalSocketServer(path: path, maxMessageLength: limit, tooLargeReply: Data("too large".utf8)) { $0 }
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
}
