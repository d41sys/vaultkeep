import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

/// Root of the package, from this file's location.
private let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

// MARK: Unsigned builds

@Suite struct UnsignedSocketPathTests {
    @Test func appAndHostAgreeWithoutTheAppGroupEntitlement() {
        // The test runner is ad-hoc signed, like the dev bundle: no app group.
        #expect(!BrowserConfiguration.isEntitled(toAppGroup: BrowserConfiguration.appGroupID))
        let app = BrowserConfiguration.defaultSocketPath(environment: [:])
        #expect(app == BrowserConfiguration.developmentSocketPath)
        #expect(app.hasSuffix("/Library/Application Support/VaultKeep/browser.sock"))
        #expect(BrowserConfiguration.hostSocketPaths(environment: [:]) ==
                [BrowserConfiguration.developmentSocketPath, BrowserConfiguration.groupSocketPath()])
        // Fits in sockaddr_un.sun_path.
        #expect((try? SocketAddress(app)) != nil)
    }

    @Test func environmentOverridesBothSides() {
        let env = [BrowserConfiguration.socketPathEnvironmentKey: "/tmp/x.sock"]
        #expect(BrowserConfiguration.defaultSocketPath(environment: env) == "/tmp/x.sock")
        #expect(BrowserConfiguration.hostSocketPaths(environment: env) == ["/tmp/x.sock"])
    }

    @Test func clientSkipsMissingAndStaleSocketsAndUsesTheLiveOne() throws {
        let dir = "/tmp/vkb-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let stalePath = "\(dir)/stale.sock", livePath = "\(dir)/live.sock"
        // A socket file nobody listens on, as a crashed dev build leaves behind.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(try SocketAddress(stalePath).withSockaddr { bind(stale, $0, $1) } == 0)
        close(stale)
        let server = BrowserSocketServer(path: livePath) { $0 }
        try server.start()
        defer { server.stop() }
        let client = BrowserSocketClient(paths: ["\(dir)/missing.sock", stalePath, livePath])
        #expect(try client.exchange(Data("ping".utf8)) == Data("ping".utf8))
        #expect(throws: BrowserSocketError.appNotRunning) {
            try BrowserSocketClient(paths: ["\(dir)/missing.sock", stalePath]).exchange(Data("ping".utf8))
        }
    }

    @Test func developmentExtensionIDMatchesTheManifestKey() throws {
        let manifest = try JSONSerialization.jsonObject(
            with: Data(contentsOf: packageRoot.appending(path: "Extensions/Chrome/manifest.json"))) as! [String: Any]
        let key = try #require(manifest["key"] as? String)
        #expect(NativeHostManifest.extensionID(manifestKey: key) == NativeHostManifest.developmentExtensionID)
        _ = try NativeHostManifest(hostPath: "/x", extensionIDs: [NativeHostManifest.developmentExtensionID])
    }
}

// MARK: Built host binary, driven the way Chrome drives it

/// The `vaultkeep-browser-host` product next to this test bundle (same build directory).
private func hostBinary() -> URL? {
    let candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() }
        + [packageRoot.appending(path: ".build/debug")]
    return candidates.map { $0.appending(path: "vaultkeep-browser-host") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
}

/// Chrome's side of one native-messaging connection: stdin/stdout pipes to a spawned host process.
private final class ChromeConnection: @unchecked Sendable {
    let process = Process()
    private let toHost = Pipe(), fromHost = Pipe()

    /// With `socketPath` nil the host gets exactly what Chrome gives it: the origin argument and no socket override,
    /// so it must find the app's socket by itself.
    init(host: URL, socketPath: String?, useSocketFlag: Bool = false) throws {
        process.executableURL = host
        // Chrome passes the caller's origin as the only argument; --socket is accepted for CLI/test use.
        process.arguments = ["chrome-extension://\(NativeHostManifest.developmentExtensionID)/"]
            + (useSocketFlag ? ["--socket", socketPath!] : [])
        var environment = ProcessInfo.processInfo.environment
        environment[BrowserConfiguration.socketPathEnvironmentKey] = useSocketFlag ? nil : socketPath
        process.environment = environment
        process.standardInput = toHost
        process.standardOutput = fromHost
        try process.run()
    }

    /// Writes one length-prefixed JSON message to the host's stdin and reads the host's framed reply.
    func send(_ message: Data) async throws -> Data {
        let input = toHost.fileHandleForWriting.fileDescriptor, output = fromHost.fileHandleForReading.fileDescriptor
        return try await Task.detached {
            try FrameChannel(fd: input).writeFrame(message)
            guard let reply = try FrameChannel(fd: output).readFrame() else { throw FramingError.truncated }
            return reply
        }.value
    }

    /// Closes stdin like Chrome does when the port disconnects; returns the host's exit status.
    func close() async -> Int32 {
        try? toHost.fileHandleForWriting.close()
        let process = process
        return await Task.detached { process.waitUntilExit(); return process.terminationStatus }.value
    }
}

@MainActor @Suite struct BuiltHostIntegrationTests {
    @Test func pairApproveAndLookUpThroughTheRealHostProcess() async throws {
        let host = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")

        // App side: an unlocked vault with one login, an approval prompt that a person answers after a moment.
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 1, count: 16)))
        vault.add(login("GitHub", ["https://github.com"], user: "octo", password: "hunter2-gh"))
        vault.add(login("Bank", ["https://bank.example"], user: "alice", password: "bank-pw"))
        let provider = TestProvider(vault)
        var prompts: [BrowserAssociationRequest] = []
        var persisted: [BrowserClient] = []
        let service = BrowserService(provider: provider,
                                     approveAssociation: { request in
                                         prompts.append(request)
                                         try? await Task.sleep(for: .milliseconds(200))
                                         return true
                                     },
                                     confirmSave: { _ in .decline }, clientsDidChange: { persisted = $0 })
        let path = TransportTests.tempSocketPath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let server = BrowserSocketServer(path: path) { await service.handle(message: $0) }
        try server.start()
        defer { server.stop() }

        // Extension side: a fresh client id and session key, as background.js makes them.
        let clientID = BrowserRequest.randomToken(byteCount: 16)
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let chrome = try ChromeConnection(host: host, socketPath: path)

        func call<T: Decodable>(_ action: BrowserAction, _ payload: some Encodable, as: T.Type) async throws -> T {
            let request = try BrowserRequest.signed(action, clientID: clientID, key: key, payload: payload)
            let reply = try await chrome.send(JSONEncoder().encode(request))
            return try JSONDecoder().decode(BrowserResponse.self, from: reply).result(T.self, key: key, nonce: request.nonce)
        }

        // Before pairing the app refuses the client.
        await #expect(throws: BrowserErrorCode.unknownClient) {
            try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        }

        let associated = try await call(.associate, BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome extension"),
                                        as: BrowserResult.Associate.self)
        #expect(associated.clientID == clientID)
        #expect(prompts == [BrowserAssociationRequest(clientID: clientID, name: "Chrome extension")])
        #expect(persisted.map(\.id) == [clientID])

        // Vault operations: get-logins, get-totp, generate-password, save-login.
        #expect(try await call(.status, BrowserPayload.Empty(), as: BrowserResult.Status.self).state == .unlocked)
        let github = try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        #expect(github.logins.map(\.username) == ["octo"])
        #expect(github.logins.map(\.password) == ["hunter2-gh"])
        let other = try await call(.getLogins, BrowserPayload.Logins(url: "https://evil.example/login"), as: BrowserResult.Logins.self)
        #expect(other.logins.isEmpty)
        #expect(other.warnings == nil)

        // Look-alike phishing domain through the real host returns signed warnings with zero logins.
        let phish = try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com.evil.io/login"),
                                   as: BrowserResult.Logins.self)
        #expect(phish.logins.isEmpty)
        #expect(phish.warnings?.first?.kind == .deceptiveSubdomain)
        #expect(phish.warnings?.first?.similarToHost == "github.com")

        let generated = try await call(.generatePassword, BrowserPayload.GeneratePassword(length: 24),
                                       as: BrowserResult.GeneratedPassword.self)
        #expect(generated.password.count == 24)

        let phrase = try await call(.generatePassword, BrowserPayload.GeneratePassword(mode: .passphrase, wordCount: 5),
                                    as: BrowserResult.GeneratedPassword.self)
        #expect(phrase.password.split(separator: "-").count == 5)

        // Locking the vault is reported, not answered with secrets.
        provider.vault = nil
        await #expect(throws: BrowserErrorCode.locked) {
            try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        }

        #expect(await chrome.close() == 0)
    }

    @Test func saveLoginTOTPAndDeniedPairingThroughSocketFlag() async throws {
        let host = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 2, count: 16)))
        let totpSecret = "JBSWY3DPEHPK3PXP"
        vault.add(login("GitHub", ["https://github.com"], user: "octo", password: "gh", totp: totpSecret))
        let provider = TestProvider(vault)
        @MainActor final class Gate { var allow = false }
        let gate = Gate()
        let service = BrowserService(
            provider: provider,
            approveAssociation: { _ in gate.allow },
            confirmSave: { .save($0.draft) })
        let path = TransportTests.tempSocketPath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let server = BrowserSocketServer(path: path) { await service.handle(message: $0) }
        try server.start()
        defer { server.stop() }

        let clientID = BrowserRequest.randomToken(byteCount: 16)
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let chrome = try ChromeConnection(host: host, socketPath: path, useSocketFlag: true)

        func call<T: Decodable>(_ action: BrowserAction, _ payload: some Encodable, as: T.Type) async throws -> T {
            let request = try BrowserRequest.signed(action, clientID: clientID, key: key, payload: payload)
            let reply = try await chrome.send(JSONEncoder().encode(request))
            return try JSONDecoder().decode(BrowserResponse.self, from: reply).result(T.self, key: key, nonce: request.nonce)
        }

        // Denied pairing leaves the client unauthenticated.
        await #expect(throws: BrowserErrorCode.denied) {
            try await call(.associate, BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome"),
                           as: BrowserResult.Associate.self)
        }
        await #expect(throws: BrowserErrorCode.unknownClient) {
            try await call(.status, BrowserPayload.Empty(), as: BrowserResult.Status.self)
        }

        // Approve, fetch TOTP, then save a new login and look it up.
        gate.allow = true
        _ = try await call(.associate, BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome"),
                           as: BrowserResult.Associate.self)
        let github = try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com"), as: BrowserResult.Logins.self)
        let id = try #require(github.logins.first?.id)
        let totp = try await call(.getTOTP, BrowserPayload.TOTP(id: id, url: "https://github.com/login"), as: BrowserResult.TOTP.self)
        #expect(totp.code.count == 6 && totp.remaining > 0)

        let saved = try await call(.saveLogin, BrowserPayload.SaveLogin(url: "https://example.org/signup", username: "bob", password: "p1"),
                                   as: BrowserResult.SaveLogin.self)
        #expect(saved.result == .saved && provider.saves == 1)
        let lookedUp = try await call(.getLogins, BrowserPayload.Logins(url: "https://example.org"), as: BrowserResult.Logins.self)
        #expect(lookedUp.logins.map(\.username) == ["bob"])
        #expect(lookedUp.logins.map(\.password) == ["p1"])

        #expect(await chrome.close() == 0)
    }

    /// Opt-in (`VAULTKEEP_LIVE_CHROME_TEST=1`, after `sh scripts/dev-bundle.sh`, with VaultKeep not running): the
    /// host Chrome would launch, found through the installed Chrome manifest, started the way Chrome starts it,
    /// reaches an app listening on the unsigned build's default socket path.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VAULTKEEP_LIVE_CHROME_TEST"] == "1"))
    func installedChromeHostReachesTheUnsignedAppSocket() async throws {
        let manifestURL = NativeHostManifest.manifestURL(for: .chrome)
        let manifest = try JSONDecoder().decode(NativeHostManifest.self, from: Data(contentsOf: manifestURL))
        #expect(manifest.name == NativeHostManifest.hostName)
        #expect(manifest.allowedOrigins.contains("chrome-extension://\(NativeHostManifest.developmentExtensionID)/"))
        #expect(manifest.path.hasSuffix(".app/Contents/Helpers/vaultkeep-browser-host"))
        let host = URL(filePath: manifest.path)
        #expect(FileManager.default.isExecutableFile(atPath: manifest.path))

        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 3, count: 16)))
        vault.add(login("GitHub", ["https://github.com"], user: "octo", password: "hunter2-gh"))
        let service = BrowserService(provider: TestProvider(vault), approveAssociation: { _ in true },
                                     confirmSave: { _ in .decline })
        // What the unsigned app passes to BrowserCoordinator.start (AppModel.activate).
        let path = BrowserConfiguration.defaultSocketPath(environment: [:])
        #expect(path == BrowserConfiguration.developmentSocketPath)
        let server = BrowserSocketServer(path: path) { await service.handle(message: $0) }
        try server.start()
        defer { server.stop() }

        let clientID = BrowserRequest.randomToken(byteCount: 16)
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let chrome = try ChromeConnection(host: host, socketPath: nil)
        func call<T: Decodable>(_ action: BrowserAction, _ payload: some Encodable, as: T.Type) async throws -> T {
            let request = try BrowserRequest.signed(action, clientID: clientID, key: key, payload: payload)
            let reply = try await chrome.send(JSONEncoder().encode(request))
            return try JSONDecoder().decode(BrowserResponse.self, from: reply).result(T.self, key: key, nonce: request.nonce)
        }
        _ = try await call(.associate, BrowserPayload.Associate(key: key.base64EncodedString(), name: "Chrome extension"),
                           as: BrowserResult.Associate.self)
        let github = try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        #expect(github.logins.map(\.password) == ["hunter2-gh"])
        #expect(await chrome.close() == 0)
    }

    @Test func realHostAnswersAppNotRunningWhenNothingListens() async throws {
        let host = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")
        let chrome = try ChromeConnection(host: host, socketPath: TransportTests.tempSocketPath())
        let reply = try await chrome.send(Data(#"{"action":"status"}"#.utf8))
        #expect(reply == Data(#"{"error":"app-not-running"}"#.utf8))
        #expect(await chrome.close() == 0)
    }

    @Test func realHostInstallsAndUninstallsFirefoxAndChromiumManifests() throws {
        let host = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")
        let root = FileManager.default.temporaryDirectory.appending(path: "vkb-cli-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        func run(_ arguments: [String]) throws -> (status: Int32, stdout: String) {
            let process = Process()
            process.executableURL = host
            process.arguments = arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = Pipe()
            try process.run()
            process.waitUntilExit()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        let ffID = "vaultkeep@vaultkeep.dev"
        let installFF = try run(["install", "--firefox-extension-id", ffID, "--application-support", root.path(percentEncoded: false)])
        #expect(installFF.status == 0)
        let ffURL = FirefoxManifest.manifestURL(applicationSupport: root)
        #expect(FileManager.default.fileExists(atPath: ffURL.path(percentEncoded: false)))
        let decodedFF = try JSONDecoder().decode(FirefoxManifest.self, from: Data(contentsOf: ffURL))
        #expect(decodedFF.allowedExtensions == [ffID])
        #expect(decodedFF.path == host.resolvingSymlinksInPath().path(percentEncoded: false))

        let installBoth = try run([
            "install",
            "--extension-id", NativeHostManifest.developmentExtensionID,
            "--firefox-extension-id", ffID,
            "--application-support", root.path(percentEncoded: false),
        ])
        #expect(installBoth.status == 0)
        let chromeURL = NativeHostManifest.manifestURL(for: .chrome, applicationSupport: root)
        #expect(FileManager.default.fileExists(atPath: chromeURL.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: ffURL.path(percentEncoded: false)))

        let uninstall = try run(["uninstall", "--application-support", root.path(percentEncoded: false)])
        #expect(uninstall.status == 0)
        #expect(!FileManager.default.fileExists(atPath: chromeURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: ffURL.path(percentEncoded: false)))
    }
}
