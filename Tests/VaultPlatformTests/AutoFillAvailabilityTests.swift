import Foundation
import Testing
import VaultPlatform

/// An app bundle on disk that contains the given extensions, removed when the test ends.
private final class TemporaryApp {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "VaultPlatformTests-\(UUID().uuidString)/VaultKeep.app", directoryHint: .isDirectory)

    /// `extensions` maps an extension's name to its extension point.
    init(extensions: [String: String]) throws {
        try Self.writeInfo(["CFBundleIdentifier": "test.app", "CFBundlePackageType": "APPL"], in: url)
        for (name, point) in extensions {
            try Self.writeInfo(["CFBundleIdentifier": "test.app.\(name)", "CFBundlePackageType": "XPC!",
                                "NSExtension": ["NSExtensionPointIdentifier": point]],
                               in: url.appending(path: "Contents/PlugIns/\(name).appex", directoryHint: .isDirectory))
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    private static func writeInfo(_ info: [String: Any], in bundle: URL) throws {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
    }
}

@MainActor
@Suite struct AutoFillAvailabilityTests {
    @Test(arguments: [
        ([:], false),
        (["Share": "com.apple.share-services"], false),
        (["VaultKeepAutoFill": "com.apple.authentication-services-credential-provider-ui"], true),
    ])
    func autoFillNeedsItsExtensionInTheApp(extensions: [String: String], isAvailable: Bool) throws {
        let app = try TemporaryApp(extensions: extensions)

        #expect(try #require(Bundle(url: app.url)).containsAutoFillExtension == isAvailable)
    }

    @Test func aBuildWithoutTheExtensionPublishesNoSuggestions() {
        let folder = TemporaryVaultFolder()

        // As the app creates it. The test process has no AutoFill extension either.
        let session = VaultSession(store: folder.store, biometrics: InMemoryBiometricKeys(), observesSystemEvents: false)

        #expect(!session.publishesAutoFillIdentities)
    }
}
