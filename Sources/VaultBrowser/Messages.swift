import CryptoKit
import Foundation
import LocalTransport

/// Shared names and paths for the extension, the native host and the app. `SocketLocation` says where the sockets are.
public enum BrowserConfiguration {
    public static let socketFileName = "browser.sock"
    /// Chrome refuses host messages over 1 MiB, so both directions of the browser socket are capped there.
    public static let maxMessageLength = 1 << 20
    /// Overrides the socket path for the host and the app, in debug builds only.
    public static let socketPathEnvironmentKey = "VAULTKEEP_BROWSER_SOCKET"

    /// Where the app of this program's own kind listens: the app and the native host both use it.
    public static func socketPath(appGroup: String? = AppGroup.current(),
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        SocketLocation.path(socketFileName, override: socketPathEnvironmentKey, appGroup: appGroup,
                            environment: environment)
    }
}

public enum BrowserAction: String, Codable, Sendable, CaseIterable {
    case associate
    case status
    case getLogins = "get-logins"
    case getTOTP = "get-totp"
    case saveLogin = "save-login"
    case generatePassword = "generate-password"
    case copy
    case addSite = "add-site"
    case addProvider = "add-provider"
    case checkSite = "check-site"
    case getCards = "get-cards"
    case fillCard = "fill-card"
    /// The user had a login filled in. The app gives all logins of a page at once, and cannot know by itself.
    case usedLogin = "used-login"
    case signIn = "sign-in"
    /// Brings the open window to the front, if there is one.
    case showPrompt = "show-prompt"
}

/// Errors are sent unsigned, so the extension treats them only as a reason to not act.
public enum BrowserErrorCode: String, Codable, Error, Sendable {
    case appNotRunning = "app-not-running"
    /// The native host is refused the folder of the app's socket.
    case folderUnreachable = "folder-unreachable"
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
    /// A repeated login the vault already has, while other changes cannot be written.
    case unsavedChanges = "unsaved-changes"
    /// Another prompt is open, so the user was not asked about this request.
    case busy
    case copyFailed = "copy-failed"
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

    /// The code shown in the app and in the extension while a browser is being connected: the first four bytes of
    /// HMAC-SHA256(new key, `tag \n "code" \n clientID`), as a big-endian number, modulo a million.
    public static func connectCode(clientID: String, key: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(protocolTag)\ncode\n\(clientID)".utf8),
                                                  using: SymmetricKey(data: key))
        let digits = String(mac.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000)
        return String(repeating: "0", count: 6 - digits.count) + digits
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

    /// The bytes sent on the wire.
    func encoded() -> Data {
        // A response holds only optional strings, which always encode.
        try! JSONEncoder.browser.encode(self)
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

    /// `get-logins`. Full http(s) URL of the frame being filled.
    public struct Logins: Codable, Equatable, Sendable {
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// `get-totp`.
    public struct TOTP: Codable, Equatable, Sendable {
        public var id: UUID
        public var url: String
        public init(id: UUID, url: String) { self.id = id; self.url = url }
    }

    /// `used-login`.
    public struct UsedLogin: Codable, Equatable, Sendable {
        public var id: UUID
        public var url: String
        public init(id: UUID, url: String) { self.id = id; self.url = url }
    }

    /// `save-login`.
    public struct SaveLogin: Codable, Equatable, Sendable {
        public var url: String
        public var username: String
        public var password: String
        /// The extension can remember a `never` answer. Without it the user is not offered that answer.
        public var offersNever: Bool?
        public init(url: String, username: String, password: String, offersNever: Bool? = nil) {
            self.url = url; self.username = username; self.password = password; self.offersNever = offersNever
        }
    }

    /// `add-site`. URL of the page whose site the user wants to add to a login of their choosing.
    public struct AddSite: Codable, Equatable, Sendable {
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// `add-provider`. URL of the page on which the user signs in with an account elsewhere. Answered like `add-site`.
    public typealias AddProvider = AddSite

    /// `check-site`. Whether the site only looks like one a login is saved for.
    public struct CheckSite: Codable, Equatable, Sendable {
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// `get-cards`. Full https URL of the frame with the payment form.
    public struct Cards: Codable, Equatable, Sendable {
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// `fill-card`.
    public struct FillCard: Codable, Equatable, Sendable {
        public var id: UUID
        /// Full https URL of the frame with the payment form.
        public var url: String
        /// The form has a field for the security code.
        public var asksForCode: Bool
        public init(id: UUID, url: String, asksForCode: Bool) {
            self.id = id; self.url = url; self.asksForCode = asksForCode
        }
    }

    /// `sign-in`.
    public struct SignIn: Codable, Equatable, Sendable {
        /// Full URL of the page or frame for which the browser itself would ask for a username and password.
        public var url: String
        public init(url: String) { self.url = url }
    }

    /// What the new-password fields of a page say about the password, as the page wrote it. Not to be trusted.
    public struct PageRules: Codable, Equatable, Sendable {
        /// The longest `passwordRules` taken, in UTF-16 units, as the page counts them.
        public static let maxTextLength = 1000
        /// The `passwordrules` attribute.
        public var passwordRules: String?
        public var minLength: Int?
        public var maxLength: Int?
        /// The page's `passwordrules` was over `maxTextLength` and was left out.
        public var tooLong: Bool?
        public init(passwordRules: String? = nil, minLength: Int? = nil, maxLength: Int? = nil, tooLong: Bool? = nil) {
            self.passwordRules = passwordRules; self.minLength = minLength
            self.maxLength = maxLength; self.tooLong = tooLong
        }
    }

    /// `generate-password`. Length defaults to 20 and is clamped to `BrowserService.passwordLengthRange`.
    /// `url` is the page the password is for, stored with it; nil where there is no web page.
    public struct GeneratePassword: Codable, Equatable, Sendable {
        public var length: Int?
        /// The page the password is for: it is stored with the site, and a listed site's rules apply.
        public var url: String?
        /// The app puts the password on the clipboard and does not send it back.
        public var copy: Bool?
        /// Nil when the page states nothing.
        public var rules: PageRules?
        /// What the user set in the popup besides the length, if it is not the usual.
        public var choices: Choices?
        public init(length: Int? = nil, url: String? = nil, copy: Bool? = nil, rules: PageRules? = nil,
                    choices: Choices? = nil) {
            self.length = length; self.url = url; self.copy = copy; self.rules = rules; self.choices = choices
        }

        /// The rules of a site win over these.
        public struct Choices: Codable, Equatable, Sendable {
            public var symbols: Bool?
            /// False leaves out characters that are easy to misread.
            public var lookAlikes: Bool?
            /// So many words instead of characters, clamped to `BrowserService.passwordWordsRange`.
            public var words: Int?
            public init(symbols: Bool? = nil, lookAlikes: Bool? = nil, words: Int? = nil) {
                self.symbols = symbols; self.lookAlikes = lookAlikes; self.words = words
            }
        }
    }

    /// `copy`. The app puts one field of a login that may be filled on `url` on the clipboard.
    public struct Copy: Codable, Equatable, Sendable {
        public enum Field: String, Codable, Sendable { case username, password, totp }
        public var id: UUID
        public var url: String
        public var field: Field
        public init(id: UUID, url: String, field: Field) { self.id = id; self.url = url; self.field = field }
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

    public struct Login: Codable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var username: String
        public var password: String
        public var hasTOTP: Bool
        /// "Google", for a login that signs in with an account there and has no password.
        public var provider: String?
    }

    public struct Logins: Codable, Equatable, Sendable {
        public var logins: [Login]
    }

    public struct TOTP: Codable, Equatable, Sendable {
        public var code: String
        /// Seconds until the code expires.
        public var remaining: Int
    }

    public struct SaveLogin: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case saved, updated, unchanged, declined, never }
        public var result: Outcome
        /// The saved or updated credential; nil when nothing was saved.
        public var id: UUID?
    }

    public struct AddSite: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case added, declined }
        /// The chosen login, without its password.
        public struct Summary: Codable, Equatable, Sendable {
            public var id: UUID
            public var title: String
            public var username: String
            public var hasTOTP: Bool
            /// "Google", for a login that signs in with an account there and has no password.
            public var provider: String?
        }
        public var result: Outcome
        /// Nil when the user declined: the answer then says nothing about the vault.
        public var login: Summary?
    }

    public struct CheckSite: Codable, Equatable, Sendable {
        /// The domain of the saved login, and nothing else of it. Nil if the site looks like none.
        public var original: String?
    }

    /// `get-cards`: what tells the cards apart, and nothing a shop could charge.
    public struct Cards: Codable, Equatable, Sendable {
        public struct Summary: Codable, Equatable, Sendable {
            public var id: UUID
            public var title: String
            /// The last four digits, or empty for a number too short to show part of.
            public var lastDigits: String
        }
        public var cards: [Summary]
    }

    public struct FillCard: Codable, Equatable, Sendable {
        public struct Card: Codable, Equatable, Sendable {
            /// Digits only.
            public var number: String
            /// Nil for what the card does not have.
            public var holder: String?
            /// Two digits. Nil, as the year, if the saved expiry date is none.
            public var month: String?
            /// Four digits.
            public var year: String?
            /// Only if the user said so this time.
            public var code: String?
        }
        /// Nil when the user declined.
        public var card: Card?
    }

    public struct SignIn: Codable, Equatable, Sendable {
        public struct Login: Codable, Equatable, Sendable {
            public var username: String
            public var password: String
        }
        /// Nil when the user chose none.
        public var login: Login?
    }

    public struct GeneratedPassword: Codable, Equatable, Sendable {
        /// Nil when the app copied it instead.
        public var password: String?
        /// The password's length, only when the rules of the page or of the listed site made it another than asked for.
        public var length: Int?
        /// Nil for a request without rules. An app that does not read rules never sends it.
        public var rulesIgnored: Bool?
        /// False when the rules of the site overruled one of the choices. Nil for a request without choices. An app that
        /// does not read choices never sends it.
        public var choicesKept: Bool?
    }

    /// `show-prompt`.
    public struct Shown: Codable, Equatable, Sendable {}

    public struct Noted: Codable, Equatable, Sendable {}

    /// Empty, except for a one-time code, which the extension shows.
    public struct Copied: Codable, Equatable, Sendable {
        public var code: String?
        public var remaining: Int?
    }
}

extension JSONEncoder {
    static var browser: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}
