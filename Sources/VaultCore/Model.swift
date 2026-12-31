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
    }

    /// A new record with the values and password history of `source`.
    init(id: UUID, copying source: Credential, stamp: Stamp) {
        self.init(id: id, draft: CredentialDraft(source), stamp: stamp)
        password = source.password
        passwordHistory = source.passwordHistory
    }

    public var lastModified: Stamp {
        [title.stamp, urls.stamp, username.stamp, password.stamp, notes.stamp, totpSecret.stamp,
         customFields.stamp, tags.stamp, favorite.stamp, deleted.stamp].max()!
    }

    /// Applies a local edit. Only changed fields get the new stamp, so concurrent edits to other fields survive.
    /// Returns whether anything changed. A username or password in another Unicode spelling is a change, which `==`
    /// does not see: a website gets the bytes.
    mutating func apply(_ draft: CredentialDraft, stamp s: Stamp) -> Bool {
        var changed = false
        func set<V>(_ field: inout Versioned<V>, _ value: V, isSame: (V, V) -> Bool) {
            guard !isSame(field.value, value) else { return }
            field = .init(value: value, stamp: s)
            changed = true
        }
        func set<V: Equatable>(_ field: inout Versioned<V>, _ value: V) { set(&field, value, isSame: ==) }
        if !password.value.hasSameBytes(as: draft.password) { archive(password) }
        set(&title, draft.title); set(&urls, draft.urls); set(&username, draft.username) { $0.hasSameBytes(as: $1) }
        set(&password, draft.password) { $0.hasSameBytes(as: $1) }
        set(&notes, draft.notes)
        set(&totpSecret, draft.totpSecret); set(&customFields, draft.customFields); set(&tags, draft.tags)
        set(&favorite, draft.favorite)
        return changed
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
        // The password settles equal stamps, which two devices can give, so that every device has one order.
        Array(Set(entries).sorted { ($0.stamp, $0.password) > ($1.stamp, $1.password) }.prefix(historyLimit))
    }
}

/// A password generated for a web page, kept from before the page gets it so that it cannot be lost when the login is
/// never saved. It stays on this device: the list is not synced.
public struct GeneratedPassword: Codable, Hashable, Identifiable, Sendable {
    /// Only the newest are kept.
    public static let limit = 50

    public let id: UUID
    public let password: String
    /// Origin of the page it was generated for, e.g. `https://example.com`; empty if unknown.
    public let site: String
    public let stamp: Stamp

    public var date: Date { stamp.date }

    /// Newest first, capped. Taking the newest N of a union keeps merging associative.
    static func newest(_ entries: [GeneratedPassword]) -> [GeneratedPassword] {
        Array(Set(entries).sorted { $0.stamp > $1.stamp }.prefix(limit))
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
    /// The user said that `totpSecret`, read from pasted text, is a code although it looks like a word. Only
    /// `pastedAsNew()` and `pasted(over:)` ask for it, and what they return does not have it.
    public var isCodeConfirmed = false

    public init(title: String = "", urls: [String] = [], username: String = "", password: String = "",
                notes: String = "", totpSecret: String = "", customFields: [CustomField] = [],
                tags: [String] = [], favorite: Bool = false) {
        self.title = title; self.urls = urls; self.username = username; self.password = password
        self.notes = notes; self.totpSecret = totpSecret; self.customFields = customFields
        self.tags = tags; self.favorite = favorite
    }

    public init(_ c: Credential) {
        self.init(title: c.title.value, urls: c.urls.value, username: c.username.value,
                  password: c.password.value, notes: c.notes.value, totpSecret: c.totpSecret.value,
                  customFields: c.customFields.value, tags: c.tags.value, favorite: c.favorite.value)
    }

    public var isEmpty: Bool { username.isEmpty && password.isEmpty && totpSecret.isEmpty }
}
