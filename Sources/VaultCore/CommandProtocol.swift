import Foundation

/// The messages between the `vaultkeep` tool and the app. The protocol has a name and a version of its own: each
/// message carries both, so that a tool and an app from different releases say so instead of misreading each other.
public enum CommandProtocol {
    public static let name = "vaultkeep-cli"
    /// 2 added secure notes, cards and the archive. An app that knows only 1 would leave out what it was asked to filter
    /// by, and answer with other logins than were meant. 3 added new secure notes and cards: an app that knows only 2
    /// would save them as logins. It also added archiving, deleting, custom fields and the
    /// password check, and kept searches, whose names an app that knows only 2 would pass over.
    public static let version = 3
    /// The tool's socket, next to the browser's.
    public static let socketFileName = "cli.sock"
    /// Overrides the socket path for the tool and the app, in debug builds only.
    public static let socketPathEnvironmentKey = "VAULTKEEP_CLI_SOCKET"
    public static let maxMessageLength = 16 << 20

    private struct Header: Codable {
        var name: String
        var version: Int
    }

    public static func encode(_ body: some Encodable) -> Data {
        let encoder = JSONEncoder()
        // Neither fails for the strings, numbers and lists these messages are made of.
        guard let header = try? encoder.encode(Header(name: name, version: version)),
              let body = try? encoder.encode(body) else { return Data() }
        // The header is a line of its own, so that another version can be told apart whatever follows it.
        return header + Data("\n".utf8) + body
    }

    public static func decode<Body: Decodable>(_ type: Body.Type, from message: Data) throws(CommandError) -> Body {
        let parts = message.split(separator: UInt8(ascii: "\n"), maxSplits: 1)
        let decoder = JSONDecoder()
        guard parts.count == 2, let header = try? decoder.decode(Header.self, from: parts[0]), header.name == name
        else { throw .badRequest }
        guard header.version == version else { throw .unsupportedVersion }
        guard let body = try? decoder.decode(Body.self, from: parts[1]) else { throw .badRequest }
        return body
    }
}

public enum CommandRequest: Codable, Equatable, Sendable {
    case status
    case lock
    /// Items that `Credential.matches` finds for `query`, and logins that are saved for `url`: those Chrome would offer
    /// there, unless they are in the archive. A missing one does not filter. Either the archive or what is outside it.
    /// `search` is the name of a kept search, which only the app knows.
    case list(query: String?, url: String?, kind: ItemKind? = nil, archived: Bool = false, search: String? = nil)
    case get(LoginName, reveal: Bool)
    case field(LoginName, LoginField)
    /// One value of each, all or none.
    case values([NamedValue])
    /// What git or Docker signs in with on one of these websites. One request, so that the user is asked once and told that
    /// a secret is given.
    case loginSecret(urls: [String], username: String?)
    /// The identifier and the secret of an access key for Amazon Web Services.
    case accessKey(LoginName)
    case totp(LoginName)
    /// The app puts the field on the clipboard and does not send it back. Without a field it is the one that matters most
    /// in an item of its kind.
    case copy(LoginName, LoginField?)
    /// A new item of this kind, which `changes` must name. `allowDuplicate` saves it also if it is already saved.
    /// With `needsNewTitle` no login may have its title, by which commands then find it.
    case add(LoginChanges, kind: ItemKind, allowDuplicate: Bool, needsNewTitle: Bool)
    /// A login, unless the name has another kind.
    case edit(LoginName, LoginChanges)
    /// Each of these items, all or none. See `UnlockedVault.item(_:toMoveTo:)`.
    case move([LoginName], to: ItemPlace)
    /// What Password Check finds. With `breaches` the app asks the service that knows breached passwords.
    case check(breaches: Bool)
}

/// Where a command can put an item.
public enum ItemPlace: String, Codable, Sendable {
    case archive
    /// The list, out of the archive.
    case list
    case recentlyDeleted
}

/// What became of one item of `move`. Its keys are what `--json` prints.
public struct MovedItem: Codable, Equatable, Sendable {
    public var id: UUID
    /// False if it was there already.
    public var changed: Bool

    public init(id: UUID, changed: Bool) {
        self.id = id
        self.changed = changed
    }
}

public enum CommandResponse: Codable, Equatable, Sendable {
    case status(CommandStatus)
    /// The vault is locked, or there was none to lock.
    case locked
    case logins([CommandLogin])
    case login(LoginDetails)
    /// The values of the field that was asked for.
    case values([String])
    /// For each that was asked for, in the same order. A list has one value per line.
    case eachValue([String])
    /// The first of them that there is no value or no item for, and why.
    case valueFailed(Int, CommandError)
    /// Every login that fits. The secret only if that is one.
    case loginSecret([CommandLogin], String?)
    case accessKey(id: String, secret: String)
    case code(LoginCode)
    /// The value is on the clipboard.
    case copied
    /// The login that was added or edited, which is on disk. Not `changed` if it already had every value given.
    case saved(UUID, changed: Bool)
    /// Each item once, in the order they were named, and on disk.
    case moved([MovedItem])
    case checked(CheckReport)
    /// Not the answer: the app is asking the user, and the answer follows.
    case waitingForApproval
    case failed(CommandError)
}

/// A field of an item, as `run` asks for it.
public struct NamedValue: Codable, Equatable, Sendable {
    public var item: LoginName
    public var field: LoginField

    public init(_ item: LoginName, _ field: LoginField) {
        self.item = item
        self.field = field
    }
}

/// An item as `list` shows it: nothing secret. Its keys are what `--json` prints.
public struct CommandLogin: Codable, Equatable, Sendable {
    public var id: UUID
    public var kind: ItemKind
    public var archived: Bool
    public var title: String
    public var username: String
    public var urls: [String]
    public var tags: [String]
    /// The end of a card's number, by which cards of one name are told apart. Only a card with a whole number has it.
    public var lastDigits: String?

    private enum CodingKeys: String, CodingKey {
        case id, kind, archived, title, username, urls, tags
        case lastDigits = "last-digits"
    }

    public init(_ credential: Credential) {
        id = credential.id
        kind = credential.kind
        archived = credential.archived.value
        if let digits = credential.card.map({ CardNumber($0.number.value).lastDigits }), !digits.isEmpty { lastDigits = digits }
        title = credential.title.value
        username = credential.username.value
        // A password can stand in an address.
        urls = credential.urls.value.map(\.hidingUserInfo)
        tags = credential.tags.value
    }
}

/// The answer to `status`. Its keys are what `vaultkeep status --json` prints.
public struct CommandStatus: Codable, Equatable, Sendable {
    public enum Vault: String, Codable, Sendable {
        case unlocked, locked
        case noVault = "none"
        case unreachable
    }

    public var vault: Vault
    /// Whether the terminal session that asked has the user's approval.
    public var grant: Bool

    public init(vault: Vault, grant: Bool) {
        self.vault = vault
        self.grant = grant
    }
}

/// Why the app did not do what was asked. The tool words the message and picks the exit code.
public enum CommandError: Error, Codable, Equatable, Sendable {
    case badRequest
    case unsupportedVersion
    case messageTooLarge
    /// Changes are only in memory, so the vault was not locked.
    case notSaved
    case vaultLocked
    /// The vault file is damaged or missing, so there is nothing to unlock until a backup is chosen.
    case needsRecovery
    case noVault
    /// The app cannot look into the folder of the vault.
    case unreachable
    /// The user refused, the system did not authenticate them, or the request ended while they were asked.
    case refused
    /// The user is being asked about another request.
    case approvalOpen
    /// Nobody answered the prompt in time.
    case approvalTimedOut
    /// No prompt opens for a while, after one was refused or left unanswered.
    case paused
    /// The system did not say which terminal session is asking.
    case unidentifiedCaller
    case noSuchLogin
    /// Where secure notes and cards were looked through too.
    case noSuchItem
    /// No login has this title, but a secure note or card does, and one value was asked for without a kind.
    case needsKind
    /// No kept search has the name that was given. These are the names there are, which only an approved caller is told.
    case noSuchSearch([String])
    case severalLogins([CommandLogin])
    /// The item has no such field, or nothing in it.
    case noValue
    case severalFields
    case unusableTOTP
    /// The clipboard refused the value.
    case copyFailed
    /// These logins are the same as the one that was to be added.
    case duplicate([CommandLogin])
    /// These logins have the title that the new one was to have alone.
    case titleTaken([CommandLogin])
    /// A change is only in memory, because the vault could not be written.
    case saveFailed
    /// The one-time-code secret given cannot be used.
    case invalidTOTP
    /// The approval prompt cannot name all the websites.
    case tooManyWebsites
    /// Nor all the items.
    case tooManyItems
    /// Nor all the custom fields.
    case tooManyFields
    /// The service that knows breached passwords gave no answer that can be used.
    case breachesUnknown(isOffline: Bool)
    /// The change would leave no title, username or password.
    case emptyLogin
}
