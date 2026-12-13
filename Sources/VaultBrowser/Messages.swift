import CryptoKit
import Foundation
#if os(macOS)
import Security
#endif

/// Shared names and paths for the extension, the native host and the app.
public enum BrowserConfiguration {
    /// App group whose container holds the socket. The app and the host must both be entitled to it.
    public static let appGroupID = "group.dev.vaultkeep"
    public static let socketFileName = "browser.sock"
    /// Overrides the socket path for the host and the app (development builds, tests).
    public static let socketPathEnvironmentKey = "VAULTKEEP_BROWSER_SOCKET"

    /// `~/Library/Group Containers/<appGroupID>/browser.sock`, under the user's real home even inside the sandbox.
    /// Only a process signed with the app group may create this directory: macOS refuses `mkdir` there (EPERM)
    /// for an unsigned or ad-hoc signed build.
    public static func groupSocketPath(appGroupID: String = appGroupID) -> String {
        userHomeDirectory.appending(path: "Library/Group Containers/\(appGroupID)/\(socketFileName)").path(percentEncoded: false)
    }

    /// `~/Library/Application Support/VaultKeep/browser.sock`: where an unsigned development build listens. It is
    /// the folder such a build keeps its vault in (`VaultSession.vaultDirectory`).
    public static var developmentSocketPath: String {
        userHomeDirectory.appending(path: "Library/Application Support/VaultKeep/\(socketFileName)").path(percentEncoded: false)
    }

    /// The path the app listens on: `$VAULTKEEP_BROWSER_SOCKET` if set, else the app group container when this
    /// process is signed with `appGroupID`, else `developmentSocketPath`.
    public static func defaultSocketPath(appGroupID: String = appGroupID,
                                         environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment[socketPathEnvironmentKey], !path.isEmpty { return path }
        return isEntitled(toAppGroup: appGroupID) ? groupSocketPath(appGroupID: appGroupID) : developmentSocketPath
    }

    /// Paths the native host tries, in order. The host has no app group of its own (the signed build embeds it
    /// unentitled) and cannot tell which kind of app is running, so it tries the development socket, then the
    /// group one; `BrowserSocketClient` uses the first that accepts a connection. A stale development socket
    /// left by a crash refuses connections and is skipped.
    public static func hostSocketPaths(appGroupID: String = appGroupID,
                                       environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        if let path = environment[socketPathEnvironmentKey], !path.isEmpty { return [path] }
        return [developmentSocketPath, groupSocketPath(appGroupID: appGroupID)]
    }

    /// Whether this process's code signature grants `group`. macOS hands out group container URLs regardless,
    /// so the entitlement is read from the signature.
    public static func isEntitled(toAppGroup group: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return false }
        return (groups as? [String])?.contains(group) ?? false
        #else
        return true
        #endif
    }

    /// The account's home directory. Inside an App Sandbox `NSHomeDirectory()` is the container instead.
    public static var userHomeDirectory: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(filePath: String(cString: dir), directoryHint: .isDirectory)
        }
        return URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
    }
}

public enum BrowserAction: String, Codable, Sendable, CaseIterable {
    case associate
    case status
    case listLogins = "list-logins"
    case getLogin = "get-login"
    case getLogins = "get-logins"
    case getTOTP = "get-totp"
    case copySecret = "copy-secret"
    case saveLogin = "save-login"
    case generatePassword = "generate-password"
}

/// Errors are sent unsigned, so the extension treats them only as a reason to not act.
public enum BrowserErrorCode: String, Codable, Error, Sendable {
    case appNotRunning = "app-not-running"
    case messageTooLarge = "message-too-large"
    case badRequest = "bad-request"
    case unknownClient = "unknown-client"
    case badMAC = "bad-mac"
    case staleRequest = "stale-request"
    case replayedNonce = "replayed-nonce"
    case denied
    case locked
    case notFound = "not-found"
    case saveFailed = "save-failed"
}

/// One request from the extension. `payload` is the JSON text of the action's parameters, carried as a string
/// so the MAC covers exactly the bytes the extension signed.
public struct BrowserRequest: Codable, Equatable, Sendable {
    public static let protocolTag = "vaultkeep-browser-v1"

    public var action: BrowserAction
    /// base64url, 8–64 characters.
    public var clientID: String
    /// base64url, 16–128 characters, never reused by a client within the freshness window.
    public var nonce: String
    /// Milliseconds since 1970.
    public var timestamp: Int64
    public var payload: String
    /// base64 HMAC-SHA256(client key, `canonical`).
    public var mac: String

    public init(action: BrowserAction, clientID: String, nonce: String, timestamp: Int64, payload: String, mac: String) {
        self.action = action; self.clientID = clientID; self.nonce = nonce
        self.timestamp = timestamp; self.payload = payload; self.mac = mac
    }

    /// Builds and signs a request the way the extension does.
    public static func signed(_ action: BrowserAction, clientID: String, key: Data, payload: some Encodable,
                              nonce: String = randomToken(byteCount: 18), date: Date = Date()) throws -> BrowserRequest {
        let text = String(decoding: try JSONEncoder.browser.encode(payload), as: UTF8.self)
        var request = BrowserRequest(action: action, clientID: clientID, nonce: nonce,
                                     timestamp: Int64((date.timeIntervalSince1970 * 1000).rounded()), payload: text, mac: "")
        request.mac = Data(HMAC<SHA256>.authenticationCode(for: Data(request.canonical.utf8), using: SymmetricKey(data: key)))
            .base64EncodedString()
        return request
    }

    /// `tag \n "request" \n action \n clientID \n nonce \n timestamp \n payload`. Unambiguous because every field
    /// before the payload is newline-free.
    public var canonical: String {
        [Self.protocolTag, "request", action.rawValue, clientID, nonce, String(timestamp), payload].joined(separator: "\n")
    }

    var isWellFormed: Bool {
        Self.isToken(clientID, lengths: 8...64) && Self.isToken(nonce, lengths: 16...128)
    }

    func hasValidMAC(key: Data) -> Bool {
        guard let code = Data(base64Encoded: mac) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(canonical.utf8), using: SymmetricKey(data: key))
    }

    static func isToken(_ s: String, lengths: ClosedRange<Int>) -> Bool {
        lengths.contains(s.utf8.count) && s.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
    }

    public static func randomToken(byteCount: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = Data((0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
        return bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Either `error`, unsigned, or `payload` (JSON text of the action's result) with
/// `mac` = base64 HMAC-SHA256(client key, `tag \n "response" \n requestNonce \n payload`).
public struct BrowserResponse: Codable, Equatable, Sendable {
    public var payload: String?
    public var mac: String?
    public var error: BrowserErrorCode?

    public static func failure(_ error: BrowserErrorCode) -> BrowserResponse {
        BrowserResponse(payload: nil, mac: nil, error: error)
    }

    static func success(_ result: some Encodable, nonce: String, key: Data) -> BrowserResponse {
        // Result types hold only strings, numbers and bools, which always encode.
        let text = String(decoding: try! JSONEncoder.browser.encode(result), as: UTF8.self)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical(nonce: nonce, payload: text).utf8), using: SymmetricKey(data: key))
        return BrowserResponse(payload: text, mac: Data(mac).base64EncodedString(), error: nil)
    }

    public static func canonical(nonce: String, payload: String) -> String {
        [BrowserRequest.protocolTag, "response", nonce, payload].joined(separator: "\n")
    }

    /// The signed result for the request that carried `nonce`. Throws the error code, or `badMAC`.
    public func result<T: Decodable>(_ type: T.Type, key: Data, nonce: String) throws -> T {
        if let error { throw error }
        guard let payload, let mac, let code = Data(base64Encoded: mac),
              HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(Self.canonical(nonce: nonce, payload: payload).utf8),
                                                     using: SymmetricKey(data: key))
        else { throw BrowserErrorCode.badMAC }
        return try JSONDecoder().decode(T.self, from: Data(payload.utf8))
    }
}

/// Request parameters, by action.
public enum BrowserPayload {
    /// `status`.
    public struct Empty: Codable, Equatable, Sendable { public init() {} }

    /// `associate`. The request is signed with this new key.
    public struct Associate: Codable, Equatable, Sendable {
        /// base64, exactly 32 bytes.
        public var key: String
        /// Shown to the user in the approval prompt, at most 100 characters.
        public var name: String
        public init(key: String, name: String) { self.key = key; self.name = name }
    }

    /// `list-logins` / `get-logins`. Full http(s) URL of the frame being filled.
    public struct Logins: Codable, Equatable, Sendable {
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// `get-login`. Fetches a single credential matching `url`.
    public struct GetLogin: Codable, Equatable, Sendable {
        public var id: UUID
        public var url: String
        public init(id: UUID, url: String) { self.id = id; self.url = url }
    }

    /// `get-totp`.
    public struct TOTP: Codable, Equatable, Sendable {
        public var id: UUID
        public var url: String
        public init(id: UUID, url: String) { self.id = id; self.url = url }
    }

    /// `copy-secret`. Copies one field to the native pasteboard without returning the secret over IPC.
    public struct CopySecret: Codable, Equatable, Sendable {
        public enum Field: String, Codable, Sendable {
            case username
            case password
            case totp
        }

        public var id: UUID
        public var url: String
        public var field: Field
        public init(id: UUID, url: String, field: Field) {
            self.id = id; self.url = url; self.field = field
        }
    }

    /// `save-login`.
    public struct SaveLogin: Codable, Equatable, Sendable {
        public var url: String
        public var username: String
        public var password: String
        public init(url: String, username: String, password: String) {
            self.url = url; self.username = username; self.password = password
        }
    }

    /// `generate-password`. Length defaults to 20 and is clamped to `BrowserService.passwordLengthRange`.
    public struct GeneratePassword: Codable, Equatable, Sendable {
        public var length: Int?
        public var copy: Bool?
        public init(length: Int? = nil, copy: Bool? = nil) {
            self.length = length
            self.copy = copy
        }
    }
}

/// Signed results, by action.
public enum BrowserResult {
    public struct Associate: Codable, Equatable, Sendable {
        public var clientID: String
    }

    public struct Status: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case locked, unlocked }
        public var state: State
    }

    public struct LoginSummary: Codable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var username: String
        public var hasTOTP: Bool
        public init(id: UUID, title: String, username: String, hasTOTP: Bool) {
            self.id = id; self.title = title; self.username = username; self.hasTOTP = hasTOTP
        }
    }

    public struct LoginSummaries: Codable, Equatable, Sendable {
        public var logins: [LoginSummary]
        public init(logins: [LoginSummary]) { self.logins = logins }
    }

    public struct Login: Codable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var username: String
        public var password: String
        public var hasTOTP: Bool
    }

    public struct Logins: Codable, Equatable, Sendable {
        public var logins: [Login]
    }

    public struct TOTP: Codable, Equatable, Sendable {
        public var code: String
        /// Seconds until the code expires.
        public var remaining: Int
    }

    public struct Copied: Codable, Equatable, Sendable {
        public var copied: Bool
        public var clearAfterSeconds: Int?
        public init(copied: Bool, clearAfterSeconds: Int? = nil) {
            self.copied = copied; self.clearAfterSeconds = clearAfterSeconds
        }
    }

    public struct SaveLogin: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case saved, updated, unchanged, declined }
        public var result: Outcome
        /// The saved or updated credential; nil when declined.
        public var id: UUID?
    }

    public struct GeneratedPassword: Codable, Equatable, Sendable {
        public var password: String
    }
}

extension JSONEncoder {
    static var browser: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}
