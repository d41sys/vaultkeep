import Foundation

/// Hybrid logical clock stamp. Total order: wall time, then counter, then node id,
/// so two devices can never produce equal stamps and merges are deterministic.
public struct Stamp: Codable, Comparable, Hashable, Sendable {
    public static let zero = Stamp(
        millis: 0,
        counter: 0,
        node: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    )

    public var millis: UInt64
    public var counter: UInt32
    public var node: UUID

    public init(millis: UInt64, counter: UInt32, node: UUID) {
        self.millis = millis
        self.counter = counter
        self.node = node
    }

    public static func < (a: Stamp, b: Stamp) -> Bool {
        if a.millis != b.millis { return a.millis < b.millis }
        if a.counter != b.counter { return a.counter < b.counter }
        return a.node.uuidString < b.node.uuidString
    }

    public var date: Date { Date(timeIntervalSince1970: Double(millis) / 1000) }
}

/// Issues monotonically increasing stamps for one device, even if the wall clock goes backwards.
public struct HybridClock: Codable, Sendable {
    public let node: UUID
    public private(set) var last: Stamp?

    public init(node: UUID = UUID()) { self.node = node }

    /// A clock for a new node that continues after `previous`. Each process that opens the vault gets its own
    /// node, so the app and its AutoFill extension, which share one file, can never mint equal stamps.
    public init(continuing previous: HybridClock) {
        let node = UUID()
        self.node = node
        last = previous.last.map { Stamp(millis: $0.millis, counter: $0.counter, node: node) }
    }

    public mutating func now(wallMillis: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) -> Stamp {
        let stamp: Stamp
        if let last, last.millis >= wallMillis {
            stamp = Stamp(millis: last.millis, counter: last.counter + 1, node: node)
        } else {
            stamp = Stamp(millis: wallMillis, counter: 0, node: node)
        }
        last = stamp
        return stamp
    }

    /// Call with every stamp received from a peer so local edits made afterwards sort after it.
    public mutating func observe(_ remote: Stamp) {
        if last.map({ remote.millis > $0.millis || (remote.millis == $0.millis && remote.counter > $0.counter) }) ?? true {
            last = Stamp(millis: remote.millis, counter: remote.counter, node: node)
        }
    }
}

/// A field value plus the stamp of the edit that set it; merging keeps the later edit.
public struct Versioned<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: Value
    public var stamp: Stamp

    public init(value: Value, stamp: Stamp) {
        self.value = value
        self.stamp = stamp
    }

    func merged(with other: Versioned) -> Versioned { other.stamp > stamp ? other : self }
}

public enum ItemKind: String, Codable, CaseIterable, Hashable, Sendable {
    case login
    case secureNote
    case wifi
    case card
    case identity
    case bankAccount
}

/// Structured metadata for a Wi-Fi network item. The passphrase is stored in `Credential.password`
/// so password history, reveal toggles, strength estimation, and the generator apply seamlessly.
public struct WiFiDetails: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Security: String, Codable, CaseIterable, Hashable, Sendable {
        case wpa
        case wep
        case nopass
    }

    public var ssid: String
    public var security: Security
    public var hidden: Bool

    public init(ssid: String = "", security: Security = .wpa, hidden: Bool = false) {
        self.ssid = ssid
        self.security = security
        self.hidden = hidden
    }

    public var isEmpty: Bool {
        ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var description: String {
        "WiFiDetails(ssid: \(ssid), security: \(security.rawValue), hidden: \(hidden))"
    }

    public var debugDescription: String { description }
}

public struct CardDetails: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var cardholderName: String
    public var number: String
    public var expiryMonth: Int?
    public var expiryYear: Int?
    public var cvv: String
    public var brand: String

    public init(cardholderName: String = "", number: String = "", expiryMonth: Int? = nil,
                expiryYear: Int? = nil, cvv: String = "", brand: String = "") {
        self.cardholderName = cardholderName
        self.number = number
        self.expiryMonth = expiryMonth
        self.expiryYear = expiryYear
        self.cvv = cvv
        self.brand = brand
    }

    public var isEmpty: Bool {
        cardholderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && expiryMonth == nil
            && expiryYear == nil
            && cvv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && brand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var description: String {
        let numberState = number.isEmpty ? "empty" : "<redacted>"
        let cvvState = cvv.isEmpty ? "empty" : "<redacted>"
        return "CardDetails(cardholderName: \(cardholderName), brand: \(brand), number: \(numberState), expiryMonth: \(expiryMonth.map(String.init) ?? "nil"), expiryYear: \(expiryYear.map(String.init) ?? "nil"), cvv: \(cvvState))"
    }

    public var debugDescription: String { description }
}

public struct IdentityDetails: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var fullName: String
    public var email: String
    public var phone: String
    public var address: String
    public var documentNumber: String

    public init(fullName: String = "", email: String = "", phone: String = "",
                address: String = "", documentNumber: String = "") {
        self.fullName = fullName
        self.email = email
        self.phone = phone
        self.address = address
        self.documentNumber = documentNumber
    }

    public var isEmpty: Bool {
        fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && phone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && documentNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var description: String {
        let docState = documentNumber.isEmpty ? "empty" : "<redacted>"
        return "IdentityDetails(fullName: \(fullName), email: \(email), phone: \(phone), address: \(address), documentNumber: \(docState))"
    }

    public var debugDescription: String { description }
}

public struct BankAccountDetails: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var bankName: String
    public var accountHolder: String
    public var accountNumber: String
    public var routingNumber: String
    public var iban: String
    public var swiftBIC: String

    public init(bankName: String = "", accountHolder: String = "", accountNumber: String = "",
                routingNumber: String = "", iban: String = "", swiftBIC: String = "") {
        self.bankName = bankName
        self.accountHolder = accountHolder
        self.accountNumber = accountNumber
        self.routingNumber = routingNumber
        self.iban = iban
        self.swiftBIC = swiftBIC
    }

    public var isEmpty: Bool {
        bankName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && accountHolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && accountNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && routingNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && iban.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && swiftBIC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var description: String {
        let accountState = accountNumber.isEmpty ? "empty" : "<redacted>"
        let ibanState = iban.isEmpty ? "empty" : "<redacted>"
        return "BankAccountDetails(bankName: \(bankName), accountHolder: \(accountHolder), accountNumber: \(accountState), routingNumber: \(routingNumber), iban: \(ibanState), swiftBIC: \(swiftBIC))"
    }

    public var debugDescription: String { description }
}

public struct CustomField: Codable, Hashable, Sendable {
    public var name: String
    public var value: String
    public var isSecret: Bool

    public init(name: String, value: String, isSecret: Bool = false) {
        self.name = name; self.value = value; self.isSecret = isSecret
    }
}

/// A password that is no longer current. `stamp` is when that value was set, which identifies it across devices.
public struct PasswordHistoryEntry: Codable, Hashable, Sendable {
    public var password: String
    public var stamp: Stamp
}

public struct Credential: Codable, Equatable, Identifiable, Sendable {
    public static let historyLimit = 50

    public let id: UUID
    public var title: Versioned<String>
    public var urls: Versioned<[String]>
    public var username: Versioned<String>
    public var password: Versioned<String>
    public var notes: Versioned<String>
    /// Base32 secret or a full otpauth:// URI.
    public var totpSecret: Versioned<String>
    public var customFields: Versioned<[CustomField]>
    public var tags: Versioned<[String]>
    public var favorite: Versioned<Bool>
    /// Newest first. Grow-only across devices: every password that stopped being current, on any device,
    /// including the loser of a concurrent edit, ends up here.
    public private(set) var passwordHistory: [PasswordHistoryEntry]
    /// Tombstone. Deleted records stay in the vault so the deletion reaches other devices.
    public var deleted: Versioned<Bool>
    public var kind: Versioned<ItemKind>
    public var expiresAt: Versioned<Date?>
    public var wifi: Versioned<WiFiDetails?>
    public var card: Versioned<CardDetails?>
    public var identity: Versioned<IdentityDetails?>
    public var bankAccount: Versioned<BankAccountDetails?>

    private enum CodingKeys: String, CodingKey {
        case id, title, urls, username, password, notes, totpSecret, customFields, tags, favorite
        case passwordHistory, deleted
        case kind, expiresAt, wifi, card, identity, bankAccount
    }

    init(id: UUID, draft: CredentialDraft, stamp s: Stamp) {
        self.id = id
        title = .init(value: draft.title, stamp: s)
        urls = .init(value: draft.urls, stamp: s)
        username = .init(value: draft.username, stamp: s)
        password = .init(value: draft.password, stamp: s)
        notes = .init(value: draft.notes, stamp: s)
        totpSecret = .init(value: draft.totpSecret, stamp: s)
        customFields = .init(value: draft.customFields, stamp: s)
        tags = .init(value: draft.tags, stamp: s)
        favorite = .init(value: draft.favorite, stamp: s)
        passwordHistory = []
        deleted = .init(value: false, stamp: s)
        kind = .init(value: draft.kind, stamp: draft.kind == .login ? .zero : s)
        let normalizedExpiry = Self.normalizedExpiry(draft.expiresAt)
        expiresAt = .init(value: normalizedExpiry, stamp: normalizedExpiry == nil ? .zero : s)
        wifi = .init(value: draft.wifi, stamp: draft.wifi == nil ? .zero : s)
        card = .init(value: draft.card, stamp: draft.card == nil ? .zero : s)
        identity = .init(value: draft.identity, stamp: draft.identity == nil ? .zero : s)
        bankAccount = .init(value: draft.bankAccount, stamp: draft.bankAccount == nil ? .zero : s)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(Versioned<String>.self, forKey: .title)
        urls = try c.decode(Versioned<[String]>.self, forKey: .urls)
        username = try c.decode(Versioned<String>.self, forKey: .username)
        password = try c.decode(Versioned<String>.self, forKey: .password)
        notes = try c.decode(Versioned<String>.self, forKey: .notes)
        totpSecret = try c.decode(Versioned<String>.self, forKey: .totpSecret)
        customFields = try c.decode(Versioned<[CustomField]>.self, forKey: .customFields)
        tags = try c.decode(Versioned<[String]>.self, forKey: .tags)
        favorite = try c.decode(Versioned<Bool>.self, forKey: .favorite)
        passwordHistory = try c.decode([PasswordHistoryEntry].self, forKey: .passwordHistory)
        deleted = try c.decode(Versioned<Bool>.self, forKey: .deleted)
        kind = try c.decodeIfPresent(Versioned<ItemKind>.self, forKey: .kind)
            ?? Versioned(value: .login, stamp: .zero)
        expiresAt = try c.decodeIfPresent(Versioned<Date?>.self, forKey: .expiresAt)
            ?? Versioned(value: nil, stamp: .zero)
        wifi = try c.decodeIfPresent(Versioned<WiFiDetails?>.self, forKey: .wifi)
            ?? Versioned(value: nil, stamp: .zero)
        card = try c.decodeIfPresent(Versioned<CardDetails?>.self, forKey: .card)
            ?? Versioned(value: nil, stamp: .zero)
        identity = try c.decodeIfPresent(Versioned<IdentityDetails?>.self, forKey: .identity)
            ?? Versioned(value: nil, stamp: .zero)
        bankAccount = try c.decodeIfPresent(Versioned<BankAccountDetails?>.self, forKey: .bankAccount)
            ?? Versioned(value: nil, stamp: .zero)
    }

    public var lastModified: Stamp {
        [title.stamp, urls.stamp, username.stamp, password.stamp, notes.stamp, totpSecret.stamp,
         customFields.stamp, tags.stamp, favorite.stamp, deleted.stamp,
         kind.stamp, expiresAt.stamp, wifi.stamp, card.stamp, identity.stamp, bankAccount.stamp].max()!
    }

    private static func normalizedExpiry(_ date: Date?) -> Date? {
        date.map { Date(timeIntervalSince1970: floor($0.timeIntervalSince1970)) }
    }

    /// Applies a local edit. Only changed fields get the new stamp, so concurrent edits to other fields survive.
    mutating func apply(_ draft: CredentialDraft, stamp s: Stamp) {
        func set<V>(_ field: inout Versioned<V>, _ value: V) {
            if field.value != value { field = .init(value: value, stamp: s) }
        }
        if password.value != draft.password { archive(password) }
        set(&title, draft.title); set(&urls, draft.urls); set(&username, draft.username)
        set(&password, draft.password); set(&notes, draft.notes); set(&totpSecret, draft.totpSecret)
        set(&customFields, draft.customFields); set(&tags, draft.tags); set(&favorite, draft.favorite)
        set(&kind, draft.kind)
        set(&expiresAt, Self.normalizedExpiry(draft.expiresAt))
        set(&wifi, draft.wifi); set(&card, draft.card); set(&identity, draft.identity); set(&bankAccount, draft.bankAccount)
    }

    /// Tombstones the record and wipes every secret, including history.
    mutating func markDeleted(stamp s: Stamp) {
        deleted = .init(value: true, stamp: s)
        wipe()
    }

    /// Clears values but keeps stamps. Applied after every merge that ends deleted, so an edit made
    /// concurrently with the deletion on another device cannot leave its secret inside the tombstone.
    private mutating func wipe() {
        title.value = ""; urls.value = []; username.value = ""; password.value = ""; notes.value = ""
        totpSecret.value = ""; customFields.value = []; tags.value = []; favorite.value = false
        kind.value = .login; expiresAt.value = nil
        wifi.value = nil; card.value = nil; identity.value = nil; bankAccount.value = nil
        passwordHistory = []
    }

    private mutating func archive(_ old: Versioned<String>) {
        guard !old.value.isEmpty else { return }
        passwordHistory = Self.normalizedHistory(passwordHistory + [PasswordHistoryEntry(password: old.value, stamp: old.stamp)])
    }

    /// Field-wise last-writer-wins, history as a set union. Commutative, associative and idempotent,
    /// so devices converge regardless of sync order or repeated syncs.
    public func merged(with other: Credential) -> Credential {
        precondition(id == other.id, "merging different records")
        var m = self
        m.title = title.merged(with: other.title)
        m.urls = urls.merged(with: other.urls)
        m.username = username.merged(with: other.username)
        m.password = password.merged(with: other.password)
        m.notes = notes.merged(with: other.notes)
        m.totpSecret = totpSecret.merged(with: other.totpSecret)
        m.customFields = customFields.merged(with: other.customFields)
        m.tags = tags.merged(with: other.tags)
        m.favorite = favorite.merged(with: other.favorite)
        m.kind = kind.merged(with: other.kind)
        m.expiresAt = expiresAt.merged(with: other.expiresAt)
        m.wifi = wifi.merged(with: other.wifi)
        m.card = card.merged(with: other.card)
        m.identity = identity.merged(with: other.identity)
        m.bankAccount = bankAccount.merged(with: other.bankAccount)
        m.deleted = deleted.merged(with: other.deleted)
        if m.deleted.value {
            m.wipe()
            return m
        }
        // The password that lost a concurrent edit is kept, never silently dropped.
        var history = passwordHistory + other.passwordHistory
        for candidate in [password, other.password] where candidate != m.password && !candidate.value.isEmpty {
            history.append(PasswordHistoryEntry(password: candidate.value, stamp: candidate.stamp))
        }
        m.passwordHistory = Self.normalizedHistory(history)
        return m
    }

    /// Deduplicated, newest first, capped. Taking the newest N of a union keeps merging associative.
    private static func normalizedHistory(_ entries: [PasswordHistoryEntry]) -> [PasswordHistoryEntry] {
        Array(Set(entries).sorted { $0.stamp > $1.stamp }.prefix(historyLimit))
    }
}

/// Plain values for creating or editing a credential.
public struct CredentialDraft: Equatable, Sendable {
    public var title: String
    public var urls: [String]
    public var username: String
    public var password: String
    public var notes: String
    public var totpSecret: String
    public var customFields: [CustomField]
    public var tags: [String]
    public var favorite: Bool
    public var kind: ItemKind
    public var expiresAt: Date?
    public var wifi: WiFiDetails?
    public var card: CardDetails?
    public var identity: IdentityDetails?
    public var bankAccount: BankAccountDetails?

    public init(title: String = "", urls: [String] = [], username: String = "", password: String = "",
                notes: String = "", totpSecret: String = "", customFields: [CustomField] = [],
                tags: [String] = [], favorite: Bool = false,
                kind: ItemKind = .login, expiresAt: Date? = nil,
                wifi: WiFiDetails? = nil, card: CardDetails? = nil,
                identity: IdentityDetails? = nil, bankAccount: BankAccountDetails? = nil) {
        self.title = title; self.urls = urls; self.username = username; self.password = password
        self.notes = notes; self.totpSecret = totpSecret; self.customFields = customFields
        self.tags = tags; self.favorite = favorite
        self.kind = kind; self.expiresAt = expiresAt
        self.wifi = wifi; self.card = card; self.identity = identity; self.bankAccount = bankAccount
    }

    public init(_ c: Credential) {
        self.init(title: c.title.value, urls: c.urls.value, username: c.username.value,
                  password: c.password.value, notes: c.notes.value, totpSecret: c.totpSecret.value,
                  customFields: c.customFields.value, tags: c.tags.value, favorite: c.favorite.value,
                  kind: c.kind.value, expiresAt: c.expiresAt.value,
                  wifi: c.wifi.value, card: c.card.value,
                  identity: c.identity.value, bankAccount: c.bankAccount.value)
    }

    public var isEmpty: Bool {
        switch kind {
        case .login:
            return username.isEmpty && password.isEmpty && totpSecret.isEmpty
        case .secureNote:
            return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .wifi:
            return (wifi?.isEmpty ?? true) && password.isEmpty
        case .card:
            return card?.isEmpty ?? true
        case .identity:
            return identity?.isEmpty ?? true
        case .bankAccount:
            return bankAccount?.isEmpty ?? true
        }
    }
}
