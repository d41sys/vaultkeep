import Foundation

/// Hybrid logical clock stamp. Total order: wall time, then counter, then node id,
/// so two devices can never produce equal stamps and merges are deterministic.
public struct Stamp: Codable, Comparable, Hashable, Sendable {
    public var millis: UInt64
    public var counter: UInt32
    public var node: UUID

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
            stamp = last.counter == .max ? Stamp(millis: last.millis + 1, counter: 0, node: node)
                                         : Stamp(millis: last.millis, counter: last.counter + 1, node: node)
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

    func merged(with other: Versioned) -> Versioned { other.stamp > stamp ? other : self }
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

/// What an item is. It is set when the item is made and never changes.
public enum ItemKind: String, Codable, CaseIterable, Sendable {
    case login, note, card
}

/// The plain values of a payment card.
public struct CardDetails: Codable, Equatable, Sendable {
    public var holder: String
    public var number: String
    /// As on the card, `MM/YY` or `MM/YYYY`.
    public var expiry: String
    public var code: String
    public var pin: String

    public init(holder: String = "", number: String = "", expiry: String = "", code: String = "", pin: String = "") {
        self.holder = holder; self.number = number; self.expiry = expiry; self.code = code; self.pin = pin
    }

    public var isEmpty: Bool { self == CardDetails() }
}

/// The values of a payment card, each with the stamp of its last edit.
public struct Card: Codable, Equatable, Sendable {
    public internal(set) var holder: Versioned<String>
    public internal(set) var number: Versioned<String>
    public internal(set) var expiry: Versioned<String>
    public internal(set) var code: Versioned<String>
    public internal(set) var pin: Versioned<String>

    init(_ details: CardDetails, stamp: Stamp) {
        holder = .init(value: details.holder, stamp: stamp)
        number = .init(value: details.number, stamp: stamp)
        expiry = .init(value: details.expiry, stamp: stamp)
        code = .init(value: details.code, stamp: stamp)
        pin = .init(value: details.pin, stamp: stamp)
    }

    public var details: CardDetails {
        CardDetails(holder: holder.value, number: number.value, expiry: expiry.value, code: code.value, pin: pin.value)
    }

    private static let fields: [WritableKeyPath<Card, Versioned<String>> & Sendable] =
        [\.holder, \.number, \.expiry, \.code, \.pin]

    var stamps: [Stamp] { Self.fields.map { self[keyPath: $0].stamp } }

    func merged(with other: Card) -> Card {
        var m = self
        for field in Self.fields { m[keyPath: field] = self[keyPath: field].merged(with: other[keyPath: field]) }
        return m
    }

    mutating func wipe() {
        for field in Self.fields { self[keyPath: field].value = "" }
    }
}

/// An item of the vault: a login, or a secure note or card, which leave the fields of a login empty.
public struct Credential: Codable, Equatable, Identifiable, Sendable {
    public static let historyLimit = 50
    /// How long an item stays in Recently Deleted.
    public static let daysInTrash = 30

    public let id: UUID
    public let kind: ItemKind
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
    /// Only a card has it.
    public private(set) var card: Card?
    public private(set) var archived: Versioned<Bool>
    /// Moved to Recently Deleted at the time of the stamp, with every value.
    public private(set) var trashed: Versioned<Bool>
    /// When it was last put back from there.
    private(set) var restored: Stamp?
    /// Its time in Recently Deleted was up, and its values are gone.
    private(set) var expired: Bool
    /// Tombstone: the user removed it for good. The record stays in the vault, without its values, so that the removal
    /// reaches other devices. Of a record that is not removed, the stamp is that of its creation.
    public private(set) var deleted: Versioned<Bool>

    init(id: UUID, draft: CredentialDraft, stamp s: Stamp) {
        self.id = id
        kind = draft.kind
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
        card = draft.kind == .card ? Card(draft.card, stamp: s) : nil
        archived = .init(value: draft.archived, stamp: s)
        trashed = .init(value: false, stamp: s)
        expired = false
        deleted = .init(value: false, stamp: s)
    }

    /// A record of format 1 has no kind, archive or trash. Every device that reads it has to give these the same stamps,
    /// so they get the one the record has.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let kindName = try c.decodeIfPresent(String.self, forKey: .kind) ?? ItemKind.login.rawValue
        // Not damage, which would get the file replaced.
        guard let kind = ItemKind(rawValue: kindName) else { throw VaultError.unsupportedFormat(VaultFile.currentFormat + 1) }
        self.kind = kind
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
        let deleted = try c.decode(Versioned<Bool>.self, forKey: .deleted)
        self.deleted = deleted
        archived = try c.decodeIfPresent(Versioned<Bool>.self, forKey: .archived) ?? .init(value: false, stamp: deleted.stamp)
        trashed = try c.decodeIfPresent(Versioned<Bool>.self, forKey: .trashed) ?? .init(value: false, stamp: deleted.stamp)
        restored = try c.decodeIfPresent(Stamp.self, forKey: .restored)
        expired = try c.decodeIfPresent(Bool.self, forKey: .expired) ?? false
        // Merging and editing count on it.
        card = kind == .card ? try c.decode(Card.self, forKey: .card) : nil
    }

    /// A new record with the values and password history of `source`.
    init(id: UUID, copying source: Credential, stamp: Stamp) {
        self.init(id: id, draft: CredentialDraft(source), stamp: stamp)
        password = source.password
        passwordHistory = source.passwordHistory
    }

    public var lastModified: Stamp { (valueStamps + [trashed.stamp, restored ?? deleted.stamp, deleted.stamp]).max()! }

    /// Of everything a user can edit, always in the same order.
    private var valueStamps: [Stamp] {
        [title.stamp, urls.stamp, username.stamp, password.stamp, notes.stamp, totpSecret.stamp,
         customFields.stamp, tags.stamp, favorite.stamp, archived.stamp] + (card?.stamps ?? [])
    }

    /// Gone for good, without values.
    var isRemoved: Bool { expired || Self.isRemoval(deleted, after: restored) }

    /// Whether the user removed the item and has not put it back since, on any device.
    private static func isRemoval(_ deleted: Versioned<Bool>, after restored: Stamp?) -> Bool {
        deleted.value && restored.map { $0 < deleted.stamp } ?? true
    }

    /// An edit made later, on a device that had not heard of the deletion, keeps the item out.
    public var isInTrash: Bool { trashed.value && !isRemoved && !valueStamps.contains { $0 > trashed.stamp } }

    /// Whether this has anything that `expired` had not when its values went: what is left of it still has the stamps.
    private func hasNews(for expired: Credential) -> Bool {
        trashed.stamp > expired.trashed.stamp || zip(valueStamps, expired.valueStamps).contains { $0 > $1 }
    }

    /// When Recently Deleted lets go of it. Only for an item that is in there.
    public var removalDate: Date { trashed.stamp.date.addingTimeInterval(Double(Self.daysInTrash) * 86_400) }

    /// Whether it may be filled in, suggested or listed where only logins in use belong.
    public var isLoginInUse: Bool { kind == .login && !archived.value && !isInTrash && !isRemoved }

    /// Applies a local edit. Only changed fields get the new stamp, so concurrent edits to other fields survive.
    /// Returns whether anything changed. A text in another Unicode spelling is a change, which `==` does not see: a
    /// website gets the bytes.
    mutating func apply(_ draft: CredentialDraft, stamp s: Stamp) -> Bool {
        var changed = false
        func set<V>(_ field: inout Versioned<V>, _ value: V, isSame: (V, V) -> Bool) {
            guard !isSame(field.value, value) else { return }
            field = .init(value: value, stamp: s)
            changed = true
        }
        func set(_ field: inout Versioned<String>, _ value: String) { set(&field, value) { $0.hasSameBytes(as: $1) } }
        func set(_ field: inout Versioned<Bool>, _ value: Bool) { set(&field, value, isSame: ==) }
        if !password.value.hasSameBytes(as: draft.password) { archive(password) }
        set(&title, draft.title); set(&urls, draft.urls) { $0.hasSameBytes(as: $1) }
        set(&username, draft.username); set(&password, draft.password); set(&notes, draft.notes)
        set(&totpSecret, draft.totpSecret); set(&customFields, draft.customFields) { $0.hasSameBytes(as: $1) }
        set(&tags, draft.tags) { $0.hasSameBytes(as: $1) }
        set(&favorite, draft.favorite); set(&archived, draft.archived)
        if var new = card {
            set(&new.holder, draft.card.holder); set(&new.number, draft.card.number); set(&new.expiry, draft.card.expiry)
            set(&new.code, draft.card.code); set(&new.pin, draft.card.pin)
            card = new
        }
        return changed
    }

    /// Moves the item to Recently Deleted or back.
    mutating func setInTrash(_ isInTrash: Bool, stamp: Stamp) {
        trashed = .init(value: isInTrash, stamp: stamp)
        if !isInTrash { restored = stamp }
    }

    /// Changes the tags of an item in Recently Deleted. It stays there, until the same day: a later stamp on the tags alone
    /// would take it out, and one of today on both would keep it longer.
    mutating func setTagsInTrash(_ new: [String], node: UUID) {
        var clock = HybridClock(node: node)
        clock.observe(trashed.stamp)
        let stamp = clock.now(wallMillis: 0)
        tags = .init(value: new, stamp: stamp)
        trashed.stamp = stamp
    }

    /// Lets go of an item whose time in Recently Deleted is up. Every device makes the same record of it.
    mutating func expire() {
        expired = true
        wipe()
    }

    /// Tombstones the record and wipes every secret, including history.
    mutating func markRemoved(stamp s: Stamp) {
        deleted = .init(value: true, stamp: s)
        wipe()
    }

    /// Clears values but keeps stamps. Applied after every merge that ends removed, so an edit made
    /// concurrently with the deletion on another device cannot leave its secret inside the tombstone.
    private mutating func wipe() {
        title.value = ""; urls.value = []; username.value = ""; password.value = ""; notes.value = ""
        totpSecret.value = ""; customFields.value = []; tags.value = []; favorite.value = false
        archived.value = false
        card?.wipe()
        passwordHistory = []
    }

    /// Adds passwords the login had elsewhere, newest first, to the free places of the history, so that none saved here
    /// is pushed out; none it has already. Returns whether any was added.
    mutating func remember(_ old: [PasswordHistoryEntry]) -> Bool {
        guard !old.isEmpty else { return false }
        var held = Set(passwordHistory.map { Data($0.password.utf8) })
        held.insert(Data(password.value.utf8))
        let new = old.filter { !$0.password.isEmpty && held.insert(Data($0.password.utf8)).inserted }
            .prefix(max(0, Self.historyLimit - passwordHistory.count))
        // Two passwords of one history never share a stamp: files imported one after the other can give the same.
        var stamps = Set(passwordHistory.map(\.stamp))
        // From the oldest up, so that a newer one of the same time counts past it and the order stays.
        let distinct = new.reversed().map { entry in
            var entry = entry
            while !stamps.insert(entry.stamp).inserted { entry.stamp.counter += 1 }
            return entry
        }
        let history = Self.normalizedHistory(passwordHistory + distinct)
        guard history != passwordHistory else { return false }
        passwordHistory = history
        return true
    }

    /// The history once the password is replaced, which pushes the oldest out of a full one.
    func historyAfterReplacingPassword() -> [PasswordHistoryEntry] {
        var login = self
        login.archive(password)
        return login.passwordHistory
    }

    private mutating func archive(_ old: Versioned<String>) {
        guard !old.value.isEmpty else { return }
        passwordHistory = Self.normalizedHistory(passwordHistory + [PasswordHistoryEntry(password: old.value, stamp: old.stamp)])
    }

    /// Field-wise last-writer-wins, history as a set union. Commutative and idempotent, so devices that keep meeting
    /// end up with the same. Not associative for a removed record: an edit that meets the
    /// removal before it meets a later putting back is gone with the rest of the values.
    ///
    /// What the user removed for good comes back only if it was put back later. What went because its time was up, which
    /// nobody decided, comes back if another device knows more of it than this record did: into use if that is later than
    /// the deletion, or else into Recently Deleted until the vault is next unlocked.
    public func merged(with other: Credential) -> Credential {
        precondition(id == other.id, "merging different records")
        let restored = [restored, other.restored].compactMap(\.self).max()
        if isRemoved != other.isRemoved,
           !Self.isRemoval(deleted.merged(with: other.deleted), after: restored) {
            var (kept, gone) = isRemoved ? (other, self) : (self, other)
            // With its own values: the emptied ones must not count as edits.
            if !gone.expired || kept.hasNews(for: gone) {
                kept.restored = restored
                kept.trashed = trashed.merged(with: other.trashed)
                return kept
            }
        }
        var m = self
        m.restored = restored
        m.expired = expired || other.expired
        m.title = title.merged(with: other.title)
        m.urls = urls.merged(with: other.urls)
        m.username = username.merged(with: other.username)
        m.password = password.merged(with: other.password)
        m.notes = notes.merged(with: other.notes)
        m.totpSecret = totpSecret.merged(with: other.totpSecret)
        m.customFields = customFields.merged(with: other.customFields)
        m.tags = tags.merged(with: other.tags)
        m.favorite = favorite.merged(with: other.favorite)
        m.archived = archived.merged(with: other.archived)
        m.trashed = trashed.merged(with: other.trashed)
        m.deleted = deleted.merged(with: other.deleted)
        if let card, let theirs = other.card { m.card = card.merged(with: theirs) }
        if m.isRemoved {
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
        // The password settles equal stamps, which two devices can give, so that every device has one order.
        Array(Set(entries).sorted { ($0.stamp, $0.password) > ($1.stamp, $1.password) }.prefix(historyLimit))
    }
}

/// A password generated for a web page, kept from before the page gets it so that it cannot be lost when the login is
/// never saved, or one copied from the app's own generator. It stays on this device: the list is not synced.
public struct GeneratedPassword: Codable, Hashable, Identifiable, Sendable {
    /// Only the newest are kept.
    public static let limit = 50

    public let id: UUID
    public let password: String
    /// Origin of the page it was generated for, e.g. `https://example.com`; empty if unknown.
    public let site: String
    public let stamp: Stamp
    /// True for one from the app's own generator, else absent, as in files from before there was one.
    public var madeInApp: Bool?

    public var date: Date { stamp.date }

    /// Newest first, capped. Taking the newest N of a union keeps merging associative.
    static func newest(_ entries: [GeneratedPassword]) -> [GeneratedPassword] {
        Array(Set(entries).sorted { $0.stamp > $1.stamp }.prefix(limit))
    }
}

/// Plain values for creating or editing a credential.
public struct CredentialDraft: Codable, Equatable, Sendable {
    public var title: String
    public var urls: [String]
    public var username: String
    public var password: String
    public var notes: String
    public var totpSecret: String
    public var customFields: [CustomField]
    public var tags: [String]
    public var favorite: Bool
    /// Only counts when the item is made.
    public var kind: ItemKind
    public var archived: Bool
    /// Only a card keeps it.
    public var card: CardDetails
    /// The user said that `totpSecret`, read from pasted text, is a code although it looks like a word. Only
    /// `pastedAsNew()` and `pasted(over:)` ask for it, and what they return does not have it.
    public var isCodeConfirmed = false

    public init(title: String = "", urls: [String] = [], username: String = "", password: String = "",
                notes: String = "", totpSecret: String = "", customFields: [CustomField] = [],
                tags: [String] = [], favorite: Bool = false, kind: ItemKind = .login, archived: Bool = false,
                card: CardDetails = CardDetails()) {
        self.title = title; self.urls = urls; self.username = username; self.password = password
        self.notes = notes; self.totpSecret = totpSecret; self.customFields = customFields
        self.tags = tags; self.favorite = favorite
        self.kind = kind; self.archived = archived; self.card = card
    }

    public init(_ c: Credential) {
        self.init(title: c.title.value, urls: c.urls.value, username: c.username.value,
                  password: c.password.value, notes: c.notes.value, totpSecret: c.totpSecret.value,
                  customFields: c.customFields.value, tags: c.tags.value, favorite: c.favorite.value,
                  kind: c.kind, archived: c.archived.value, card: c.card?.details ?? CardDetails())
    }

    public var isEmpty: Bool { username.isEmpty && password.isEmpty && totpSecret.isEmpty }
}
