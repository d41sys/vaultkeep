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

    // MARK: Diagnostics

    public struct ManifestDiagnostic: Codable, Equatable, Sendable {
        public var browser: String
        public var manifestPath: String
        public var hostPath: String?
        public var hostExists: Bool
        public var hostExecutable: Bool
        public var allowedOrigins: [String]
        public var parseError: String?

        public var isValid: Bool {
            parseError == nil && hostPath != nil && hostExists && hostExecutable && !allowedOrigins.isEmpty
        }

        public init(browser: String, manifestPath: String, hostPath: String?, hostExists: Bool,
                    hostExecutable: Bool, allowedOrigins: [String], parseError: String?) {
            self.browser = browser
            self.manifestPath = manifestPath
            self.hostPath = hostPath
            self.hostExists = hostExists
            self.hostExecutable = hostExecutable
            self.allowedOrigins = allowedOrigins
            self.parseError = parseError
        }

        enum CodingKeys: String, CodingKey {
            case browser, manifestPath, hostPath, hostExists, hostExecutable, allowedOrigins, parseError, valid
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            browser = try c.decode(String.self, forKey: .browser)
            manifestPath = try c.decode(String.self, forKey: .manifestPath)
            hostPath = try c.decodeIfPresent(String.self, forKey: .hostPath)
            hostExists = try c.decode(Bool.self, forKey: .hostExists)
            hostExecutable = try c.decode(Bool.self, forKey: .hostExecutable)
            allowedOrigins = try c.decode([String].self, forKey: .allowedOrigins)
            parseError = try c.decodeIfPresent(String.self, forKey: .parseError)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(browser, forKey: .browser)
            try c.encode(manifestPath, forKey: .manifestPath)
            try c.encodeIfPresent(hostPath, forKey: .hostPath)
            try c.encode(hostExists, forKey: .hostExists)
            try c.encode(hostExecutable, forKey: .hostExecutable)
            try c.encode(allowedOrigins, forKey: .allowedOrigins)
            try c.encodeIfPresent(parseError, forKey: .parseError)
            try c.encode(isValid, forKey: .valid)
        }
    }

    public struct SocketDiagnostic: Codable, Equatable, Sendable {
        public var path: String
        public var exists: Bool
        public var reachable: Bool

        public init(path: String, exists: Bool, reachable: Bool) {
            self.path = path
            self.exists = exists
            self.reachable = reachable
        }
    }

    public struct DiagnosticReport: Codable, Equatable, Sendable {
        public var manifests: [ManifestDiagnostic]
        public var sockets: [SocketDiagnostic]

        public var hasValidManifests: Bool {
            !manifests.isEmpty && manifests.allSatisfy(\.isValid)
        }

        public var hasReachableSocket: Bool {
            sockets.contains(where: \.reachable)
        }

        /// True when at least one manifest is installed, every installed manifest points to an existing
        /// executable host with allowed origins, and at least one candidate app socket is reachable.
        public var isHealthy: Bool {
            hasValidManifests && hasReachableSocket
        }

        public init(manifests: [ManifestDiagnostic], sockets: [SocketDiagnostic]) {
            self.manifests = manifests
            self.sockets = sockets
        }

        enum CodingKeys: String, CodingKey {
            case healthy, manifests, sockets
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            manifests = try c.decode([ManifestDiagnostic].self, forKey: .manifests)
            sockets = try c.decode([SocketDiagnostic].self, forKey: .sockets)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(isHealthy, forKey: .healthy)
            try c.encode(manifests, forKey: .manifests)
            try c.encode(sockets, forKey: .sockets)
        }
    }

    /// Inspects every installed Chromium manifest under `applicationSupport` and probes each candidate socket.
    public static func diagnose(
        applicationSupport: URL = applicationSupportDirectory,
        socketPaths: [String] = BrowserConfiguration.hostSocketPaths(appGroupID: BrowserConfiguration.resolvedAppGroupID())
    ) -> DiagnosticReport {
        let fm = FileManager.default
        var manifests: [ManifestDiagnostic] = []
        for browser in Browser.allCases {
            let url = manifestURL(for: browser, applicationSupport: applicationSupport)
            let manifestPath = url.path(percentEncoded: false)
            guard fm.fileExists(atPath: manifestPath) else { continue }
            do {
                let data = try Data(contentsOf: url)
                let manifest = try JSONDecoder().decode(NativeHostManifest.self, from: data)
                var validationError: String?
                if manifest.name != Self.hostName {
                    validationError = "unexpected host name \(manifest.name)"
                } else if manifest.type != "stdio" {
                    validationError = "unexpected host type \(manifest.type)"
                } else if !manifest.path.hasPrefix("/") {
                    validationError = "host path is not absolute: \(manifest.path)"
                }
                var isDir: ObjCBool = false
                let exists = fm.fileExists(atPath: manifest.path, isDirectory: &isDir) && !isDir.boolValue
                let executable = exists && fm.isExecutableFile(atPath: manifest.path)
                manifests.append(ManifestDiagnostic(
                    browser: browser.rawValue,
                    manifestPath: manifestPath,
                    hostPath: manifest.path,
                    hostExists: exists,
                    hostExecutable: executable,
                    allowedOrigins: manifest.allowedOrigins,
                    parseError: validationError
                ))
            } catch {
                manifests.append(ManifestDiagnostic(
                    browser: browser.rawValue,
                    manifestPath: manifestPath,
                    hostPath: nil,
                    hostExists: false,
                    hostExecutable: false,
                    allowedOrigins: [],
                    parseError: "\(error)"
                ))
            }
        }

        let sockets = socketPaths.map { path in
            var st = stat()
            let exists = lstat(path, &st) == 0
            let reachable = BrowserSocketClient.isReachable(path: path)
            return SocketDiagnostic(path: path, exists: exists, reachable: reachable)
        }

        return DiagnosticReport(manifests: manifests, sockets: sockets)
    }
}
