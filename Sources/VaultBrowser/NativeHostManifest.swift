import CryptoKit
import Foundation
import LocalTransport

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
        /// The program to register is somewhere it will not stay.
        case temporaryLocation
        /// The app has no browser host inside it.
        case missingHost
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

        /// What the user calls it.
        public var name: String {
            switch self {
            case .chrome: "Chrome"
            case .chromeBeta: "Chrome Beta"
            case .chromeDev: "Chrome Dev"
            case .chromeCanary: "Chrome Canary"
            case .chromium: "Chromium"
            case .brave: "Brave"
            case .edge: "Edge"
            case .vivaldi: "Vivaldi"
            case .arc: "Arc"
            }
        }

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
        SocketLocation.applicationSupportDirectory()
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

    /// Folders the system empties. An app that macOS runs from a randomised path (App Translocation) is in one too.
    public static let temporaryFolders = ["/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/",
                                          "/var/folders/", "/private/var/folders/"]

    /// Throws unless a registration of a program at `location` would keep working: not in a temporary folder or
    /// the Trash, and not on a read-only volume such as a disk image.
    public static func checkLasting(_ location: URL, temporaryFolders: [String] = temporaryFolders) throws(Error) {
        let path = location.resolvingSymlinksInPath().path(percentEncoded: false)
        var volume = statfs()
        if temporaryFolders.contains(where: path.hasPrefix) || path.contains("/.Trash/") || path.contains("/.Trashes/")
            || statfs(path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            throw .temporaryLocation
        }
    }

    /// Registers the browser host inside the app at `appBundle` with every installed browser, replacing whatever
    /// is registered. Writes nothing if the app is not somewhere it will stay.
    @discardableResult
    public static func register(appBundle: URL, extensionIDs: [String],
                                applicationSupport: URL = applicationSupportDirectory,
                                temporaryFolders: [String] = temporaryFolders) throws -> [URL] {
        let host = try lastingHost(in: appBundle, temporaryFolders: temporaryFolders)
        return try NativeHostManifest(hostPath: host, extensionIDs: extensionIDs)
            .install(applicationSupport: applicationSupport)
    }

    private static let hostFileName = "vaultkeep-browser-host"

    /// The path of the host inside the app at `appBundle`, if a registration of it would keep working.
    private static func lastingHost(in appBundle: URL, temporaryFolders: [String]) throws -> String {
        try checkLasting(appBundle, temporaryFolders: temporaryFolders)
        let host = appBundle.resolvingSymlinksInPath().appending(path: "Contents/Helpers/\(hostFileName)")
            .path(percentEncoded: false)
        guard FileManager.default.isExecutableFile(atPath: host) else { throw Error.missingHost }
        return host
    }

    /// The browsers whose registration starts the host of another copy of VaultKeep, if this app has a host that could
    /// take its place. A file that is not a registration, or that names some other program, does not count.
    public static func browsersStartingAnotherCopy(appBundle: URL, applicationSupport: URL = applicationSupportDirectory,
                                                   temporaryFolders: [String] = temporaryFolders) -> [Browser] {
        (try? repointed(appBundle: appBundle, applicationSupport: applicationSupport,
                        temporaryFolders: temporaryFolders))?.map(\.browser) ?? []
    }

    /// Points those registrations at this app's host, keeping the extensions each one allows. Other browsers are
    /// left as they are. Returns the files written.
    @discardableResult
    public static func reconnect(appBundle: URL, applicationSupport: URL = applicationSupportDirectory,
                                 temporaryFolders: [String] = temporaryFolders) throws -> [URL] {
        try repointed(appBundle: appBundle, applicationSupport: applicationSupport, temporaryFolders: temporaryFolders)
            .map { _, url, manifest in
                try JSONEncoder.browser.encode(manifest).write(to: url, options: .atomic)
                return url
            }
    }

    /// The registrations of another copy's host, as they would read for this one.
    private static func repointed(appBundle: URL, applicationSupport: URL,
                                  temporaryFolders: [String]) throws
        -> [(browser: Browser, url: URL, manifest: NativeHostManifest)] {
        let host = try lastingHost(in: appBundle, temporaryFolders: temporaryFolders)
        return Browser.allCases.compactMap { browser in
            let url = manifestURL(for: browser, applicationSupport: applicationSupport)
            guard let data = try? Data(contentsOf: url),
                  var manifest = try? JSONDecoder().decode(NativeHostManifest.self, from: data),
                  manifest.name == hostName, manifest.path.hasPrefix("/") else { return nil }
            let registered = URL(filePath: manifest.path)
            guard registered.lastPathComponent == hostFileName,
                  registered.resolvingSymlinksInPath().path(percentEncoded: false) != host else { return nil }
            manifest.path = host
            return (browser, url, manifest)
        }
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
