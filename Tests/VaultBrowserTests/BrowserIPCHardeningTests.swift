import Foundation
import Synchronization
import Testing
@testable import VaultBrowser
@testable import VaultCore

// MARK: - BrowserService IPC Hardening

@MainActor @Suite struct BrowserServiceHardeningTests {
    private static func makeProvider() throws -> TestProvider {
        let vault = try UnlockedVault.create(
            password: "pw",
            kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        )
        return TestProvider(vault)
    }

    @Test func capsPerClientNoncesPreservesReplayAndRecoversAfterExpiry() async throws {
        let provider = try Self.makeProvider()
        let key = Data((1...32).map { UInt8($0) })
        let clientID = "client-flood"
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: clientID, name: "Firefox", key: key, associatedAt: currentTime)],
            approveAssociation: { _ in false },
            confirmSave: { _ in .decline },
            now: { currentTime }
        )

        var firstRequest: BrowserRequest?
        for i in 0..<BrowserService.maxNoncesPerClient {
            let nonce = String(format: "nonce-%016d", i)
            let req = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                                nonce: nonce, date: currentTime)
            if firstRequest == nil { firstRequest = req }
            #expect(await service.handle(req).error == nil)
        }
        #expect(service.seenNonces[clientID]?.count == BrowserService.maxNoncesPerClient)

        // Fresh nonce beyond cap is denied without growing seenNonces.
        let overflow = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                                 nonce: "nonce-overflow-00001", date: currentTime)
        #expect(await service.handle(overflow).error == .denied)
        #expect(service.seenNonces[clientID]?.count == BrowserService.maxNoncesPerClient)

        // Genuine replay of an earlier nonce is still rejected as .replayedNonce even while at cap.
        #expect(await service.handle(firstRequest!).error == .replayedNonce)

        // Advancing past maxClockSkew prunes expired nonces and allows fresh traffic again.
        currentTime = currentTime.addingTimeInterval(BrowserService.maxClockSkew + 1)
        let afterExpiry = try BrowserRequest.signed(.status, clientID: clientID, key: key, payload: BrowserPayload.Empty(),
                                                    nonce: "nonce-after-expiry-1", date: currentTime)
        #expect(await service.handle(afterExpiry).error == nil)
        #expect(service.seenNonces[clientID]?.count == 1)
    }

    @Test func capsUnapprovedClientsWithoutBlockingApprovedClients() async throws {
        let provider = try Self.makeProvider()
        let approvedKey = Data((1...32).map { UInt8($0) })
        let approvedID = "approved-client"
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var promptCount = 0
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: approvedID, name: "Chrome", key: approvedKey, associatedAt: currentTime)],
            approveAssociation: { _ in promptCount += 1; return false },
            confirmSave: { _ in .decline },
            now: { currentTime }
        )

        var firstUnapprovedRequest: BrowserRequest?
        for i in 0..<BrowserService.maxUnapprovedClients {
            let key = Data(repeating: UInt8((i % 250) + 1), count: 32)
            let clientID = String(format: "unapproved-%04d", i)
            let req = try BrowserRequest.signed(
                .associate,
                clientID: clientID,
                key: key,
                payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: "Browser \(i)"),
                nonce: String(format: "unapproved-nonce-%04d", i),
                date: currentTime
            )
            if firstUnapprovedRequest == nil { firstUnapprovedRequest = req }
            #expect(await service.handle(req).error == .denied)
        }
        #expect(promptCount == BrowserService.maxUnapprovedClients)
        #expect(service.seenNonces.count == BrowserService.maxUnapprovedClients)

        // 65th distinct unapproved client is rejected before prompt and without growing seenNonces.
        let extraKey = Data(repeating: 0xAA, count: 32)
        let extraReq = try BrowserRequest.signed(
            .associate,
            clientID: "unapproved-overflow",
            key: extraKey,
            payload: BrowserPayload.Associate(key: extraKey.base64EncodedString(), name: "Overflow"),
            nonce: "unapproved-overflow-1",
            date: currentTime
        )
        #expect(await service.handle(extraReq).error == .denied)
        #expect(promptCount == BrowserService.maxUnapprovedClients)
        #expect(service.seenNonces["unapproved-overflow"] == nil)
        #expect(service.seenNonces.count == BrowserService.maxUnapprovedClients)

        // Replaying a tracked unapproved client's nonce still yields .replayedNonce.
        #expect(await service.handle(firstUnapprovedRequest!).error == .replayedNonce)

        // Already-approved clients continue working normally during an unapproved-client flood.
        let statusReq = try BrowserRequest.signed(
            .status,
            clientID: approvedID,
            key: approvedKey,
            payload: BrowserPayload.Empty(),
            nonce: "approved-status-0001",
            date: currentTime
        )
        let status = try await service.handle(statusReq).result(BrowserResult.Status.self, key: approvedKey, nonce: statusReq.nonce)
        #expect(status.state == .unlocked)

        // After skew window expires, unapproved client slots are reclaimed.
        currentTime = currentTime.addingTimeInterval(BrowserService.maxClockSkew + 1)
        let afterExpiry = try BrowserRequest.signed(
            .associate,
            clientID: "unapproved-after",
            key: extraKey,
            payload: BrowserPayload.Associate(key: extraKey.base64EncodedString(), name: "Fresh"),
            nonce: "unapproved-after-001",
            date: currentTime
        )
        #expect(await service.handle(afterExpiry).error == .denied)
        #expect(promptCount == BrowserService.maxUnapprovedClients + 1)
    }

    @Test func concurrentUnapprovedAssociateRejectedWithoutGrowingSeenNonces() async throws {
        let provider = try Self.makeProvider()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let approvedKey = Data(repeating: 3, count: 32)
        let approvedID = "existing-client"
        var pendingContinuation: CheckedContinuation<Bool, Never>?
        var promptStarted = false
        let service = BrowserService(
            provider: provider,
            clients: [BrowserClient(id: approvedID, name: "Existing", key: approvedKey, associatedAt: now)],
            approveAssociation: { _ in
                promptStarted = true
                return await withCheckedContinuation { continuation in
                    pendingContinuation = continuation
                }
            },
            confirmSave: { _ in .decline },
            now: { now }
        )

        let firstKey = Data(repeating: 11, count: 32)
        let firstReq = try BrowserRequest.signed(
            .associate,
            clientID: "first-client",
            key: firstKey,
            payload: BrowserPayload.Associate(key: firstKey.base64EncodedString(), name: "Firefox"),
            nonce: "first-client-nonce-1",
            date: now
        )
        let pendingTask = Task { await service.handle(firstReq) }
        while !promptStarted {
            await Task.yield()
        }
        #expect(service.seenNonces.keys.sorted() == ["first-client"])

        // Concurrent unapproved association is denied BEFORE seenNonces is touched.
        let secondKey = Data(repeating: 12, count: 32)
        let secondReq = try BrowserRequest.signed(
            .associate,
            clientID: "second-client",
            key: secondKey,
            payload: BrowserPayload.Associate(key: secondKey.base64EncodedString(), name: "Intruder"),
            nonce: "second-client-nonce1",
            date: now
        )
        #expect(await service.handle(secondReq).error == .denied)
        #expect(service.seenNonces["second-client"] == nil)

        // Already-approved client re-associating with the same key still succeeds while another prompt is pending.
        let reassociate = try BrowserRequest.signed(
            .associate,
            clientID: approvedID,
            key: approvedKey,
            payload: BrowserPayload.Associate(key: approvedKey.base64EncodedString(), name: "Existing"),
            nonce: "existing-reassoc-001",
            date: now
        )
        let reassocResult = try await service.handle(reassociate)
            .result(BrowserResult.Associate.self, key: approvedKey, nonce: reassociate.nonce)
        #expect(reassocResult.clientID == approvedID)

        pendingContinuation?.resume(returning: true)
        let firstResponse = await pendingTask.value
        let assocResult = try firstResponse.result(BrowserResult.Associate.self, key: firstKey, nonce: firstReq.nonce)
        #expect(assocResult.clientID == "first-client")
    }

    @Test func validatesAssociationNamesAgainstControlCharsNewlinesAndWhitespace() async throws {
        let provider = try Self.makeProvider()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var promptedNames: [String] = []
        let service = BrowserService(
            provider: provider,
            approveAssociation: { req in promptedNames.append(req.name); return true },
            confirmSave: { _ in .decline },
            now: { now }
        )

        let badNames = [
            "",
            "   ",
            "\t",
            "Chrome\nSpoofed",
            "Chrome\r\nSpoofed",
            "Chrome\0Null",
            "Chrome\u{2028}LineSep",
            "Chrome\u{2029}ParaSep",
            "\u{0007}Bell",
            String(repeating: "a", count: 101),
        ]
        for (idx, badName) in badNames.enumerated() {
            let key = Data(repeating: UInt8(idx + 20), count: 32)
            let req = try BrowserRequest.signed(
                .associate,
                clientID: "bad-name-\(idx)",
                key: key,
                payload: BrowserPayload.Associate(key: key.base64EncodedString(), name: badName),
                nonce: String(format: "bad-name-nonce-%05d", idx),
                date: now
            )
            #expect(await service.handle(req).error == .badRequest, "Expected badRequest for \(badName.debugDescription)")
        }
        #expect(promptedNames.isEmpty)

        // Trimmed valid name and exact 100-char boundary succeed.
        let goodKey = Data(repeating: 55, count: 32)
        let trimmedReq = try BrowserRequest.signed(
            .associate,
            clientID: "good-client-1",
            key: goodKey,
            payload: BrowserPayload.Associate(key: goodKey.base64EncodedString(), name: "  Firefox on Mac  "),
            nonce: "good-name-nonce-0001",
            date: now
        )
        let trimmedRes = try await service.handle(trimmedReq)
            .result(BrowserResult.Associate.self, key: goodKey, nonce: trimmedReq.nonce)
        #expect(trimmedRes.clientID == "good-client-1")
        #expect(promptedNames == ["Firefox on Mac"])
        #expect(service.clients.first(where: { $0.id == "good-client-1" })?.name == "Firefox on Mac")

        let maxName = String(repeating: "b", count: 100)
        let maxKey = Data(repeating: 56, count: 32)
        let maxReq = try BrowserRequest.signed(
            .associate,
            clientID: "good-client-2",
            key: maxKey,
            payload: BrowserPayload.Associate(key: maxKey.base64EncodedString(), name: maxName),
            nonce: "good-name-nonce-0002",
            date: now
        )
        #expect(await service.handle(maxReq).error == nil)
    }

    @Test func webOriginRejectsMaliciousURLsAndFormatsValidOrigins() async throws {
        // Valid origins (including IPv6, IPv4-mapped IPv6, punycode, and IDN)
        #expect(BrowserService.webOrigin("https://www.shop.com:8443/signup?x=1") == "https://www.shop.com:8443")
        #expect(BrowserService.webOrigin("http://localhost:3000/login") == "http://localhost:3000")
        #expect(BrowserService.webOrigin("https://EXAMPLE.COM./path") == "https://example.com")
        #expect(BrowserService.webOrigin("https://[::1]:8443/login") == "https://[::1]:8443")
        #expect(BrowserService.webOrigin("http://[::1]/") == "http://[::1]")
        #expect(BrowserService.webOrigin("https://[2001:db8::1]/session") == "https://[2001:db8::1]")
        #expect(BrowserService.webOrigin("https://[::ffff:192.0.2.1]/login") == "https://[::ffff:192.0.2.1]")
        let punycodeOrigin = BrowserService.webOrigin("https://xn--mnchen-3ya.de/login")
        #expect(punycodeOrigin == "https://münchen.de" || punycodeOrigin == "https://xn--mnchen-3ya.de")
        #expect(BrowserService.webOrigin("https://m%C3%BCnchen.de/login") == "https://münchen.de")
        #expect(BrowserService.webOrigin("https://münchen.de/login") == "https://münchen.de")

        // Rejected: userinfo, ASCII percent-escape smuggling, invalid IPv6, invalid ports, bad dots, control/whitespace, bad schemes
        let rejected = [
            "https://user:pass@example.com",
            "https://user@example.com",
            "https://bank.com@evil.com/login",
            "https://@evil.com/login",
            "https://:@evil.com/login",
            "https://evil.com%40bank.com/login",
            "https://bank.com%2fevil.com/login",
            "https://bank.com%3fevil.com/login",
            "https://bank.com%23evil.com/login",
            "https://evil%5cbank.com/login",
            "https://evil%3abank.com/login",
            "https://evil%2ebank.com/login",
            "https://evil%ZZ.com/login",
            "https://[not-ipv6]/login",
            "https://[1234]/login",
            "https://[]/login",
            "https://example.com:0/login",
            "https://example.com:65536/login",
            "https://example.com:99999/login",
            "https://example.com../login",
            "https://.example.com/login",
            "https://./login",
            "https://a..b.com/login",
            "https://evil%00.com/login",
            "https://evil%20.com/login",
            "https://evil%0d%0a.com/login",
            "https://evil.com\n",
            "https://evil\u{0000}.com",
            "https://evil\u{2028}.com",
            "ftp://example.com/file",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "example.com",
        ]
        for url in rejected {
            #expect(BrowserService.webOrigin(url) == nil, "Expected nil webOrigin for \(url)")
        }

        // End-to-end verification that getLogins and saveLogin reject hardened origins with .badRequest.
        let h = try Harness()
        for url in ["https://@evil.com", "https://example.com:0", "https://example.com.."] {
            let getReq = try h.request(.getLogins, BrowserPayload.Logins(url: url))
            #expect(await h.service.handle(getReq).error == .badRequest, "\(url)")
            let saveReq = try h.request(.saveLogin, BrowserPayload.SaveLogin(url: url, username: "u", password: "p"))
            #expect(await h.service.handle(saveReq).error == .badRequest, "\(url)")
        }
    }
}

// MARK: - Socket & Framing Hardening

@Suite struct SocketAndFramingHardeningTests {
    @Test func socketTimeoutPreservesFractionalValuesAndNeverTruncatesToInfinite() {
        let tenSeconds = BrowserSocketServer.socketTimeout(10)
        #expect(tenSeconds.tv_sec == 10 && tenSeconds.tv_usec == 0)

        let hundredMs = BrowserSocketServer.socketTimeout(0.1)
        #expect(hundredMs.tv_sec == 0 && hundredMs.tv_usec == 100_000)

        // Sub-millisecond, zero, and negative values clamp to 1 ms, never {0, 0}.
        for tiny in [0.0001, 0.0, -5.0] {
            let tv = BrowserSocketServer.socketTimeout(tiny)
            #expect(tv.tv_sec == 0 && tv.tv_usec == 1_000, "Failed for \(tiny)")
        }

        // Rounding near 1.0 s normalizes tv_usec == 1_000_000 into {1, 0}.
        let almostOne = BrowserSocketServer.socketTimeout(0.999_999_9)
        #expect(almostOne.tv_sec == 1 && almostOne.tv_usec == 0)

        // Non-finite falls back to default writeTimeout.
        let nanTimeout = BrowserSocketServer.socketTimeout(.nan)
        #expect(nanTimeout.tv_sec == Int(BrowserSocketServer.writeTimeout) && nanTimeout.tv_usec == 0)
    }

    @Test func configureAcceptedSocketSetsSendAndReceiveTimeouts() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }

        BrowserSocketServer.configureAcceptedSocket(fds[0], readTimeout: BrowserSocketServer.idleTimeout, writeTimeout: 0.15)

        var rcv = timeval()
        var rcvLen = socklen_t(MemoryLayout<timeval>.size)
        #expect(getsockopt(fds[0], SOL_SOCKET, SO_RCVTIMEO, &rcv, &rcvLen) == 0)
        #expect(rcv.tv_sec == Int(BrowserSocketServer.idleTimeout) && rcv.tv_usec == 0)

        var snd = timeval()
        var sndLen = socklen_t(MemoryLayout<timeval>.size)
        #expect(getsockopt(fds[0], SOL_SOCKET, SO_SNDTIMEO, &snd, &sndLen) == 0)
        #expect(snd.tv_sec == 0 && snd.tv_usec == 150_000)

        var noSigPipe: Int32 = 0
        var noSigPipeLen = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, &noSigPipeLen) == 0)
        #expect(noSigPipe != 0)
    }

    @Test func stalledReaderTimesOutQuicklyViaSendTimeout() async throws {
        let path = "/tmp/vkb-snd-\(UUID().uuidString.prefix(8))/browser.sock"
        let dir = (path as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let largePayload = Data(repeating: 0x41, count: 512 * 1024)
        let handlerEntered = Mutex(false)
        let server = BrowserSocketServer(path: path, writeTimeout: 0.05) { request in
            if request == Data("stall".utf8) {
                handlerEntered.withLock { $0 = true }
                return largePayload
            }
            return Data("ok".utf8)
        }
        try server.start()
        defer { server.stop() }

        // Open a raw Unix client that sends "stall" and never reads the 512 KiB reply.
        let address = try SocketAddress(path)
        let stalledFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(stalledFD >= 0)
        defer { close(stalledFD) }
        #expect(address.withSockaddr { connect(stalledFD, $0, $1) } == 0)

        let start = ContinuousClock.now
        try FrameChannel(fd: stalledFD).writeFrame(Data("stall".utf8))

        // Wait up to 500 ms for the handler to run and SO_SNDTIMEO (50 ms) to abort the stalled write and reap the fd.
        var reaped = false
        while ContinuousClock.now - start < .milliseconds(500) {
            if handlerEntered.withLock({ $0 }) && server.activeConnectionCount == 0 {
                reaped = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - start
        #expect(reaped, "Stalled connection was not closed within 500 ms (elapsed: \(elapsed))")
        #expect(elapsed < .milliseconds(500))

        // Server remains healthy and serves subsequent clients immediately.
        #expect(try BrowserSocketClient(path: path).exchange(Data("ping".utf8)) == Data("ok".utf8))
    }

    @Test func writeFrameReportsBrokenPipeWhenPeerCloses() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        var on: Int32 = 1
        setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        close(fds[1])
        defer { close(fds[0]) }

        #expect(throws: FramingError.io(EPIPE)) {
            try FrameChannel(fd: fds[0]).writeFrame(Data("hello".utf8))
        }
    }
}

// MARK: - Firefox Native Host Manifest & CLI

@Suite struct FirefoxNativeHostManifestTests {
    @Test func validatesFirefoxAddOnIDs() {
        #expect(FirefoxNativeHostManifest.developmentAddOnID == "vaultkeep@vaultkeep.dev")

        let valid = [
            "vaultkeep@vaultkeep.dev",
            "dev.vaultkeep_1-beta@sub.example.co.uk",
            "{daf44bf7-a45e-4450-979c-91cf07434c3d}",
            "{DAF44BF7-A45E-4450-979C-91CF07434C3D}",
        ]
        for id in valid {
            #expect(FirefoxNativeHostManifest.validateAddOnID(id), "Expected valid add-on ID: \(id)")
        }

        let invalid = [
            "",
            "vaultkeep",
            "@vaultkeep.dev",
            "vaultkeep@",
            "vaultkeep@localhost",
            "vaultkeep@.dev",
            "vaultkeep@dev.",
            "vaultkeep@a..b.dev",
            ".vaultkeep@vaultkeep.dev",
            "vaultkeep.@vaultkeep.dev",
            "a@b@c.dev",
            "vault keep@vaultkeep.dev",
            "vaultkeep@vaultkeep.dev\n",
            "vaultkeep@vaultkeep.dev\0",
            "../evil@vaultkeep.dev",
            "vaultkeep@-bad.dev",
            "vaultkeep@bad-.dev",
            "daf44bf7-a45e-4450-979c-91cf07434c3d",
            "{not-a-uuid}",
            "{daf44bf7-a45e-4450-979c-91cf07434c3}",
            "{daf44bf7-a45e-4450-979c-91cf07434c3z}",
            String(repeating: "a", count: 250) + "@b.dev",
        ]
        for id in invalid {
            #expect(!FirefoxNativeHostManifest.validateAddOnID(id), "Expected invalid add-on ID: \(id.debugDescription)")
        }
    }

    @Test func installsFormatsAndIdempotentlyUninstallsManifest() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "vkb-ff-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let expectedURL = FirefoxNativeHostManifest.manifestURL(applicationSupport: root)
        #expect(expectedURL.path(percentEncoded: false).hasSuffix("Mozilla/NativeMessagingHosts/dev.vaultkeep.browser.json"))

        // Idempotent uninstall when absent returns empty array cleanly.
        #expect(try FirefoxNativeHostManifest.uninstall(applicationSupport: root) == [])

        let hostPath = "/Applications/VaultKeep.app/Contents/MacOS/vaultkeep-browser-host"
        let written = try FirefoxNativeHostManifest.install(
            hostPath: hostPath,
            addOnIDs: [FirefoxNativeHostManifest.developmentAddOnID],
            applicationSupport: root
        )
        #expect(written == [expectedURL])

        let data = try Data(contentsOf: expectedURL)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["name"] as? String == "dev.vaultkeep.browser")
        #expect(json["description"] as? String == "VaultKeep browser integration")
        #expect(json["path"] as? String == hostPath)
        #expect(json["type"] as? String == "stdio")
        #expect(json["allowed_extensions"] as? [String] == ["vaultkeep@vaultkeep.dev"])
        #expect(json["allowed_origins"] == nil)

        // Uninstall removes the manifest, and a second uninstall returns [].
        #expect(try FirefoxNativeHostManifest.uninstall(applicationSupport: root) == [expectedURL])
        #expect(!FileManager.default.fileExists(atPath: expectedURL.path(percentEncoded: false)))
        #expect(try FirefoxNativeHostManifest.uninstall(applicationSupport: root) == [])
    }

    @Test func rejectsInvalidAddOnIDsAndRelativeHostPaths() {
        #expect(throws: FirefoxNativeHostManifest.Error.relativeHostPath) {
            try FirefoxNativeHostManifest.manifestJSON(hostPath: "relative/host", addOnIDs: [FirefoxNativeHostManifest.developmentAddOnID])
        }
        #expect(throws: FirefoxNativeHostManifest.Error.invalidAddOnID) {
            try FirefoxNativeHostManifest.manifestJSON(hostPath: "/usr/local/bin/host", addOnIDs: [])
        }
        #expect(throws: FirefoxNativeHostManifest.Error.invalidAddOnID) {
            try FirefoxNativeHostManifest.manifestJSON(hostPath: "/usr/local/bin/host", addOnIDs: ["bad-id"])
        }
    }

    @Test func browserHostBinarySmokeTestForFirefoxFlagsAndRelay() throws {
        // Locate vaultkeep-browser-host built alongside SwiftPM test products.
        let packageRoot = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appending(path: ".build/arm64-apple-macosx/debug/vaultkeep-browser-host"),
            packageRoot.appending(path: ".build/x86_64-apple-macosx/debug/vaultkeep-browser-host"),
            packageRoot.appending(path: ".build/debug/vaultkeep-browser-host"),
        ]
        guard let hostBinary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }) else {
            return
        }

        // 1. --help documents --firefox-id
        let help = try runHost(hostBinary, args: ["--help"])
        #expect(help.status == 0)
        #expect(help.stdout.contains("--firefox-id"))
        #expect(help.stdout.contains("--extension-id"))

        // 2. Bare `install` with neither flag fails with usage (exit 2) without writing anything.
        let bareInstall = try runHost(hostBinary, args: ["install"])
        #expect(bareInstall.status == 2)
        #expect(bareInstall.stderr.contains("--firefox-id"))

        // 3. Invalid `--firefox-id` fails with exit 2 before touching disk.
        let badFirefox = try runHost(hostBinary, args: ["install", "--firefox-id", "not-valid"])
        #expect(badFirefox.status == 2)
        #expect(badFirefox.stderr.contains("install failed"))

        // 4. Relay works when invoked with Firefox's positional manifest-path & add-on ID arguments.
        let sockPath = "/tmp/vkb-cli-\(UUID().uuidString.prefix(8))/browser.sock"
        let sockDir = (sockPath as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        let server = BrowserSocketServer(path: sockPath) { _ in Data(#"{"ok":true}"#.utf8) }
        try server.start()
        defer { server.stop() }

        let process = Process()
        process.executableURL = hostBinary
        process.arguments = ["/tmp/dev.vaultkeep.browser.json", FirefoxNativeHostManifest.developmentAddOnID, "--socket", sockPath]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        try process.run()

        let frame = try MessageFraming.encode(Data(#"{"ping":1}"#.utf8))
        stdinPipe.fileHandleForWriting.write(frame)
        try stdinPipe.fileHandleForWriting.close()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        var replyBuffer = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let decoded = try MessageFraming.decode(&replyBuffer)
        #expect(decoded == Data(#"{"ok":true}"#.utf8))
    }

    private func runHost(_ binary: URL, args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = binary
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, out, err)
    }
}
