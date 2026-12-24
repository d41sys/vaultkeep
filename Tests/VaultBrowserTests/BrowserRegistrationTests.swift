import Foundation
import Testing
@testable import VaultBrowser

/// Registering the browser host that is inside the app. Everything is written to a temporary folder.
@Suite struct BrowserRegistrationTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "vkb-register-\(UUID().uuidString)")
    private var support: URL { root.appending(path: "Application Support") }
    private var app: URL { root.appending(path: "VaultKeep.app") }
    private var helper: URL { app.appending(path: "Contents/Helpers/vaultkeep-browser-host") }
    private var chromeManifest: URL { NativeHostManifest.manifestURL(for: .chrome, applicationSupport: support) }

    private func makeApp() throws {
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: helper.path(percentEncoded: false), contents: Data(),
                                               attributes: [.posixPermissions: 0o755]))
    }

    private func registration() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: chromeManifest)) as! [String: Any]
    }

    /// The test's app is in a temporary folder, so it lifts that rule to stand in for an installed app.
    @Test func registersTheHostInsideTheAppForTheBundledExtension() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try makeApp()
        let written = try NativeHostManifest.register(appBundle: app, extensionIDs: [NativeHostManifest.developmentExtensionID],
                                                      applicationSupport: support, temporaryFolders: [])
        #expect(written == [chromeManifest])
        #expect(try registration()["path"] as? String == helper.path(percentEncoded: false))
        #expect(try registration()["allowed_origins"] as? [String]
            == ["chrome-extension://jnpmkdcgfenmdidiklfjlnjbaleolopf/"])
    }

    @Test func replacesARegistrationThatPointsToAnOldLocation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try makeApp()
        try NativeHostManifest(hostPath: "/Users/someone/Downloads/VaultKeep.app/Contents/Helpers/vaultkeep-browser-host",
                               extensionIDs: [NativeHostManifest.developmentExtensionID])
            .install(applicationSupport: support)
        try NativeHostManifest.register(appBundle: app, extensionIDs: [NativeHostManifest.developmentExtensionID],
                                        applicationSupport: support, temporaryFolders: [])
        #expect(try registration()["path"] as? String == helper.path(percentEncoded: false))
    }

    /// The link may go away, so the registration names what it points to.
    @Test func registersWhereTheAppReallyIs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try makeApp()
        let link = root.appending(path: "Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        try NativeHostManifest.register(appBundle: link, extensionIDs: [NativeHostManifest.developmentExtensionID],
                                        applicationSupport: support, temporaryFolders: [])
        #expect(try registration()["path"] as? String == helper.path(percentEncoded: false))
    }

    @Test func registersNothingFromATemporaryFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try makeApp()
        #expect(throws: NativeHostManifest.Error.temporaryLocation) {
            try NativeHostManifest.register(appBundle: app, extensionIDs: [NativeHostManifest.developmentExtensionID],
                                            applicationSupport: support)
        }
        #expect(!FileManager.default.fileExists(atPath: support.path(percentEncoded: false)))
    }

    @Test func registersNothingForACopyWithoutTheHost() throws {
        #expect(throws: NativeHostManifest.Error.missingHost) {
            try NativeHostManifest.register(appBundle: app, extensionIDs: [NativeHostManifest.developmentExtensionID],
                                            applicationSupport: support, temporaryFolders: [])
        }
        #expect(!FileManager.default.fileExists(atPath: support.path(percentEncoded: false)))
    }

    @Test(arguments: [
        "/private/var/folders/ab/T/AppTranslocation/1234/d/VaultKeep.app",
        "/tmp/VaultKeep.app",
        "/private/tmp/build/VaultKeep.app",
        "/Users/someone/.Trash/VaultKeep.app",
        "/Volumes/Disk/.Trashes/501/VaultKeep.app",
        // On the sealed, read-only system volume of every Mac.
        "/System/Applications/Calculator.app",
    ])
    func refusesTemporaryAndReadOnlyLocations(_ path: String) {
        #expect(throws: NativeHostManifest.Error.temporaryLocation) {
            try NativeHostManifest.checkLasting(URL(filePath: path))
        }
    }

    @Test(arguments: ["/Applications/VaultKeep.app", "/Users/someone/Applications/VaultKeep.app",
                      "/Users/someone/Downloads/VaultKeep.app", "/Users/someone/tmp/VaultKeep.app"])
    func acceptsLastingLocations(_ path: String) throws {
        try NativeHostManifest.checkLasting(URL(filePath: path))
    }

    @Test func followsASymbolicLinkToATemporaryFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let temporary = root.appending(path: "temporary")
        let link = root.appending(path: "VaultKeep.app")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: temporary)
        #expect(throws: NativeHostManifest.Error.temporaryLocation) {
            try NativeHostManifest.checkLasting(link, temporaryFolders: [temporary.path(percentEncoded: false)])
        }
    }
}
