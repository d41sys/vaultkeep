import Foundation

/// The JSON file that tells a Chromium-based browser where `vaultkeep-browser-host` lives and which extensions
/// may launch it.
public struct NativeHostManifest: Codable, Equatable, Sendable {
    public static let hostName = "dev.vaultkeep.browser"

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
