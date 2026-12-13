#if canImport(Darwin)
import Darwin
#endif
import Foundation
import Synchronization
import Testing
@testable import VaultBrowser

private let hardeningPackageRoot = URL(filePath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func compiledHostBinary() -> URL? {
    let candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() }
        + [hardeningPackageRoot.appending(path: ".build/debug")]
    return candidates.map { $0.appending(path: "vaultkeep-browser-host") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
}

// MARK: Framing & FrameChannel hardening

@Suite struct FramingHardeningTests {
    @Test func negativeMaxLengthRejectsEvenEmptyPayload() throws {
        for negative in [-1, -42, Int.min] {
            #expect(throws: FramingError.tooLarge(0)) {
                try MessageFraming.encode(Data(), maxLength: negative)
            }
            #expect(throws: FramingError.tooLarge(1)) {
                try MessageFraming.encode(Data([0x41]), maxLength: negative)
            }

            var buffer = Data([0, 0, 0, 0])
            #expect(throws: FramingError.tooLarge(0)) {
                try MessageFraming.decode(&buffer, maxLength: negative)
            }
            #expect(buffer == Data([0, 0, 0, 0]))

            let readState = Mutex(Data([0, 0, 0, 0]))
            let readChannel = FrameChannel(
                fd: -1,
                maxLength: negative,
                read: { _, pointer, count in
                    readState.withLock { pending in
                        let n = min(count, pending.count)
                        if n > 0 {
                            pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                            pending.removeFirst(n)
                        }
                        return .success(n)
                    }
                }
            )
            #expect(throws: FramingError.tooLarge(0)) {
                try readChannel.readFrame()
            }

            let writeInvocations = Mutex(0)
            let writeChannel = FrameChannel(
                fd: -1,
                maxLength: negative,
                write: { _, _, count in
                    writeInvocations.withLock { $0 += 1 }
                    return .success(count)
                }
            )
            #expect(throws: FramingError.tooLarge(0)) {
                try writeChannel.writeFrame(Data())
            }
            #expect(writeInvocations.withLock { $0 } == 0)
        }
    }

    @Test func maxLengthAboveUInt32MaxAndHugeHeaderAreSafe() throws {
        let hugeLimits = [Int(UInt32.max), Int(UInt32.max) + 100, Int.max]
        for limit in hugeLimits {
            let encoded = try MessageFraming.encode(Data("ok".utf8), maxLength: limit)
            #expect(encoded == Data([2, 0, 0, 0]) + Data("ok".utf8))

            // 0xFFFFFFFF header with only 4 bytes present must return nil without `4 + length` overflow.
            var maxHeader = Data([0xFF, 0xFF, 0xFF, 0xFF])
            #expect(try MessageFraming.decode(&maxHeader, maxLength: limit) == nil)
            #expect(maxHeader.count == 4)
        }

        // Default maxLength rejects 0xFFFFFFFF header immediately before body reads.
        var defaultHeader = Data([0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: FramingError.tooLarge(Int(UInt32.max))) {
            try MessageFraming.decode(&defaultHeader)
        }

        let readCounts = Mutex([Int]())
        let headerBytes = Mutex(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        let channel = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                readCounts.withLock { $0.append(count) }
                return headerBytes.withLock { pending in
                    let n = min(count, pending.count)
                    if n > 0 {
                        pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                        pending.removeFirst(n)
                    }
                    return .success(n)
                }
            }
        )
        #expect(throws: FramingError.tooLarge(Int(UInt32.max))) {
            try channel.readFrame()
        }
        #expect(readCounts.withLock { $0 } == [4])
    }

    @Test func chunkedReadBoundsRequestsOnTruncatedOneMiBHeader() throws {
        // Announce 1 MiB payload, then immediately hit EOF on body read.
        let stream = Mutex(Data([0x00, 0x00, 0x10, 0x00]))
        let requestedSizes = Mutex([Int]())

        let channel = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                requestedSizes.withLock { $0.append(count) }
                return stream.withLock { pending in
                    let n = min(count, pending.count)
                    if n > 0 {
                        pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                        pending.removeFirst(n)
                    }
                    return .success(n)
                }
            }
        )

        #expect(throws: FramingError.truncated) {
            try channel.readFrame()
        }

        let sizes = requestedSizes.withLock { $0 }
        #expect(sizes.count == 2)
        #expect(sizes[0] == 4)
        #expect(sizes[1] == FrameChannel.readChunkSize)
        #expect(sizes.allSatisfy { $0 <= FrameChannel.readChunkSize })
    }

    @Test func chunkedReadReassemblesMultiChunkPayload() throws {
        let payload = Data((0..<(150 * 1024)).map { UInt8($0 & 0xFF) })
        let frame = try MessageFraming.encode(payload)
        let stream = Mutex(frame)
        let maxRequested = Mutex(0)

        let channel = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                maxRequested.withLock { $0 = max($0, count) }
                return stream.withLock { pending in
                    let n = min(count, min(pending.count, 17_000))
                    if n > 0 {
                        pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                        pending.removeFirst(n)
                    }
                    return .success(n)
                }
            }
        )

        let decoded = try channel.readFrame()
        #expect(decoded == payload)
        #expect(maxRequested.withLock { $0 } == FrameChannel.readChunkSize)
    }

    @Test func zeroLengthFrameDoesNotReadBodyAndWritesHeaderOnly() throws {
        let stream = Mutex(Data([0, 0, 0, 0]))
        let readCalls = Mutex(0)

        let reader = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                readCalls.withLock { $0 += 1 }
                return stream.withLock { pending in
                    let n = min(count, pending.count)
                    if n > 0 {
                        pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                        pending.removeFirst(n)
                    }
                    return .success(n)
                }
            }
        )
        #expect(try reader.readFrame() == Data())
        #expect(readCalls.withLock { $0 } == 1)

        let written = Mutex(Data())
        let writer = FrameChannel(
            fd: -1,
            write: { _, pointer, count in
                written.withLock {
                    $0.append(pointer.assumingMemoryBound(to: UInt8.self), count: count)
                }
                return .success(count)
            }
        )
        try writer.writeFrame(Data())
        #expect(written.withLock { $0 } == Data([0, 0, 0, 0]))
    }

    @Test func partialOneByteReadsAndWritesSucceed() throws {
        let payload = Data("fragmented-frame-payload".utf8)
        let encoded = try MessageFraming.encode(payload)

        let readStream = Mutex(encoded)
        let reader = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                readStream.withLock { pending in
                    guard count > 0, !pending.isEmpty else { return .success(0) }
                    pointer.assumingMemoryBound(to: UInt8.self).pointee = pending.removeFirst()
                    return .success(1)
                }
            }
        )
        #expect(try reader.readFrame() == payload)
        #expect(try reader.readFrame() == nil)

        let written = Mutex(Data())
        let writer = FrameChannel(
            fd: -1,
            write: { _, pointer, count in
                guard count > 0 else { return .success(0) }
                let byte = pointer.assumingMemoryBound(to: UInt8.self).pointee
                written.withLock { $0.append(byte) }
                return .success(1)
            }
        )
        try writer.writeFrame(payload)
        #expect(written.withLock { $0 } == encoded)
    }

    @Test func eintrRetriesOnBothReadAndWrite() throws {
        let payload = Data("retry-after-eintr".utf8)
        let encoded = try MessageFraming.encode(payload)

        struct ReadState {
            var remaining: Data
            var call = 0
        }
        let readState = Mutex(ReadState(remaining: encoded))
        let reader = FrameChannel(
            fd: -1,
            read: { _, pointer, count in
                readState.withLock { state in
                    state.call += 1
                    if state.call.isMultiple(of: 2) {
                        return .failure(.init(EINTR))
                    }
                    let n = min(count, min(state.remaining.count, 3))
                    if n > 0 {
                        state.remaining.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                        state.remaining.removeFirst(n)
                    }
                    return .success(n)
                }
            }
        )
        #expect(try reader.readFrame() == payload)

        struct WriteState {
            var collected = Data()
            var call = 0
        }
        let writeState = Mutex(WriteState())
        let writer = FrameChannel(
            fd: -1,
            write: { _, pointer, count in
                writeState.withLock { state in
                    state.call += 1
                    if state.call.isMultiple(of: 2) {
                        return .failure(.init(EINTR))
                    }
                    let n = min(count, 4)
                    state.collected.append(pointer.assumingMemoryBound(to: UInt8.self), count: n)
                    return .success(n)
                }
            }
        )
        try writer.writeFrame(payload)
        #expect(writeState.withLock { $0.collected } == encoded)
    }

    @Test func writeZeroReturnsEPIPEAndIOErrorsPropagateErrno() throws {
        let zeroWriter = FrameChannel(fd: -1, write: { _, _, _ in .success(0) })
        #expect(throws: FramingError.io(EPIPE)) {
            try zeroWriter.writeFrame(Data("x".utf8))
        }

        let badRead = FrameChannel(fd: -1, read: { _, _, _ in .failure(.init(EBADF)) })
        #expect(throws: FramingError.io(EBADF)) {
            try badRead.readFrame()
        }

        let badWrite = FrameChannel(fd: -1, write: { _, _, _ in .failure(.init(EBADF)) })
        #expect(throws: FramingError.io(EBADF)) {
            try badWrite.writeFrame(Data("x".utf8))
        }
    }

    @Test func allowEOFSemanticsBetweenAndInsideFrames() throws {
        func readFrom(_ bytes: [UInt8]) throws(FramingError) -> Data? {
            let state = Mutex(Data(bytes))
            let channel = FrameChannel(
                fd: -1,
                read: { _, pointer, count in
                    state.withLock { pending in
                        let n = min(count, pending.count)
                        if n > 0 {
                            pending.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: n)
                            pending.removeFirst(n)
                        }
                        return .success(n)
                    }
                }
            )
            return try channel.readFrame()
        }

        // Clean EOF before header returns nil.
        #expect(try readFrom([]) == nil)

        // Truncated header (1..3 bytes) throws .truncated.
        for partialHeader in [[UInt8(1)], [1, 0], [1, 0, 0]] {
            #expect(throws: FramingError.truncated) {
                try readFrom(partialHeader)
            }
        }

        // EOF at byte 0 of non-empty body throws .truncated.
        #expect(throws: FramingError.truncated) {
            try readFrom([5, 0, 0, 0])
        }

        // Mid-body EOF throws .truncated.
        #expect(throws: FramingError.truncated) {
            try readFrom([5, 0, 0, 0, 0x41, 0x42])
        }
    }
}

// MARK: BrowserHostCLI parser

@Suite struct BrowserHostCLITests {
    @Test func parsesHelpAndRelayDefaults() throws {
        #expect(try BrowserHostCLI.parse([]) == .relay(socketPath: nil))
        #expect(try BrowserHostCLI.parse(["help"]) == .help)
        #expect(try BrowserHostCLI.parse(["-h"]) == .help)
        #expect(try BrowserHostCLI.parse(["--help"]) == .help)
        #expect(try BrowserHostCLI.parse(["install", "--help"]) == .help)
        #expect(try BrowserHostCLI.parse(["install", "-h"]) == .help)
        #expect(try BrowserHostCLI.parse(["uninstall", "--help"]) == .help)
        #expect(try BrowserHostCLI.parse(["uninstall", "-h"]) == .help)
        #expect(try BrowserHostCLI.parse(["chrome-extension://jnpmkdcgfenmdidiklfjlnjbaleolopf/", "--help"]) == .help)
        #expect(try BrowserHostCLI.parse(["--socket", "/tmp/a.sock", "-h"]) == .help)
    }

    @Test func parsesRelaySocketAndBrowserOrigins() throws {
        let chromeOrigin = "chrome-extension://\(NativeHostManifest.developmentExtensionID)/"
        let mozOrigin = "moz-extension://12345678-1234-1234-1234-123456789abc/"

        #expect(try BrowserHostCLI.parse(["--socket", "/tmp/a.sock"]) == .relay(socketPath: "/tmp/a.sock"))
        #expect(try BrowserHostCLI.parse([chromeOrigin]) == .relay(socketPath: nil))
        #expect(try BrowserHostCLI.parse([mozOrigin]) == .relay(socketPath: nil))
        #expect(try BrowserHostCLI.parse([chromeOrigin, "--socket", "/tmp/a.sock"]) == .relay(socketPath: "/tmp/a.sock"))
        #expect(try BrowserHostCLI.parse(["--socket", "/tmp/a.sock", chromeOrigin]) == .relay(socketPath: "/tmp/a.sock"))

        // Exact sun_path - 1 byte boundary succeeds and matches SocketAddress.
        let exactLimit = "/" + String(repeating: "a", count: BrowserHostCLI.maxSocketPathBytes - 1)
        #expect(exactLimit.utf8.count == BrowserHostCLI.maxSocketPathBytes)
        #expect(try BrowserHostCLI.parse(["--socket", exactLimit]) == .relay(socketPath: exactLimit))
        #expect((try? SocketAddress(exactLimit)) != nil)
    }

    @Test func parsesInstallDeduplicatingPreservingOrder() throws {
        let idA = String(repeating: "a", count: 32)
        let idB = String(repeating: "b", count: 32)
        let idC = String(repeating: "c", count: 32)

        #expect(
            try BrowserHostCLI.parse([
                "install",
                "--extension-id", idA,
                "--extension-id", idB,
                "--extension-id", idA,
                "--extension-id", idC,
                "--extension-id", idB,
            ]) == .install(extensionIDs: [idA, idB, idC])
        )
    }

    @Test func parsesUninstall() throws {
        #expect(try BrowserHostCLI.parse(["uninstall"]) == .uninstall)
    }

    @Test func rejectsMissingValuesUnknownFlagsTyposDuplicatesAndInvalidSockets() {
        #expect(throws: BrowserHostCLI.Error.missingExtensionID) {
            try BrowserHostCLI.parse(["install"])
        }
        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--extension-id")) {
            try BrowserHostCLI.parse(["install", "--extension-id"])
        }
        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--extension-id")) {
            try BrowserHostCLI.parse(["install", "--extension-id", "--help"])
        }
        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--extension-id")) {
            try BrowserHostCLI.parse(["install", "--extension-id", "-h"])
        }
        #expect(throws: BrowserHostCLI.Error.unknownFlag("--dry-run")) {
            try BrowserHostCLI.parse(["install", "--dry-run"])
        }
        #expect(throws: BrowserHostCLI.Error.unexpectedArgument("extra")) {
            try BrowserHostCLI.parse(["install", "extra"])
        }

        #expect(throws: BrowserHostCLI.Error.unknownFlag("--dry-run")) {
            try BrowserHostCLI.parse(["uninstall", "--dry-run"])
        }
        #expect(throws: BrowserHostCLI.Error.unexpectedArgument("extra")) {
            try BrowserHostCLI.parse(["uninstall", "extra"])
        }

        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--socket")) {
            try BrowserHostCLI.parse(["--socket"])
        }
        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--socket")) {
            try BrowserHostCLI.parse(["--socket", "--help"])
        }
        #expect(throws: BrowserHostCLI.Error.missingValue(flag: "--socket")) {
            try BrowserHostCLI.parse(["--socket", "-h"])
        }
        #expect(throws: BrowserHostCLI.Error.duplicateFlag("--socket")) {
            try BrowserHostCLI.parse(["--socket", "/tmp/a.sock", "--socket", "/tmp/b.sock"])
        }
        #expect(throws: BrowserHostCLI.Error.unknownFlag("--bogus")) {
            try BrowserHostCLI.parse(["--bogus"])
        }
        #expect(throws: BrowserHostCLI.Error.unexpectedArgument("installl")) {
            try BrowserHostCLI.parse(["installl"])
        }
        #expect(throws: BrowserHostCLI.Error.unexpectedArgument("chrome-extension://")) {
            try BrowserHostCLI.parse(["chrome-extension://"])
        }

        let tooLong = "/" + String(repeating: "a", count: BrowserHostCLI.maxSocketPathBytes)
        #expect(tooLong.utf8.count == BrowserHostCLI.maxSocketPathBytes + 1)
        for badPath in ["", "relative.sock", "/tmp/a\0b.sock", tooLong] {
            #expect(throws: BrowserHostCLI.Error.invalidSocketPath(badPath)) {
                try BrowserHostCLI.parse(["--socket", badPath])
            }
        }
    }
}

// MARK: Live vaultkeep-browser-host binary smoke tests

private struct HostProcessOutput: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

private func runHostProcessSync(
    host: URL,
    arguments: [String],
    stdinChunks: [Data],
    chunkDelayMicroseconds: useconds_t
) throws -> HostProcessOutput {
    let process = Process()
    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()

    process.executableURL = host
    process.arguments = arguments
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    try process.run()

    // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
    let stdoutBox = Mutex(Data())
    let stderrBox = Mutex(Data())
    let group = DispatchGroup()

    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        stdoutBox.withLock { $0 = data }
        group.leave()
    }

    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        stderrBox.withLock { $0 = data }
        group.leave()
    }

    let writeFD = stdinPipe.fileHandleForWriting.fileDescriptor
    for chunk in stdinChunks {
        chunk.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let n = Darwin.write(writeFD, base.advanced(by: offset), rawBuffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                offset += n
            }
        }
        if chunkDelayMicroseconds > 0 {
            usleep(chunkDelayMicroseconds)
        }
    }
    try? stdinPipe.fileHandleForWriting.close()

    process.waitUntilExit()
    group.wait()

    return HostProcessOutput(
        status: process.terminationStatus,
        stdout: stdoutBox.withLock { $0 },
        stderr: stderrBox.withLock { $0 }
    )
}

private func runHostProcess(
    host: URL,
    arguments: [String],
    stdinChunks: [Data] = [],
    chunkDelayMicroseconds: useconds_t = 0
) async throws -> HostProcessOutput {
    try await Task.detached {
        try runHostProcessSync(
            host: host,
            arguments: arguments,
            stdinChunks: stdinChunks,
            chunkDelayMicroseconds: chunkDelayMicroseconds
        )
    }.value
}

@Suite struct BrowserHostLiveBinarySmokeTests {
    @Test func invalidFlagsAndTyposExitTwoWithZeroStdout() async throws {
        let host = try #require(compiledHostBinary(), "build vaultkeep-browser-host first")

        let invalidCases: [[String]] = [
            ["uninstall", "--dry-run"],
            ["--socket", "relative.sock"],
            ["installl"],
            ["install"],
            ["--socket", "--help"],
        ]

        for args in invalidCases {
            let result = try await runHostProcess(host: host, arguments: args)
            #expect(result.status == 2, "args: \(args)")
            #expect(result.stdout.isEmpty, "stdout must be empty for args: \(args)")
            #expect(!result.stderr.isEmpty, "stderr must carry diagnostic for args: \(args)")
        }
    }

    @Test func helpExitsZero() async throws {
        let host = try #require(compiledHostBinary(), "build vaultkeep-browser-host first")

        for args in [["install", "--help"], ["uninstall", "--help"], ["--help"], ["help"]] {
            let result = try await runHostProcess(host: host, arguments: args)
            #expect(result.status == 0, "args: \(args)")
            #expect(String(decoding: result.stdout, as: UTF8.self).contains("usage: vaultkeep-browser-host"))
            #expect(result.stderr.isEmpty)
        }
    }

    @Test func oversizeStdinFrameReturnsFramedErrorAndExitsOne() async throws {
        let host = try #require(compiledHostBinary(), "build vaultkeep-browser-host first")
        let tempSocket = "/tmp/vkb-\(UUID().uuidString.prefix(8))/unused.sock"

        // 1 MiB + 1 announced in 4-byte little-endian header.
        let oversizeHeader = Data([0x01, 0x00, 0x10, 0x00])
        let result = try await runHostProcess(
            host: host,
            arguments: ["--socket", tempSocket],
            stdinChunks: [oversizeHeader]
        )

        #expect(result.status == 1)
        var stdout = result.stdout
        let reply = try MessageFraming.decode(&stdout)
        #expect(reply == Data(#"{"error":"message-too-large"}"#.utf8))
        #expect(stdout.isEmpty)
    }

    @Test func truncatedHeaderAndTruncatedBodyExitOneWithZeroStdout() async throws {
        let host = try #require(compiledHostBinary(), "build vaultkeep-browser-host first")
        let tempSocket = "/tmp/vkb-\(UUID().uuidString.prefix(8))/unused.sock"

        let truncatedHeader = try await runHostProcess(
            host: host,
            arguments: ["--socket", tempSocket],
            stdinChunks: [Data([0x05, 0x00])]
        )
        #expect(truncatedHeader.status == 1)
        #expect(truncatedHeader.stdout.isEmpty)

        let truncatedBody = try await runHostProcess(
            host: host,
            arguments: ["--socket", tempSocket],
            stdinChunks: [Data([0x0A, 0x00, 0x00, 0x00, 0x7B, 0x7D, 0x20])]
        )
        #expect(truncatedBody.status == 1)
        #expect(truncatedBody.stdout.isEmpty)
    }

    @Test func byteByByteFragmentedStdinFrameRelaysOverTempUnixSocket() async throws {
        let host = try #require(compiledHostBinary(), "build vaultkeep-browser-host first")
        let dir = "/tmp/vkb-\(UUID().uuidString.prefix(8))"
        let socketPath = "\(dir)/browser.sock"
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let expectedReply = Data(#"{"ok":true,"echo":"fragmented"}"#.utf8)
        let server = BrowserSocketServer(path: socketPath) { request in
            request == Data(#"{"action":"ping"}"#.utf8) ? expectedReply : Data(#"{"error":"unexpected"}"#.utf8)
        }
        try server.start()
        defer { server.stop() }

        let requestFrame = try MessageFraming.encode(Data(#"{"action":"ping"}"#.utf8))
        let oneByteChunks = requestFrame.map { Data([$0]) }

        let result = try await runHostProcess(
            host: host,
            arguments: [
                "chrome-extension://\(NativeHostManifest.developmentExtensionID)/",
                "--socket", socketPath,
            ],
            stdinChunks: oneByteChunks,
            chunkDelayMicroseconds: 500
        )

        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        var stdout = result.stdout
        let reply = try MessageFraming.decode(&stdout)
        #expect(reply == expectedReply)
        #expect(stdout.isEmpty)
    }
}
