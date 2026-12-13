import CryptoKit
import Foundation

/// The JSON file that tells a Chromium-based browser where `vaultkeep-browser-host` lives and which extensions
/// may launch it.
public struct NativeHostManifest: Codable, Equatable, Sendable {
    public static let hostName = "dev.vaultkeep.browser"

    /// ID of the unpacked extension in `Extensions/Chrome`, fixed by the public key in its manifest's `key`
    /// field, so it is the same whatever folder the extension is loaded from. A test keeps the two in step.
    public static let developmentExtensionID = "jnpmkdcgfenmdidiklfjlnjbaleolopf"

    /// Chrome's extension ID for a manifest `key` (base64 DER SubjectPublicKeyInfo): the first 16 bytes of its
    /// SHA-256, one letter `a`...`p` per hex digit.
    public static func extensionID(manifestKey: String) -> String? {
        guard let der = Data(base64Encoded: manifestKey) else { return nil }
        let letters = Array("abcdefghijklmnop")
        return String(SHA256.hash(data: der).prefix(16).flatMap { [letters[Int($0 >> 4)], letters[Int($0 & 0xF)]] })
    }

    public var name: String
    public var description: String
    /// Absolute path of the host executable.
    public var path: String
    public var type: String
    /// `chrome-extension://<id>/` for each allowed extension.
    public var allowedOrigins: [String]

    enum CodingKeys: String, CodingKey {
        case name, description, path, type
        case allowedOrigins = "allowed_origins"
    }

    public enum Error: Swift.Error, Equatable, Sendable {
        /// Chrome extension ids are 32 letters from a to p.
        case invalidExtensionID(String)
        case relativeHostPath(String)
    }

    public init(hostPath: String, extensionIDs: [String]) throws(Error) {
        guard hostPath.hasPrefix("/") else { throw .relativeHostPath(hostPath) }
        for id in extensionIDs where id.count != 32 || !id.unicodeScalars.allSatisfy({ ("a"..."p").contains($0) }) {
            throw .invalidExtensionID(id)
        }
        name = Self.hostName
        description = "VaultKeep browser integration"
        path = hostPath
        type = "stdio"
        allowedOrigins = extensionIDs.map { "chrome-extension://\($0)/" }
    }

    /// Browsers whose native-messaging directory lives under `~/Library/Application Support/<profileDirectory>`.
    public enum Browser: String, CaseIterable, Sendable {
        case chrome, chromeBeta, chromeDev, chromeCanary, chromium, brave, edge, vivaldi, arc

        public var profileDirectory: String {
            switch self {
            case .chrome: "Google/Chrome"
            case .chromeBeta: "Google/Chrome Beta"
            case .chromeDev: "Google/Chrome Dev"
            case .chromeCanary: "Google/Chrome Canary"
            case .chromium: "Chromium"
            case .brave: "BraveSoftware/Brave-Browser"
            case .edge: "Microsoft Edge"
            case .vivaldi: "Vivaldi"
            case .arc: "Arc/User Data"
            }
        }
    }

    public static var applicationSupportDirectory: URL {
        BrowserConfiguration.userHomeDirectory.appending(path: "Library/Application Support", directoryHint: .isDirectory)
    }

    public static func manifestURL(for browser: Browser, applicationSupport: URL = applicationSupportDirectory) -> URL {
        applicationSupport.appending(path: browser.profileDirectory, directoryHint: .isDirectory)
            .appending(path: "NativeMessagingHosts/\(hostName).json", directoryHint: .notDirectory)
    }

    /// Writes the manifest for Google Chrome, and for every other browser whose profile directory exists.
    /// Returns the files written.
    @discardableResult
    public func install(applicationSupport: URL = applicationSupportDirectory) throws -> [URL] {
        let data = try JSONEncoder.browser.encode(self)
        let fm = FileManager.default
        var written: [URL] = []
        for browser in Browser.allCases {
            let profile = applicationSupport.appending(path: browser.profileDirectory, directoryHint: .isDirectory)
            guard browser == .chrome || fm.fileExists(atPath: profile.path(percentEncoded: false)) else { continue }
            let url = Self.manifestURL(for: browser, applicationSupport: applicationSupport)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            written.append(url)
        }
        return written
    }

    /// Removes the manifest from every browser. Returns the files removed.
    @discardableResult
    public static func uninstall(applicationSupport: URL = applicationSupportDirectory) throws -> [URL] {
        let fm = FileManager.default
        return try Browser.allCases.map { manifestURL(for: $0, applicationSupport: applicationSupport) }
            .filter { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
            .map { try fm.removeItem(at: $0); return $0 }
    }
}

/// Native-messaging host manifest for Firefox and Gecko-based browsers (`allowed_extensions`).
public enum FirefoxNativeHostManifest {
    public static let hostName = NativeHostManifest.hostName
    public static let developmentAddOnID = "vaultkeep@vaultkeep.dev"

    public enum Error: Swift.Error, Equatable, Sendable {
        case invalidAddOnID
        case relativeHostPath
    }

    private struct Payload: Encodable {
        var name: String
        var description: String
        var path: String
        var type: String
        var allowedExtensions: [String]

        enum CodingKeys: String, CodingKey {
            case name, description, path, type
            case allowedExtensions = "allowed_extensions"
        }
    }

    /// Validates Mozilla WebExtension add-on IDs: either email-style (`local@domain.tld`) or `{UUID}`.
    public static func validateAddOnID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 255, id.utf8.count == id.count else { return false }
        guard id.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return false }

        if id.hasPrefix("{") && id.hasSuffix("}") {
            let inner = id.dropFirst().dropLast()
            guard inner.count == 36, UUID(uuidString: String(inner)) != nil else { return false }
            let bytes = Array(inner.utf8)
            for (index, byte) in bytes.enumerated() {
                if index == 8 || index == 13 || index == 18 || index == 23 {
                    guard byte == 0x2D else { return false }
                } else {
                    let isHex = (byte >= 0x30 && byte <= 0x39)
                        || (byte >= 0x41 && byte <= 0x46)
                        || (byte >= 0x61 && byte <= 0x66)
                    guard isHex else { return false }
                }
            }
            return true
        }

        let parts = id.split(separator: "@", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, !domain.isEmpty, domain.contains(".") else { return false }
        guard !local.hasPrefix("."), !local.hasSuffix("."), !local.contains("..") else { return false }
        guard local.utf8.allSatisfy({ isLocalByte($0) }) else { return false }

        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            guard label.utf8.allSatisfy({ isDomainByte($0) }) else { return false }
        }
        return true
    }

    public static func manifestURL(applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) -> URL {
        applicationSupport
            .appending(path: "Mozilla", directoryHint: .isDirectory)
            .appending(path: "NativeMessagingHosts/\(hostName).json", directoryHint: .notDirectory)
    }

    public static func manifestJSON(hostPath: String, addOnIDs: [String] = [developmentAddOnID]) throws(Error) -> Data {
        guard hostPath.hasPrefix("/") else { throw .relativeHostPath }
        guard !addOnIDs.isEmpty, addOnIDs.allSatisfy(validateAddOnID) else { throw .invalidAddOnID }
        let payload = Payload(
            name: hostName,
            description: "VaultKeep browser integration",
            path: hostPath,
            type: "stdio",
            allowedExtensions: addOnIDs
        )
        // Payload contains only String and [String], which always encode.
        return try! JSONEncoder.browser.encode(payload)
    }

    @discardableResult
    public static func install(hostPath: String,
                               addOnIDs: [String] = [developmentAddOnID],
                               applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) throws -> [URL] {
        let data = try manifestJSON(hostPath: hostPath, addOnIDs: addOnIDs)
        let url = manifestURL(applicationSupport: applicationSupport)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return [url]
    }

    @discardableResult
    public static func uninstall(applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) throws -> [URL] {
        let url = manifestURL(applicationSupport: applicationSupport)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return [] }
        try fm.removeItem(at: url)
        return [url]
    }

    private static func isLocalByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39)
            || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || b == 0x2D // -
            || b == 0x2E // .
            || b == 0x5F // _
    }

    private static func isDomainByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39)
            || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || b == 0x2D // -
    }
}
