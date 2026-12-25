import Foundation

// How a command finds logins and reads from them, the same whether the app answers or a file is read without it.

/// A login as a command names it: its identifier or its full title, ignoring case. `username` only narrows.
public struct LoginName: Codable, Equatable, Sendable {
    public var login: String
    public var username: String?

    public init(_ login: String, username: String? = nil) {
        self.login = login
        self.username = username
    }
}

/// One field of a login, by the name a command gives it.
public enum LoginField: Codable, Equatable, Sendable {
    case title, username, password, urls, notes, tags
    /// The current code.
    case totp
    case totpSecret
    case custom(String)

    public init?(_ name: String) {
        switch name {
        case "title": self = .title
        case "username": self = .username
        case "password": self = .password
        case "urls": self = .urls
        case "notes": self = .notes
        case "tags": self = .tags
        case "totp": self = .totp
        case "totp-secret": self = .totpSecret
        default:
            guard name.hasPrefix("custom:") else { return nil }
            self = .custom(String(name.dropFirst("custom:".count)))
        }
    }
}

extension [Credential] {
    /// The one login `name` means.
    public func login(_ name: LoginName) throws(CommandError) -> Credential {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        let narrowed = name.username.map { username in filter { same($0.username.value, username) } } ?? self
        // An identifier first: a title that reads like one must not take its place.
        if let id = UUID(uuidString: name.login), let login = narrowed.first(where: { $0.id == id }) { return login }
        let matches = narrowed.filter { same($0.title.value, name.login) }
        guard let login = matches.first else { throw .noSuchLogin }
        guard matches.count == 1 else { throw .severalLogins(matches.map(CommandLogin.init)) }
        return login
    }
}

/// A login as `get` shows it. Its keys are what `--json` prints.
public struct LoginDetails: Codable, Equatable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        public var name: String
        public var secret: Bool
        /// Nil if it was left out.
        public var value: String?
    }

    public var id: UUID
    public var title: String
    public var username: String
    public var urls: [String]
    public var tags: [String]
    public var notes: String
    public var custom: [Field]
    /// The names of the values that were left out.
    public var hidden: [String]
    /// These three are only there when secrets were asked for, and then empty if the login has none.
    public var password: String?
    public var totpSecret: String?
    public var totp: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, username, urls, tags, notes, custom, hidden, password, totp
        case totpSecret = "totp-secret"
    }
}

/// A one-time code, and the seconds it is still valid. Its keys are what `totp --json` prints.
public struct LoginCode: Codable, Equatable, Sendable {
    public var id: UUID
    public var code: String
    public var remaining: Int
}

extension Credential {
    /// Without `reveal`, the result holds nothing secret.
    public func details(reveal: Bool, at date: Date = .now) -> LoginDetails {
        let code = TOTP(totpSecret.value)?.code(at: date)
        var hidden: [String] = []
        if !reveal {
            if !password.value.isEmpty { hidden.append("password") }
            if !totpSecret.value.isEmpty { hidden.append("totp-secret") }
            if code != nil { hidden.append("totp") }
        }
        let custom = customFields.value.map { field in
            let hide = !reveal && field.isSecret && !field.value.isEmpty
            if hide { hidden.append("custom:\(field.name)") }
            return LoginDetails.Field(name: field.name, secret: field.isSecret, value: hide ? nil : field.value)
        }
        return LoginDetails(
            id: id, title: title.value, username: username.value, urls: urls.value, tags: tags.value,
            notes: notes.value, custom: custom, hidden: hidden, password: reveal ? password.value : nil,
            totpSecret: reveal ? totpSecret.value : nil, totp: reveal ? code ?? "" : nil)
    }

    public func currentCode(at date: Date = .now) throws(CommandError) -> LoginCode {
        guard !totpSecret.value.isEmpty else { throw .noValue }
        guard let totp = TOTP(totpSecret.value) else { throw .unusableTOTP }
        return LoginCode(id: id, code: totp.code(at: date), remaining: totp.remaining(at: date))
    }

    /// The values of one field, never none and never an empty one alone: a script must not go on with nothing.
    public func values(of field: LoginField, at date: Date = .now) throws(CommandError) -> [String] {
        let values: [String]
        switch field {
        case .title: values = [title.value]
        case .username: values = [username.value]
        case .password: values = [password.value]
        case .urls: values = urls.value
        case .notes: values = [notes.value]
        case .tags: values = tags.value
        case .totp: values = [try currentCode(at: date).code]
        case .totpSecret: values = [totpSecret.value]
        case .custom(let name):
            let named = customFields.value.filter { $0.name == name }
            guard named.count <= 1 else { throw .severalFields }
            values = named.map(\.value)
        }
        guard values.contains(where: { !$0.isEmpty }) else { throw .noValue }
        return values
    }
}

extension UnlockedVault {
    /// What a request that only reads is answered with.
    public func answer(_ request: CommandRequest) throws(CommandError) -> CommandResponse {
        switch request {
        case .list(let query, let url):
            var logins = url.map { credentials(matching: $0) } ?? credentials
            if let query = query.map(SearchQuery.init) { logins = logins.filter { $0.matches(query) } }
            return .logins(logins.map(CommandLogin.init))
        case .get(let name, let reveal):
            return .login(try credentials.login(name).details(reveal: reveal))
        case .field(let name, let field):
            return .values(try credentials.login(name).values(of: field))
        case .totp(let name):
            return .code(try credentials.login(name).currentCode())
        case .status, .lock, .copy:
            throw .badRequest
        }
    }
}
