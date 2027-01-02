import Foundation
import Testing
@testable import LocalTransport
@testable import VaultBrowser
@testable import VaultCore

/// Root of the package, from this file's location.
private let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

// MARK: Unsigned builds

@Suite struct UnsignedSocketPathTests {
    @Test func aProgramWithoutAnAppGroupUsesApplicationSupport() {
        // The test runner is ad-hoc signed, like the source build: no app group.
        #expect(AppGroup.current() == nil)
        // A name in the bundle is not enough without the signature.
        #expect(AppGroup.current(bundleName: "TEAMID1234.dev.vaultkeep") == nil)
        let path = BrowserConfiguration.socketPath(environment: [:])
        #expect(path == SocketLocation.developmentPath(BrowserConfiguration.socketFileName))
        #expect(path.hasSuffix("/Library/Application Support/VaultKeep/browser.sock"))
        // Fits in sockaddr_un.sun_path.
        #expect((try? SocketAddress(path)) != nil)
    }

    @Test func aProgramWithAnAppGroupUsesItsFolderAndNoOther() {
        let path = BrowserConfiguration.socketPath(appGroup: "TEAMID1234.dev.vaultkeep", environment: [:])
        #expect(path.hasSuffix("/Library/Group Containers/TEAMID1234.dev.vaultkeep/browser.sock"))
        #expect(path.hasPrefix(SocketLocation.userHomeDirectory.path(percentEncoded: false)))
    }

    @Test func environmentOverridesEitherKind() {
        let env = [BrowserConfiguration.socketPathEnvironmentKey: "/tmp/x.sock"]
        #expect(BrowserConfiguration.socketPath(appGroup: nil, environment: env) == "/tmp/x.sock")
        #expect(BrowserConfiguration.socketPath(appGroup: "TEAMID1234.dev.vaultkeep", environment: env) == "/tmp/x.sock")
    }

    @Test func aTrialRunStaysInItsFolder() {
        var env = [TrialDirectory.environmentKey: "/tmp/trial"]
        // Also a signed program: it would reach the user's own app.
        for group in [nil, "TEAMID1234.dev.vaultkeep"] {
            #expect(BrowserConfiguration.socketPath(appGroup: group, environment: env) == "/tmp/trial/VaultKeep/browser.sock")
        }
        env[BrowserConfiguration.socketPathEnvironmentKey] = "/tmp/x.sock"
        #expect(BrowserConfiguration.socketPath(environment: env) == "/tmp/x.sock")
    }

    @Test func aClientGivesUpOnAMissingOrStaleSocket() async throws {
        let dir = "/tmp/vkb-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let stalePath = "\(dir)/stale.sock"
        // A socket file nobody listens on, as a crashed dev build leaves behind.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(try SocketAddress(stalePath).withSockaddr { bind(stale, $0, $1) } == 0)
        close(stale)
        for path in ["\(dir)/missing.sock", stalePath] {
            #expect(throws: LocalSocketError.appNotRunning) {
                try LocalSocketClient.browser(path: path).exchange(Data("ping".utf8))
            }
        }
    }

    @Test func aRefusedFolderIsNotAnAppThatIsNotRunning() throws {
        let dir = "/tmp/vkb-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o000])
        defer {
            // A folder that cannot be read cannot be removed either.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
            try? FileManager.default.removeItem(atPath: dir)
        }
        #expect(throws: LocalSocketError.folderRefused) {
            try LocalSocketClient.browser(path: "\(dir)/browser.sock").exchange(Data("ping".utf8))
        }
        let toHost = Pipe(), fromHost = Pipe()
        try FrameChannel(fd: toHost.fileHandleForWriting.fileDescriptor, maxLength: 100).writeFrame(Data("ping".utf8))
        try toHost.fileHandleForWriting.close()
        #expect(NativeMessagingRelay.run(input: toHost.fileHandleForReading.fileDescriptor,
                                         output: fromHost.fileHandleForWriting.fileDescriptor,
                                         socketPath: "\(dir)/browser.sock") == 0)
        let reply = try FrameChannel(fd: fromHost.fileHandleForReading.fileDescriptor, maxLength: 100).readFrame()
        #expect(reply == BrowserResponse.failure(.folderUnreachable).encoded())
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

/// Standard output of a program that must succeed.
private func output(of program: URL, _ arguments: [String]) async throws -> String {
    try await blocking {
        let process = Process(), pipe = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}

/// Chrome's side of one native-messaging connection: stdin/stdout pipes to a spawned host process.
private final class ChromeConnection: @unchecked Sendable {
    let process = Process()
    private let toHost = Pipe(), fromHost = Pipe()

    /// With `socketPath` nil the host gets exactly what Chrome gives it: the origin argument and no socket override,
    /// so it must find the app's socket by itself.
    init(host: URL, socketPath: String?, useSocketFlag: Bool = false) throws {
        process.executableURL = host
        // Chrome passes the caller's origin as the only argument; a debug build also accepts --socket.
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
        return try await blocking {
            try FrameChannel(fd: input, maxLength: BrowserConfiguration.maxMessageLength).writeFrame(message)
            guard let reply = try FrameChannel(fd: output, maxLength: BrowserConfiguration.maxMessageLength).readFrame() else { throw FramingError.truncated }
            return reply
        }
    }

    /// Closes stdin like Chrome does when the port disconnects; returns the host's exit status.
    func close() async throws -> Int32 {
        try? toHost.fileHandleForWriting.close()
        let process = process
        return try await blocking { process.waitUntilExit(); return process.terminationStatus }
    }
}

@MainActor @Suite struct BuiltHostIntegrationTests {
    /// The built host signed again as Chrome would find it in either kind of build. Only asked where it would connect:
    /// nothing here touches the folder it names.
    @Test(arguments: [(String?.none, "/Library/Application Support/VaultKeep/browser.sock"),
                      ("TEAMID1234.dev.vaultkeep", "/Library/Group Containers/TEAMID1234.dev.vaultkeep/browser.sock"),
                      // The team identifier was empty.
                      (".dev.vaultkeep", "/Library/Application Support/VaultKeep/browser.sock")])
    func theHostTakesItsFolderFromItsOwnSignature(group: String?, socket: String) async throws {
        let built = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")
        let folder = URL.temporaryDirectory.appending(path: "vk-signed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = folder.appending(path: "vaultkeep-browser-host")
        try FileManager.default.copyItem(at: built, to: host)
        var arguments = ["--force", "--sign", "-"]
        if let group {
            let entitlements = folder.appending(path: "host.entitlements")
            try PropertyListSerialization.data(
                fromPropertyList: ["com.apple.security.application-groups": [group]], format: .xml, options: 0
            ).write(to: entitlements)
            arguments += ["--entitlements", entitlements.path(percentEncoded: false)]
        }
        _ = try await output(of: URL(filePath: "/usr/bin/codesign"),
                             arguments + [host.path(percentEncoded: false)])
        let help = try await output(of: host, ["--help"])
        #expect(help.contains("\n" + SocketLocation.userHomeDirectory.path(percentEncoded: false)
            .trimmingSuffix("/") + socket))
    }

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
        let server = LocalSocketServer.browser(path: path) { await service.handle(message: $0) }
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
        #expect(prompts == [BrowserAssociationRequest(clientID: clientID, name: "Chrome extension", key: key)])
        #expect(persisted.map(\.id) == [clientID])

        // Vault operations: get-logins, get-totp, generate-password, save-login.
        #expect(try await call(.status, BrowserPayload.Empty(), as: BrowserResult.Status.self).state == .unlocked)
        let github = try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        #expect(github.logins.map(\.username) == ["octo"])
        #expect(github.logins.map(\.password) == ["hunter2-gh"])
        let other = try await call(.getLogins, BrowserPayload.Logins(url: "https://evil.example/login"), as: BrowserResult.Logins.self)
        #expect(other.logins.isEmpty)

        let generated = try await call(.generatePassword, BrowserPayload.GeneratePassword(length: 24),
                                       as: BrowserResult.GeneratedPassword.self)
        #expect(generated.password?.count == 24)

        // Locking the vault is reported, not answered with secrets.
        provider.vault = nil
        await #expect(throws: BrowserErrorCode.locked) {
            try await call(.getLogins, BrowserPayload.Logins(url: "https://github.com/login"), as: BrowserResult.Logins.self)
        }

        #expect(try await chrome.close() == 0)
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
        let server = LocalSocketServer.browser(path: path) { await service.handle(message: $0) }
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

        #expect(try await chrome.close() == 0)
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
        let path = BrowserConfiguration.socketPath(environment: [:])
        #expect(path == SocketLocation.developmentPath(BrowserConfiguration.socketFileName))
        let server = LocalSocketServer.browser(path: path) { await service.handle(message: $0) }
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
        #expect(try await chrome.close() == 0)
    }

    @Test func realHostAnswersAppNotRunningWhenNothingListens() async throws {
        let host = try #require(hostBinary(), "build the vaultkeep-browser-host product first (swift build)")
        let chrome = try ChromeConnection(host: host, socketPath: TransportTests.tempSocketPath())
        let reply = try await chrome.send(Data(#"{"action":"status"}"#.utf8))
        #expect(reply == Data(#"{"error":"app-not-running"}"#.utf8))
        #expect(try await chrome.close() == 0)
    }
}
