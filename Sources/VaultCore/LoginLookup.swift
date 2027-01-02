import Foundation

// How a command finds items and reads from them, the same whether the app answers or a file is read without it.

/// A login, secure note or card as a command names it: its identifier or its full title, ignoring case. The others only
/// narrow. Without a kind, a title is that of a login first; see `UnlockedVault.item`.
public struct LoginName: Codable, Equatable, Sendable {
    public var login: String
    public var username: String?
    public var kind: ItemKind?
    /// Looks in the archive, and only there.
    public var archived: Bool

    public init(_ login: String, username: String? = nil, kind: ItemKind? = nil, archived: Bool = false) {
        self.login = login
        self.username = username
        self.kind = kind
        self.archived = archived
    }
}

/// One field of an item, by the name a command gives it.
public enum LoginField: Codable, Equatable, Sendable {
    /// The text of a secure note is its `notes`.
    case title, username, password, urls, notes, tags
    case holder, number, expiry, code, pin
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
        case "holder": self = .holder
        case "number": self = .number
        case "expiry": self = .expiry
        case "code": self = .code
        case "pin": self = .pin
        case "totp": self = .totp
        case "totp-secret": self = .totpSecret
        default:
            guard name.hasPrefix("custom:") else { return nil }
            self = .custom(String(name.dropFirst("custom:".count)))
        }
    }

    /// Whether only a card has it.
    public var isOfCard: Bool {
        switch self {
        case .holder, .number, .expiry, .code, .pin: true
        default: false
        }
    }

    /// What `copy` takes of an item if no field is named.
    public static func main(of kind: ItemKind) -> LoginField {
        switch kind {
        case .login: .password
        case .note: .notes
        case .card: .number
        }
    }
}

extension [Credential] {
    /// The one login `name` means.
    public func login(_ name: LoginName) throws(CommandError) -> Credential {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        let narrowed = name.username.map { username in filter { $0.username.value.usernameKey == username.usernameKey } } ?? self
        // An identifier first: a title that reads like one must not take its place.
        if let id = UUID(uuidString: name.login), let login = narrowed.first(where: { $0.id == id }) { return login }
        let matches = narrowed.filter { same($0.title.value, name.login) }
        guard let login = matches.first else { throw .noSuchLogin }
        guard matches.count == 1 else { throw .severalLogins(matches.map(CommandLogin.init)) }
        return login
    }
}

extension UnlockedVault {
    /// The one item `name` means. Items in Recently Deleted have no name. Without a kind, a login goes before a secure
    /// note or card of the same title. Where one value is taken, `forValue`, such a title is refused even if there is no
    /// login: a script whose login is gone must not go on with another secret.
    public func item(_ name: LoginName, forValue: Bool = false) throws(CommandError) -> Credential {
        let found = items.filter { $0.archived.value == name.archived }
        if let kind = name.kind {
            do { return try found.filter { $0.kind == kind }.login(name) } catch {
                throw error == .noSuchLogin && kind != .login ? .noSuchItem : error
            }
        }
        // Of any kind: a login's title that reads like an identifier must not take its place.
        if let id = UUID(uuidString: name.login), let item = found.first(where: { $0.id == id }) {
            return try [item].login(name)
        }
        do { return try found.filter { $0.kind == .login }.login(name) } catch {
            guard error == .noSuchLogin else { throw error }
        }
        let other: Credential
        do { other = try found.filter { $0.kind != .login }.login(name) } catch {
            guard case .severalLogins = error, forValue else { throw error == .noSuchLogin ? .noSuchItem : error }
            throw .needsKind
        }
        guard !forValue else { throw .needsKind }
        return other
    }

    /// The one item `name` means for a command that moves it. One that is elsewhere goes before one of the same name that
    /// is in `place` already. No kind goes before another here: what is deleted must be clear.
    public func item(_ name: LoginName, toMoveTo place: ItemPlace) throws(CommandError) -> Credential {
        let named = items.filter { name.kind == nil || $0.kind == name.kind }
        let elsewhere = switch place {
        case .archive: named.filter { !$0.archived.value }
        case .list: named.filter(\.archived.value)
        case .recentlyDeleted: named
        }
        do { return try elsewhere.login(name) } catch {
            guard error == .noSuchLogin else { throw error }
        }
        do { return try named.login(name) } catch { throw error == .noSuchLogin ? .noSuchItem : error }
    }
}

/// The values a command gives a card. A nil one is left as it is.
public struct CardChanges: Codable, Equatable, Sendable {
    public var holder: String?
    public var number: String?
    public var expiry: String?
    public var code: String?
    public var pin: String?

    public init(holder: String? = nil, number: String? = nil, expiry: String? = nil, code: String? = nil, pin: String? = nil) {
        self.holder = holder; self.number = number; self.expiry = expiry; self.code = code; self.pin = pin
    }

    static var fields: [(new: KeyPath<CardChanges, String?>, saved: WritableKeyPath<CardDetails, String>, name: LoginField)] {
        [(\.holder, \.holder, .holder), (\.number, \.number, .number), (\.expiry, \.expiry, .expiry),
         (\.code, \.code, .code), (\.pin, \.pin, .pin)]
    }
}

/// A custom field a command sets. Its keys are what `--fields-stdin` takes, and those that `get --json` prints.
public struct NewField: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    /// For a field that is new, which is secret if this is nil. One that is there stays as it is.
    public var secret: Bool?

    public init(name: String, value: String, secret: Bool? = nil) {
        self.name = name; self.value = value; self.secret = secret
    }
}

/// The values a command gives an item. A nil one is left as it is, and empty in a new item.
public struct LoginChanges: Codable, Equatable, Sendable {
    public var title: String?
    public var username: String?
    public var urls: [String]?
    public var tags: [String]?
    public var password: String?
    public var notes: String?
    public var totpSecret: String?
    public var card: CardChanges?
    /// Each name once, and none that is in `removedFields`.
    public var custom: [NewField]?
    public var removedFields: [String]?

    public init(title: String? = nil, username: String? = nil, urls: [String]? = nil, tags: [String]? = nil,
                password: String? = nil, notes: String? = nil, totpSecret: String? = nil, card: CardChanges? = nil) {
        self.title = title; self.username = username; self.urls = urls; self.tags = tags
        self.password = password; self.notes = notes; self.totpSecret = totpSecret
        self.card = card
    }

    /// The fields that are given and stay, in the order they are named to the user.
    public var fields: [LoginField] {
        let given: [LoginField?] = [
            title.map { _ in .title }, username.map { _ in .username }, password.map { _ in .password },
            urls.map { _ in .urls }, tags.map { _ in .tags },
        ] + CardChanges.fields.map { field in card?[keyPath: field.new].map { _ in field.name } } + [
            notes.map { _ in .notes }, totpSecret.map { _ in .totpSecret },
        ] + (custom ?? []).map { .custom($0.name) }
        return given.compactMap(\.self)
    }

    /// Whether an item of `kind` has every field that is given.
    public func fit(_ kind: ItemKind) -> Bool {
        fields.allSatisfy { field in
            switch field {
            case .title, .tags, .notes, .custom: true
            default: kind == (field.isOfCard ? .card : .login)
            }
        }
    }

    /// `saved` with the given values, cleaned as the app's editor does it. The other values stay exactly as they are.
    public func applied(to saved: CredentialDraft) throws(CommandError) -> CredentialDraft {
        var changed = saved
        if let title { changed.title = title }
        if let username { changed.username = username }
        if let urls { changed.urls = urls }
        if let tags { changed.tags = tags }
        if let password { changed.password = password }
        if let notes { changed.notes = notes }
        if let totpSecret { changed.totpSecret = totpSecret }
        for field in CardChanges.fields {
            if let value = card?[keyPath: field.new] { changed.card[keyPath: field.saved] = value }
        }
        for field in custom ?? [] {
            if let index = try changed.customFields.place(of: field.name) {
                changed.customFields[index].value = field.value
            } else {
                changed.customFields.append(CustomField(name: field.name, value: field.value, isSecret: field.secret ?? true))
            }
        }
        for name in removedFields ?? [] {
            guard let index = try changed.customFields.place(of: name) else { throw .noValue }
            changed.customFields.remove(at: index)
        }
        let clean: CredentialDraft
        do {
            clean = try changed.cleaned(savedSecret: saved.totpSecret)
        } catch {
            throw switch error {
            case .empty: .emptyLogin
            case .invalidTOTP: .invalidTOTP
            }
        }
        if title != nil { changed.title = clean.title }
        if username != nil { changed.username = clean.username }
        if urls != nil { changed.urls = clean.urls }
        if tags != nil { changed.tags = clean.tags }
        if totpSecret != nil { changed.totpSecret = clean.totpSecret }
        for field in CardChanges.fields where card?[keyPath: field.new] != nil {
            changed.card[keyPath: field.saved] = clean.card[keyPath: field.saved]
        }
        // The check above can pass on a title taken from a website, which is not taken over unless one was given.
        // Only clearing the username can leave a login with none of the three.
        if username != nil, changed.title.isEmpty, changed.username.isEmpty, changed.password.isEmpty {
            throw .emptyLogin
        }
        return changed
    }
}

private extension [CustomField] {
    /// The one of this name, or nil. Which of two is meant cannot be told.
    func place(of name: String) throws(CommandError) -> Int? {
        let named = indices.filter { self[$0].name == name }
        guard named.count <= 1 else { throw .severalFields }
        return named.first
    }
}

/// An item as `get` shows it. Its keys are what `--json` prints.
public struct LoginDetails: Codable, Equatable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        public var name: String
        public var secret: Bool
        /// Nil if it was left out.
        public var value: String?
    }

    public var id: UUID
    public var kind: ItemKind
    public var archived: Bool
    public var title: String
    public var username: String
    public var urls: [String]
    public var tags: [String]
    /// Nil only for the text of a secure note that was left out.
    public var notes: String?
    public var custom: [Field]
    /// The names of the values that were left out.
    public var hidden: [String]
    /// These three are only there when secrets were asked for of a login, and then empty if it has none.
    public var password: String?
    public var totpSecret: String?
    public var totp: String?
    /// Only a card has these, the last three when secrets were asked for. Empty if it has none.
    public var holder: String?
    public var expiry: String?
    public var number: String?
    public var code: String?
    public var pin: String?

    private enum CodingKeys: String, CodingKey {
        case id, kind, archived, title, username, urls, tags, notes, custom, hidden, password, totp
        case holder, expiry, number, code, pin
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
        let card = card?.details
        // The text of a secure note is what it was made to keep, so it is as secret as a password.
        let hidesNotes = !reveal && kind == .note && !notes.value.isEmpty
        var hidden: [String] = []
        if !reveal {
            if hidesNotes { hidden.append("notes") }
            if let card {
                for (name, value) in [("number", card.number), ("code", card.code), ("pin", card.pin)] where !value.isEmpty {
                    hidden.append(name)
                }
            }
            if !password.value.isEmpty { hidden.append("password") }
            if !totpSecret.value.isEmpty { hidden.append("totp-secret") }
            if code != nil { hidden.append("totp") }
        }
        let custom = customFields.value.map { field in
            let hide = !reveal && field.isSecret && !field.value.isEmpty
            if hide { hidden.append("custom:\(field.name)") }
            return LoginDetails.Field(name: field.name, secret: field.isSecret, value: hide ? nil : field.value)
        }
        let isLogin = kind == .login
        return LoginDetails(
            id: id, kind: kind, archived: archived.value, title: title.value, username: username.value, urls: urls.value,
            tags: tags.value, notes: hidesNotes ? nil : notes.value, custom: custom, hidden: hidden,
            password: reveal && isLogin ? password.value : nil, totpSecret: reveal && isLogin ? totpSecret.value : nil,
            totp: reveal && isLogin ? code ?? "" : nil, holder: card?.holder, expiry: card?.expiry,
            number: reveal ? card?.number : nil, code: reveal ? card?.code : nil, pin: reveal ? card?.pin : nil)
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
        case .holder: values = [card?.holder.value ?? ""]
        case .number: values = [card?.number.value ?? ""]
        case .expiry: values = [card?.expiry.value ?? ""]
        case .code: values = [card?.code.value ?? ""]
        case .pin: values = [card?.pin.value ?? ""]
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
    /// What a request that only reads is answered with. `keptSearches` are those that `list` can name.
    public func answer(_ request: CommandRequest, keptSearches: [KeptSearch] = []) throws(CommandError) -> CommandResponse {
        switch request {
        case .list(let query, let url, let kind, let inArchive, let name):
            var kept: ItemSearch?
            if let name {
                guard let search = keptSearches.named(name) else { throw .noSuchSearch(keptSearches.map(\.name)) }
                kept = ItemSearch(search.text)
            }
            // As its page in the app: words that ask for what is archived find nothing else.
            let archived = inArchive || kept?.looksInArchive == true
            var found: [Credential]
            if let url, !archived {
                found = credentials(matching: url)
            } else {
                found = items.filter { $0.archived.value == archived }
                if let url { found = found.filter { $0.kind == .login && $0.fills(on: url) } }
            }
            if let kind { found = found.filter { $0.kind == kind } }
            if let search = query.map({ ItemSearch($0) }) { found = found.filter { $0.matches(search) } }
            if let kept { found = found.filter { $0.matches(kept) } }
            return .logins(found.map(CommandLogin.init))
        case .get(let name, let reveal):
            return .login(try item(name).details(reveal: reveal))
        case .field(let name, let field):
            return .values(try item(name, forValue: true).values(of: field))
        case .values(let wanted):
            var found: [String] = []
            for (index, value) in wanted.enumerated() {
                do {
                    found.append(try item(value.item, forValue: true).values(of: value.field).joined(separator: "\n"))
                } catch {
                    return .valueFailed(index, error)
                }
            }
            return .eachValue(found)
        case .loginSecret(let urls, let username):
            return try loginSecret(for: urls, username: username)
        case .accessKey(let name):
            return try accessKey(in: name)
        case .totp(let name):
            return .code(try credentials.login(name).currentCode())
        case .status, .lock, .copy, .add, .edit, .move, .check:
            throw .badRequest
        }
    }
}
