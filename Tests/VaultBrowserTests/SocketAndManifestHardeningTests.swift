import Foundation
import Synchronization
import Testing
@testable import VaultBrowser

// MARK: Socket hardening

@Suite struct SocketHardeningTests {
    private static func tempSocketPath() -> String {
        "/tmp/vk-sock-\(UUID().uuidString.prefix(8))/browser.sock"
    }

    private static func getTimevalOption(_ fd: Int32, option: Int32) -> timeval {
        var tv = timeval()
        var len = socklen_t(MemoryLayout<timeval>.size)
        let rc = getsockopt(fd, SOL_SOCKET, option, &tv, &len)
        #expect(rc == 0)
        return tv
    }

    private static func getIntOption(_ fd: Int32, option: Int32) -> Int32 {
        var value: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        let rc = getsockopt(fd, SOL_SOCKET, option, &value, &len)
        #expect(rc == 0)
        return value
    }

    @Test func socketTimeoutTimevalClampsAndNormalizesBoundaries() {
        // Non-finite inputs clamp to 1 ms (never infinite 0,0 and never trap).
        for bad in [Double.nan, .infinity, -.infinity] {
            let tv = BrowserSocketServer.socketTimeoutTimeval(bad)
            #expect(tv.tv_sec == 0 && tv.tv_usec == 1_000)
        }

        // Non-positive and sub-millisecond values clamp to 1 ms.
        for small in [-10.0, -0.001, 0.0, 0.0001, 0.0009] {
            let tv = BrowserSocketServer.socketTimeoutTimeval(small)
            #expect(tv.tv_sec == 0 && tv.tv_usec == 1_000)
        }

        // Exact millisecond and fractional values preserve tv_sec and tv_usec.
        let oneMs = BrowserSocketServer.socketTimeoutTimeval(0.001)
        #expect(oneMs.tv_sec == 0 && oneMs.tv_usec == 1_000)

        let quarterSec = BrowserSocketServer.socketTimeoutTimeval(0.25)
        #expect(quarterSec.tv_sec == 0 && quarterSec.tv_usec == 250_000)

        let fractional = BrowserSocketServer.socketTimeoutTimeval(1.25)
        #expect(fractional.tv_sec == 1 && fractional.tv_usec == 250_000)

        // Microsecond carry normalizes tv_usec == 1_000_000 to (tv_sec + 1, 0).
        let carryZero = BrowserSocketServer.socketTimeoutTimeval(0.9999999)
        #expect(carryZero.tv_sec == 1 && carryZero.tv_usec == 0)

        let carryOne = BrowserSocketServer.socketTimeoutTimeval(1.9999999)
        #expect(carryOne.tv_sec == 2 && carryOne.tv_usec == 0)

        let carryCap = BrowserSocketServer.socketTimeoutTimeval(86_399.9999999)
        #expect(carryCap.tv_sec == 86_400 && carryCap.tv_usec == 0)

        // Standard defaults and upper clamp (<= 86_400 s).
        let fiveSec = BrowserSocketServer.socketTimeoutTimeval(5)
        #expect(fiveSec.tv_sec == 5 && fiveSec.tv_usec == 0)

        let thirtySec = BrowserSocketServer.socketTimeoutTimeval(30)
        #expect(thirtySec.tv_sec == 30 && thirtySec.tv_usec == 0)

        for huge in [86_400.0, 100_000.0, 1e20, Double.greatestFiniteMagnitude] {
            let tv = BrowserSocketServer.socketTimeoutTimeval(huge)
            #expect(tv.tv_sec == 86_400 && tv.tv_usec == 0)
        }
    }

    @Test func clientSocketSetsCloexecNoSigpipeSendTimeoutAndLeavesRecvUnset() throws {
        let path = Self.tempSocketPath()
        let dir = (path as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let server = BrowserSocketServer(path: path) { $0 }
        try server.start()
        defer { server.stop() }

        let client = BrowserSocketClient(path: path)
        let fd = try client.connectFirst()
        defer { close(fd) }

        let fdFlags = fcntl(fd, F_GETFD)
        #expect(fdFlags >= 0 && (fdFlags & FD_CLOEXEC) != 0)
        #expect(Self.getIntOption(fd, option: SO_NOSIGPIPE) != 0)

        let snd = Self.getTimevalOption(fd, option: SO_SNDTIMEO)
        #expect(snd.tv_sec == Int(BrowserSocketClient.sendTimeout) && snd.tv_usec == 0)

        // Interactive approval prompts must never time out on client recv.
        let rcv = Self.getTimevalOption(fd, option: SO_RCVTIMEO)
        #expect(rcv.tv_sec == 0 && rcv.tv_usec == 0)
    }

    @Test func acceptedServerSocketSetsCloexecNoSigpipeAndBothTimeouts() throws {
        // Direct helper check with a sub-second timeout on a real Unix socket pair.
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }
        _ = fcntl(pair[0], F_SETFL, fcntl(pair[0], F_GETFL) | O_NONBLOCK)
        BrowserSocketServer.configureAcceptedSocket(pair[0], timeout: 0.25)

        let statusFlags = fcntl(pair[0], F_GETFL)
        #expect(statusFlags >= 0 && (statusFlags & O_NONBLOCK) == 0)
        let fdFlags = fcntl(pair[0], F_GETFD)
        #expect(fdFlags >= 0 && (fdFlags & FD_CLOEXEC) != 0)
        #expect(Self.getIntOption(pair[0], option: SO_NOSIGPIPE) != 0)

        let subRcv = Self.getTimevalOption(pair[0], option: SO_RCVTIMEO)
        let subSnd = Self.getTimevalOption(pair[0], option: SO_SNDTIMEO)
        #expect(subRcv.tv_sec == 0 && subRcv.tv_usec == 250_000)
        #expect(subSnd.tv_sec == 0 && subSnd.tv_usec == 250_000)

        // Live server accept path check with default idle timeout (30 s).
        struct ObservedSocket: Sendable {
            var fdFlags: Int32 = 0
            var noSigpipe: Int32 = 0
            var rcvSec: Int = 0
            var rcvUsec: Int32 = 0
            var sndSec: Int = 0
            var sndUsec: Int32 = 0
        }

        let path = Self.tempSocketPath()
        let dir = (path as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let observed = Mutex<ObservedSocket?>(nil)
        let serverBox = Mutex<BrowserSocketServer?>(nil)
        let server = BrowserSocketServer(path: path) { request in
            if let server = serverBox.withLock({ $0 }), let fd = server.activeConnectionFDs().first {
                let rcv = Self.getTimevalOption(fd, option: SO_RCVTIMEO)
                let snd = Self.getTimevalOption(fd, option: SO_SNDTIMEO)
                let snap = ObservedSocket(
                    fdFlags: fcntl(fd, F_GETFD),
                    noSigpipe: Self.getIntOption(fd, option: SO_NOSIGPIPE),
                    rcvSec: rcv.tv_sec,
                    rcvUsec: rcv.tv_usec,
                    sndSec: snd.tv_sec,
                    sndUsec: snd.tv_usec
                )
                observed.withLock { $0 = snap }
            }
            return request
        }
        serverBox.withLock { $0 = server }
        try server.start()
        defer {
            server.stop()
            serverBox.withLock { $0 = nil }
        }

        let reply = try BrowserSocketClient(path: path).exchange(Data("ping".utf8))
        #expect(reply == Data("ping".utf8))

        let snap = try #require(observed.withLock { $0 })
        #expect((snap.fdFlags & FD_CLOEXEC) != 0)
        #expect(snap.noSigpipe != 0)
        #expect(snap.rcvSec == Int(BrowserSocketServer.idleTimeout) && snap.rcvUsec == 0)
        #expect(snap.sndSec == Int(BrowserSocketServer.idleTimeout) && snap.sndUsec == 0)
    }
}

// MARK: NativeHostManifest hardening

@Suite struct NativeHostManifestHardeningTests {
    private static let validID1 = String(repeating: "a", count: 32)
    private static let validID2 = String(repeating: "b", count: 32)
    private static let validID3 = String(repeating: "c", count: 32)
    private static let validHostPath = "/Applications/VaultKeep.app/Contents/MacOS/vaultkeep-browser-host"

    private static func expectELOOP(_ operation: () throws -> Void) {
        do {
            try operation()
            Issue.record("Expected POSIXError(.ELOOP), but operation succeeded")
        } catch let error as POSIXError {
            #expect(error.code == .ELOOP)
        } catch {
            Issue.record("Expected POSIXError(.ELOOP), got \(error)")
        }
    }

    @Test func rejectsEmptyExtensionIDsAndDeduplicatesInFirstSeenOrder() throws {
        #expect(throws: NativeHostManifest.Error.invalidExtensionID("")) {
            try NativeHostManifest(hostPath: Self.validHostPath, extensionIDs: [])
        }

        let manifest = try NativeHostManifest(
            hostPath: Self.validHostPath,
            extensionIDs: [Self.validID2, Self.validID1, Self.validID2, Self.validID3, Self.validID1]
        )
        #expect(manifest.allowedOrigins == [
            "chrome-extension://\(Self.validID2)/",
            "chrome-extension://\(Self.validID1)/",
            "chrome-extension://\(Self.validID3)/",
        ])

        // An invalid ID after duplicates must still fail validation.
        #expect(throws: NativeHostManifest.Error.invalidExtensionID("invalid")) {
            try NativeHostManifest(
                hostPath: Self.validHostPath,
                extensionIDs: [Self.validID1, Self.validID1, "invalid"]
            )
        }
    }

    @Test func rejectsEmptyRelativeAndControlCharHostPaths() throws {
        let invalidPaths = [
            "",
            "relative/vaultkeep-browser-host",
            "/usr/bin/host\0evil",
            "/usr/bin/host\n",
            "/usr/bin/host\r",
            "/usr/bin/host\t",
            "/usr/bin/host\u{0001}",
            "/usr/bin/host\u{001F}",
            "/usr/bin/host\u{007F}",
        ]
        for path in invalidPaths {
            #expect(throws: NativeHostManifest.Error.relativeHostPath(path)) {
                try NativeHostManifest(hostPath: path, extensionIDs: [Self.validID1])
            }
        }

        // Spaces and non-ASCII Unicode paths remain valid.
        let spaced = try NativeHostManifest(hostPath: "/Applications/My Folder/host", extensionIDs: [Self.validID1])
        #expect(spaced.path == "/Applications/My Folder/host")
    }

    @Test func stripTrailingSlashesPreservesRootAndNormalizesDirectories() {
        #expect(NativeHostManifest.stripTrailingSlashes("/") == "/")
        #expect(NativeHostManifest.stripTrailingSlashes("///") == "/")
        #expect(NativeHostManifest.stripTrailingSlashes("/a/b/NativeMessagingHosts/") == "/a/b/NativeMessagingHosts")
        #expect(NativeHostManifest.stripTrailingSlashes("/a/b/NativeMessagingHosts///") == "/a/b/NativeMessagingHosts")
        #expect(NativeHostManifest.stripTrailingSlashes("/a/b/file.json") == "/a/b/file.json")
    }

    @Test func refuseSymlinkDetectsSymlinkDirectoryEvenWithTrailingSlash() throws {
        let root = URL(filePath: "/tmp/vk-sym-dir-\(UUID().uuidString)", directoryHint: .isDirectory)
        let realTarget = root.appending(path: "real-target", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)

        let liveLink = root.appending(path: "live-link", directoryHint: .isDirectory)
        #expect(liveLink.path(percentEncoded: false).hasSuffix("/"))
        #expect(symlink(realTarget.path(percentEncoded: false), NativeHostManifest.stripTrailingSlashes(liveLink.path(percentEncoded: false))) == 0)
        Self.expectELOOP { try NativeHostManifest.refuseSymlink(at: liveLink) }

        let danglingLink = root.appending(path: "dangling-link", directoryHint: .isDirectory)
        #expect(danglingLink.path(percentEncoded: false).hasSuffix("/"))
        #expect(symlink("/tmp/vk-nonexistent-\(UUID().uuidString)", NativeHostManifest.stripTrailingSlashes(danglingLink.path(percentEncoded: false))) == 0)
        Self.expectELOOP { try NativeHostManifest.refuseSymlink(at: danglingLink) }
    }

    @Test func installAndUninstallRejectLiveAndDanglingSymlinkedHostsDirectory() throws {
        let manifest = try NativeHostManifest(hostPath: Self.validHostPath, extensionIDs: [Self.validID1])

        // 1. Live symlinked NativeMessagingHosts directory
        do {
            let root = URL(filePath: "/tmp/vk-hosts-live-\(UUID().uuidString)", directoryHint: .isDirectory)
            let targetDir = root.appending(path: "outside-dir", directoryHint: .isDirectory)
            let chromeProfile = root.appending(path: "Google/Chrome", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: chromeProfile, withIntermediateDirectories: true)

            let hostsDir = chromeProfile.appending(path: "NativeMessagingHosts", directoryHint: .notDirectory)
            #expect(symlink(targetDir.path(percentEncoded: false), hostsDir.path(percentEncoded: false)) == 0)

            // Confirm URL.deletingLastPathComponent() produces the trailing-slash form.
            let manifestURL = NativeHostManifest.manifestURL(for: .chrome, applicationSupport: root)
            #expect(manifestURL.deletingLastPathComponent().path(percentEncoded: false).hasSuffix("/"))

            Self.expectELOOP { _ = try manifest.install(applicationSupport: root) }
            #expect(!FileManager.default.fileExists(atPath: targetDir.appending(path: "\(NativeHostManifest.hostName).json").path(percentEncoded: false)))

            // Even if a file exists inside the target dir, uninstall must refuse the symlinked hosts dir.
            let victim = targetDir.appending(path: "\(NativeHostManifest.hostName).json")
            try Data("keep".utf8).write(to: victim)
            Self.expectELOOP { _ = try NativeHostManifest.uninstall(applicationSupport: root) }
            #expect(try Data(contentsOf: victim) == Data("keep".utf8))
        }

        // 2. Dangling symlinked NativeMessagingHosts directory
        do {
            let root = URL(filePath: "/tmp/vk-hosts-dangling-\(UUID().uuidString)", directoryHint: .isDirectory)
            let chromeProfile = root.appending(path: "Google/Chrome", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: chromeProfile, withIntermediateDirectories: true)

            let hostsDir = chromeProfile.appending(path: "NativeMessagingHosts", directoryHint: .notDirectory)
            #expect(symlink("/tmp/vk-missing-target-\(UUID().uuidString)", hostsDir.path(percentEncoded: false)) == 0)

            Self.expectELOOP { _ = try manifest.install(applicationSupport: root) }
            Self.expectELOOP { _ = try NativeHostManifest.uninstall(applicationSupport: root) }
        }
    }

    @Test func installAndUninstallRejectLiveAndDanglingSymlinkedManifestFile() throws {
        let manifest = try NativeHostManifest(hostPath: Self.validHostPath, extensionIDs: [Self.validID1])

        // 1. Live symlinked manifest file
        do {
            let root = URL(filePath: "/tmp/vk-file-live-\(UUID().uuidString)", directoryHint: .isDirectory)
            let victim = root.appending(path: "victim.json")
            let url = NativeHostManifest.manifestURL(for: .chrome, applicationSupport: root)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("do-not-touch".utf8).write(to: victim)
            #expect(symlink(victim.path(percentEncoded: false), url.path(percentEncoded: false)) == 0)

            Self.expectELOOP { _ = try manifest.install(applicationSupport: root) }
            #expect(try Data(contentsOf: victim) == Data("do-not-touch".utf8))

            Self.expectELOOP { _ = try NativeHostManifest.uninstall(applicationSupport: root) }
            #expect(try Data(contentsOf: victim) == Data("do-not-touch".utf8))
        }

        // 2. Dangling symlinked manifest file (FileManager.fileExists returns false here; lstat must catch it!)
        do {
            let root = URL(filePath: "/tmp/vk-file-dangling-\(UUID().uuidString)", directoryHint: .isDirectory)
            let url = NativeHostManifest.manifestURL(for: .chrome, applicationSupport: root)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(symlink("/tmp/vk-missing-file-\(UUID().uuidString)", url.path(percentEncoded: false)) == 0)
            #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))

            Self.expectELOOP { _ = try manifest.install(applicationSupport: root) }
            Self.expectELOOP { _ = try NativeHostManifest.uninstall(applicationSupport: root) }
        }
    }

    @Test func uninstallIsIdempotentWorksUnderTmpAndSkipsNonRegularFiles() throws {
        // Using /tmp (which is a symlink to /private/tmp on macOS) proves ancestors are never falsely rejected.
        let root = URL(filePath: "/tmp/vk-idem-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        // Missing root -> returns empty cleanly.
        #expect(try NativeHostManifest.uninstall(applicationSupport: root).isEmpty)

        // Install, uninstall, uninstall again.
        let manifest = try NativeHostManifest(hostPath: Self.validHostPath, extensionIDs: [Self.validID1])
        let written = try manifest.install(applicationSupport: root)
        #expect(written.count == 1)
        #expect(try NativeHostManifest.uninstall(applicationSupport: root) == written)
        #expect(try NativeHostManifest.uninstall(applicationSupport: root).isEmpty)

        // A directory occupying the manifest path is not S_IFREG and must be left untouched.
        let manifestDir = NativeHostManifest.manifestURL(for: .chrome, applicationSupport: root)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        #expect(try NativeHostManifest.uninstall(applicationSupport: root).isEmpty)
        var st = stat()
        #expect(lstat(manifestDir.path(percentEncoded: false), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR)
    }
}
