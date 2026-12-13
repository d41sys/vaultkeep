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
    /// When `firefoxExtensionID` is provided, also installs the Firefox native messaging manifest.
    /// Returns the files written.
    @discardableResult
    public func install(applicationSupport: URL = applicationSupportDirectory,
                        firefoxExtensionID: String? = nil) throws -> [URL] {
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
        if let firefoxExtensionID {
            let url = try Self.installFirefox(extensionID: firefoxExtensionID, binaryPath: path,
                                              applicationSupport: applicationSupport)
            written.append(url)
        }
        return written
    }

    /// Removes the manifest from every Chromium browser. Returns the files removed.
    @discardableResult
    public static func uninstall(applicationSupport: URL = applicationSupportDirectory) throws -> [URL] {
        let fm = FileManager.default
        return try Browser.allCases.map { manifestURL(for: $0, applicationSupport: applicationSupport) }
            .filter { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
            .map { try fm.removeItem(at: $0); return $0 }
    }

    /// Installs the Firefox native messaging manifest under `Mozilla/NativeMessagingHosts/dev.vaultkeep.browser.json`.
    @discardableResult
    public static func installFirefox(extensionID: String, binaryPath: String,
                                      applicationSupport: URL = applicationSupportDirectory) throws -> URL {
        let manifest = try FirefoxManifest(hostPath: binaryPath, extensionIDs: [extensionID])
        return try manifest.install(applicationSupport: applicationSupport)
    }

    /// Removes the Firefox native messaging manifest if present. Returns the removed URL, or `nil`.
    @discardableResult
    public static func uninstallFirefox(applicationSupport: URL = applicationSupportDirectory) throws -> URL? {
        try FirefoxManifest.uninstall(applicationSupport: applicationSupport)
    }
}

/// The JSON file that tells Firefox where `vaultkeep-browser-host` lives and which add-ons may launch it.
public struct FirefoxManifest: Codable, Equatable, Sendable {
    public var name: String
    public var description: String
    /// Absolute path of the host executable.
    public var path: String
    public var type: String
    /// Firefox add-on IDs (`name@domain` or `{UUID}`).
    public var allowedExtensions: [String]

    enum CodingKeys: String, CodingKey {
        case name, description, path, type
        case allowedExtensions = "allowed_extensions"
    }

    public enum Error: Swift.Error, Equatable, Sendable {
        /// Firefox add-on IDs must be ASCII `name@domain` or `{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}`.
        case invalidExtensionID(String)
        case relativeHostPath(String)
    }

    public init(hostPath: String, extensionIDs: [String]) throws(Error) {
        guard hostPath.hasPrefix("/") else { throw .relativeHostPath(hostPath) }
        guard !extensionIDs.isEmpty else { throw .invalidExtensionID("") }
        for id in extensionIDs where !Self.isValidExtensionID(id) {
            throw .invalidExtensionID(id)
        }
        name = NativeHostManifest.hostName
        description = "VaultKeep browser integration"
        path = hostPath
        type = "stdio"
        allowedExtensions = extensionIDs
    }

    public init(hostPath: String, extensionID: String) throws(Error) {
        try self.init(hostPath: hostPath, extensionIDs: [extensionID])
    }

    /// Validates a Mozilla WebExtension add-on ID (`name@domain` or `{UUID}` GUID).
    public static func isValidExtensionID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 255 else { return false }
        for b in id.utf8 {
            // Printable ASCII only; forbid whitespace, control chars, and path separators.
            guard b >= 0x21 && b <= 0x7E && b != 0x2F && b != 0x5C else { return false }
        }
        if id.hasPrefix("{") && id.hasSuffix("}") {
            let inner = String(id.dropFirst().dropLast())
            let parts = inner.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.map(\.count) == [8, 4, 4, 4, 12] else { return false }
            return parts.allSatisfy { part in
                part.utf8.allSatisfy {
                    ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
                }
            }
        }
        let parts = id.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0], domain = parts[1]
        guard !local.isEmpty, !domain.isEmpty else { return false }
        let localOK = local.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2D || $0 == 0x2E || $0 == 0x5F || $0 == 0x2B
        }
        guard localOK else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty, !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            return label.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D
            }
        }
    }

    /// `~/Library/Application Support/Mozilla/NativeMessagingHosts/dev.vaultkeep.browser.json`.
    public static func manifestURL(applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) -> URL {
        applicationSupport.appending(path: "Mozilla/NativeMessagingHosts/\(NativeHostManifest.hostName).json",
                                     directoryHint: .notDirectory)
    }

    /// Writes the Firefox native messaging host manifest. Returns the file written.
    @discardableResult
    public func install(applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) throws -> URL {
        let data = try JSONEncoder.browser.encode(self)
        let url = Self.manifestURL(applicationSupport: applicationSupport)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Removes the Firefox native messaging host manifest if present. Returns the removed URL, or `nil`.
    @discardableResult
    public static func uninstall(applicationSupport: URL = NativeHostManifest.applicationSupportDirectory) throws -> URL? {
        let url = manifestURL(applicationSupport: applicationSupport)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        try fm.removeItem(at: url)
        return url
    }
}
