import Foundation
import Testing
@testable import VaultBrowser

private let packageRoot = URL(filePath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func hostBinary() -> URL? {
    let candidates = Bundle.allBundles.map { $0.bundleURL.deletingLastPathComponent() }
        + [packageRoot.appending(path: ".build/debug")]
    return candidates.map { $0.appending(path: "vaultkeep-browser-host") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
}

private func makeTempDir(_ prefix: String = "vkb-rel") throws -> URL {
    let url = URL(filePath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func runHost(_ host: URL, arguments: [String], environment: [String: String]? = nil) throws -> (status: Int32, stdout: Data, stderr: Data) {
    let process = Process()
    process.executableURL = host
    process.arguments = arguments
    if let environment {
        process.environment = environment
    }
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, outData, errData)
}

@Suite struct AppGroupDiscoveryTests {
    @Test func readsVaultKeepAppGroupFromEnclosingBundleInfoPlist() throws {
        let dir = try makeTempDir("vkb-grp")
        defer { try? FileManager.default.removeItem(at: dir) }

        let contents = dir.appending(path: "VaultKeep.app/Contents", directoryHint: .isDirectory)
        let helpers = contents.appending(path: "Helpers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)

        let plist: [String: Any] = ["VaultKeepAppGroup": "group.com.example.vaultkeep.custom"]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appending(path: "Info.plist"))

        let executable = helpers.appending(path: "vaultkeep-browser-host")
        try Data("#!/bin/sh\n".utf8).write(to: executable)

        #expect(BrowserConfiguration.resolvedAppGroupID(executableURL: executable) == "group.com.example.vaultkeep.custom")
    }

    @Test func fallsBackWhenOutsideBundleOrInvalidPlistValue() throws {
        let dir = try makeTempDir("vkb-grp-fb")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Standalone binary outside .app/Contents/Helpers
        let standalone = dir.appending(path: "vaultkeep-browser-host")
        try Data().write(to: standalone)
        #expect(BrowserConfiguration.resolvedAppGroupID(executableURL: standalone) == BrowserConfiguration.appGroupID)

        // Inside .app/Contents/Helpers but Info.plist has unresolved Xcode build variable
        let contents = dir.appending(path: "VaultKeep.app/Contents", directoryHint: .isDirectory)
        let helpers = contents.appending(path: "Helpers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let executable = helpers.appending(path: "vaultkeep-browser-host")
        try Data().write(to: executable)

        // Missing Info.plist
        #expect(BrowserConfiguration.resolvedAppGroupID(executableURL: executable) == BrowserConfiguration.appGroupID)

        // Unresolved placeholder
        let unresolved = try PropertyListSerialization.data(
            fromPropertyList: ["VaultKeepAppGroup": "$(VAULTKEEP_APP_GROUP)"], format: .xml, options: 0)
        try unresolved.write(to: contents.appending(path: "Info.plist"))
        #expect(BrowserConfiguration.resolvedAppGroupID(executableURL: executable) == BrowserConfiguration.appGroupID)

        // Whitespace-only value
        let blank = try PropertyListSerialization.data(
            fromPropertyList: ["VaultKeepAppGroup": "   "], format: .xml, options: 0)
        try blank.write(to: contents.appending(path: "Info.plist"))
        #expect(BrowserConfiguration.resolvedAppGroupID(executableURL: executable) == BrowserConfiguration.appGroupID)
    }
}

@Suite struct SocketPermissionsAndReachabilityTests {
    @Test func serverEnforces0600PermissionsAndIsReachableProbesCleanly() throws {
        let dir = try makeTempDir("vkb-sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let livePath = dir.appending(path: "live.sock").path(percentEncoded: false)
        let missingPath = dir.appending(path: "missing.sock").path(percentEncoded: false)
        let stalePath = dir.appending(path: "stale.sock").path(percentEncoded: false)

        // Bind and close without listen to simulate a stale socket file.
        let staleFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(staleFD >= 0)
        #expect(try SocketAddress(stalePath).withSockaddr { bind(staleFD, $0, $1) } == 0)
        close(staleFD)

        let handlerCalls = LockedCounter()
        let server = BrowserSocketServer(path: livePath) { data in
            handlerCalls.increment()
            return data
        }
        try server.start()
        defer { server.stop() }

        var st = stat()
        #expect(lstat(livePath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        #expect(BrowserSocketClient.isReachable(path: livePath))
        #expect(!BrowserSocketClient.isReachable(path: missingPath))
        #expect(!BrowserSocketClient.isReachable(path: stalePath))
        // Probe connects and closes immediately without invoking the message handler.
        #expect(handlerCalls.value == 0)

        server.stop()
        #expect(!BrowserSocketClient.isReachable(path: livePath))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@Suite struct ManifestDiagnosticsTests {
    @Test func diagnoseDetectsHealthyMissingNonExecutableCorruptAndUnreachableStates() throws {
        let dir = try makeTempDir("vkb-diag")
        defer { try? FileManager.default.removeItem(at: dir) }

        let appSupport = dir.appending(path: "AppSupport", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let socketPath = dir.appending(path: "app.sock").path(percentEncoded: false)

        // 1. Empty directory + unreachable socket -> unhealthy
        let emptyReport = NativeHostManifest.diagnose(applicationSupport: appSupport, socketPaths: [socketPath])
        #expect(!emptyReport.isHealthy)
        #expect(!emptyReport.hasValidManifests)
        #expect(!emptyReport.hasReachableSocket)
        #expect(emptyReport.manifests.isEmpty)
        #expect(emptyReport.sockets == [.init(path: socketPath, exists: false, reachable: false)])

        // 2. Create executable host + install manifest + live socket -> healthy
        let hostExec = dir.appending(path: "fake-host")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hostExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostExec.path(percentEncoded: false))

        let manifest = try NativeHostManifest(
            hostPath: hostExec.path(percentEncoded: false),
            extensionIDs: [NativeHostManifest.developmentExtensionID])
        try manifest.install(applicationSupport: appSupport)

        let server = BrowserSocketServer(path: socketPath) { $0 }
        try server.start()
        defer { server.stop() }

        let healthy = NativeHostManifest.diagnose(applicationSupport: appSupport, socketPaths: [socketPath])
        #expect(healthy.isHealthy)
        #expect(healthy.hasValidManifests)
        #expect(healthy.hasReachableSocket)
        #expect(healthy.manifests.count == 1)
        #expect(healthy.manifests[0].browser == NativeHostManifest.Browser.chrome.rawValue)
        #expect(healthy.manifests[0].isValid)
        #expect(healthy.manifests[0].hostExists)
        #expect(healthy.manifests[0].hostExecutable)

        // 3. Remove execute bit -> unhealthy
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hostExec.path(percentEncoded: false))
        let nonExec = NativeHostManifest.diagnose(applicationSupport: appSupport, socketPaths: [socketPath])
        #expect(!nonExec.isHealthy)
        #expect(nonExec.manifests[0].hostExists)
        #expect(!nonExec.manifests[0].hostExecutable)
        #expect(!nonExec.manifests[0].isValid)

        // 4. Restore execute bit, add corrupt manifest for Edge -> unhealthy
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostExec.path(percentEncoded: false))
        let edgeURL = NativeHostManifest.manifestURL(for: .edge, applicationSupport: appSupport)
        try FileManager.default.createDirectory(at: edgeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: edgeURL)

        let partialCorrupt = NativeHostManifest.diagnose(applicationSupport: appSupport, socketPaths: [socketPath])
        #expect(!partialCorrupt.isHealthy)
        #expect(!partialCorrupt.hasValidManifests)
        let edgeDiag = try #require(partialCorrupt.manifests.first { $0.browser == NativeHostManifest.Browser.edge.rawValue })
        #expect(edgeDiag.parseError != nil)
        #expect(!edgeDiag.isValid)

        // 5. Remove Edge manifest and stop server -> valid manifest, unreachable socket -> unhealthy
        try FileManager.default.removeItem(at: edgeURL)
        server.stop()
        let noSocket = NativeHostManifest.diagnose(applicationSupport: appSupport, socketPaths: [socketPath])
        #expect(!noSocket.isHealthy)
        #expect(noSocket.hasValidManifests)
        #expect(!noSocket.hasReachableSocket)
    }

    @Test func doctorCLIReturnsZeroWhenHealthyAndNonZeroWhenBroken() throws {
        let host = try #require(hostBinary(), "build vaultkeep-browser-host first (swift build)")
        let dir = try makeTempDir("vkb-doc")
        defer { try? FileManager.default.removeItem(at: dir) }

        let appSupport = dir.appending(path: "AppSupport", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let socketPath = dir.appending(path: "doctor.sock").path(percentEncoded: false)

        // Install valid manifest pointing to the real host executable.
        let validManifest = try NativeHostManifest(
            hostPath: host.path(percentEncoded: false),
            extensionIDs: [NativeHostManifest.developmentExtensionID])
        try validManifest.install(applicationSupport: appSupport)

        // Live server -> doctor --json exits 0 and reports healthy = true.
        let server = BrowserSocketServer(path: socketPath) { $0 }
        try server.start()
        defer { server.stop() }

        let okJSON = try runHost(host, arguments: [
            "doctor", "--json",
            "--application-support", appSupport.path(percentEncoded: false),
            "--socket", socketPath,
        ])
        #expect(okJSON.status == 0)
        let decodedOK = try JSONDecoder().decode(NativeHostManifest.DiagnosticReport.self, from: okJSON.stdout)
        #expect(decodedOK.isHealthy)
        #expect(decodedOK.manifests.count == 1)
        #expect(decodedOK.manifests[0].isValid)
        #expect(decodedOK.sockets == [.init(path: socketPath, exists: true, reachable: true)])
        let rawJSON = try JSONSerialization.jsonObject(with: okJSON.stdout) as? [String: Any]
        #expect(rawJSON?["healthy"] as? Bool == true)

        // Plain-text mode also exits 0 and prints PASS.
        let okText = try runHost(host, arguments: [
            "doctor",
            "--application-support", appSupport.path(percentEncoded: false),
            "--socket", socketPath,
        ])
        #expect(okText.status == 0)
        let textOut = String(decoding: okText.stdout, as: UTF8.self)
        #expect(textOut.contains("[PASS]"))
        #expect(textOut.contains("Result: PASS"))

        // Broken manifest (missing binary) with live socket -> exits 1 and healthy = false.
        let brokenManifest = try NativeHostManifest(
            hostPath: dir.appending(path: "does-not-exist").path(percentEncoded: false),
            extensionIDs: [NativeHostManifest.developmentExtensionID])
        try brokenManifest.install(applicationSupport: appSupport)

        let brokenJSON = try runHost(host, arguments: [
            "doctor", "--json",
            "--application-support", appSupport.path(percentEncoded: false),
            "--socket", socketPath,
        ])
        #expect(brokenJSON.status == 1)
        let decodedBroken = try JSONDecoder().decode(NativeHostManifest.DiagnosticReport.self, from: brokenJSON.stdout)
        #expect(!decodedBroken.isHealthy)
        #expect(!decodedBroken.hasValidManifests)
        #expect(decodedBroken.hasReachableSocket)
        #expect(decodedBroken.manifests[0].hostExists == false)
        let rawBroken = try JSONSerialization.jsonObject(with: brokenJSON.stdout) as? [String: Any]
        #expect(rawBroken?["healthy"] as? Bool == false)
    }
}
