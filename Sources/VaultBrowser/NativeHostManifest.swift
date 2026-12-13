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
        guard hostPath.hasPrefix("/"),
              !hostPath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw .relativeHostPath(hostPath)
        }
        guard !extensionIDs.isEmpty else { throw .invalidExtensionID("") }
        var seen = Set<String>()
        var uniqueIDs: [String] = []
        uniqueIDs.reserveCapacity(extensionIDs.count)
        for id in extensionIDs {
            guard id.count == 32, id.unicodeScalars.allSatisfy({ ("a"..."p").contains($0) }) else {
                throw .invalidExtensionID(id)
            }
            if seen.insert(id).inserted {
                uniqueIDs.append(id)
            }
        }
        name = Self.hostName
        description = "VaultKeep browser integration"
        path = hostPath
        type = "stdio"
        allowedOrigins = uniqueIDs.map { "chrome-extension://\($0)/" }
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

    internal static func stripTrailingSlashes(_ path: String) -> String {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    internal static func refuseSymlink(at url: URL) throws {
        let path = stripTrailingSlashes(url.path(percentEncoded: false))
        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw POSIXError(.ELOOP)
            }
            return
        }
        let err = errno
        if err == ENOENT || err == ENOTDIR {
            return
        }
        if let code = POSIXErrorCode(rawValue: err) {
            throw POSIXError(code)
        }
        throw POSIXError(.EIO)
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
            let hostsDir = url.deletingLastPathComponent()
            try Self.refuseSymlink(at: hostsDir)
            try Self.refuseSymlink(at: url)
            try fm.createDirectory(at: hostsDir, withIntermediateDirectories: true)
            try Self.refuseSymlink(at: hostsDir)
            try Self.refuseSymlink(at: url)
            try data.write(to: url, options: .atomic)
            written.append(url)
        }
        return written
    }

    /// Removes the manifest from every browser. Returns the files removed.
    @discardableResult
    public static func uninstall(applicationSupport: URL = applicationSupportDirectory) throws -> [URL] {
        var removed: [URL] = []
        for browser in Browser.allCases {
            let url = manifestURL(for: browser, applicationSupport: applicationSupport)
            let hostsDir = url.deletingLastPathComponent()
            try refuseSymlink(at: hostsDir)
            let manifestPath = stripTrailingSlashes(url.path(percentEncoded: false))
            var st = stat()
            if lstat(manifestPath, &st) != 0 {
                let err = errno
                if err == ENOENT || err == ENOTDIR { continue }
                if let code = POSIXErrorCode(rawValue: err) {
                    throw POSIXError(code)
                }
                throw POSIXError(.EIO)
            }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw POSIXError(.ELOOP)
            }
            guard fileType == S_IFREG else { continue }
            if unlink(manifestPath) != 0 {
                let err = errno
                if err == ENOENT { continue }
                if let code = POSIXErrorCode(rawValue: err) {
                    throw POSIXError(code)
                }
                throw POSIXError(.EIO)
            }
            removed.append(url)
        }
        return removed
    }
}
