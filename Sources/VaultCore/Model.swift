import Foundation

/// Hybrid logical clock stamp. Total order: wall time, then counter, then node id,
/// so two devices can never produce equal stamps and merges are deterministic.
public struct Stamp: Codable, Comparable, Hashable, Sendable {
    /// Sentinel stamp that sorts strictly before every real clock stamp, used for backward-compatible
    /// defaults when decoding legacy v1 records.
    public static let zero = Stamp(millis: 0, counter: 0, node: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)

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

/// Metadata for one encrypted file attachment stored alongside the vault file.
/// Only compact metadata lives inside the encrypted vault record so AutoFill never reads blob bytes.
public struct AttachmentRef: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// Sanitized basename (`<= 255` UTF-8 bytes, no path separators or control characters).
    public var filename: String
    public var mimeType: String
    public var byteCount: Int
    /// 64 lowercase hexadecimal characters of the plaintext SHA-256 digest.
    public var sha256Hex: String
    public var createdAt: Date

    public init(id: UUID = UUID(), filename: String, mimeType: String,
                byteCount: Int, sha256Hex: String, createdAt: Date = Date()) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.createdAt = createdAt
    }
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
    public var attachments: Versioned<[AttachmentRef]>
    /// Newest first. Grow-only across devices: every password that stopped being current, on any device,
    /// including the loser of a concurrent edit, ends up here.
    public private(set) var passwordHistory: [PasswordHistoryEntry]
    /// Tombstone. Deleted records stay in the vault so the deletion reaches other devices.
    public var deleted: Versioned<Bool>

    private enum CodingKeys: String, CodingKey {
        case id, title, urls, username, password, notes, totpSecret
        case customFields, tags, favorite, attachments, passwordHistory, deleted
    }

    public init(from decoder: any Decoder) throws {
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
        attachments = try c.decodeIfPresent(Versioned<[AttachmentRef]>.self, forKey: .attachments)
            ?? Versioned(value: [], stamp: .zero)
        passwordHistory = try c.decode([PasswordHistoryEntry].self, forKey: .passwordHistory)
        deleted = try c.decode(Versioned<Bool>.self, forKey: .deleted)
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
        attachments = .init(value: draft.attachments, stamp: draft.attachments.isEmpty ? .zero : s)
        passwordHistory = []
        deleted = .init(value: false, stamp: s)
    }

    public var lastModified: Stamp {
        [title.stamp, urls.stamp, username.stamp, password.stamp, notes.stamp, totpSecret.stamp,
         customFields.stamp, tags.stamp, favorite.stamp, attachments.stamp, deleted.stamp].max()!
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
        set(&attachments, draft.attachments)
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
        attachments.value = []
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
        m.attachments = attachments.merged(with: other.attachments)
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
    public var attachments: [AttachmentRef]

    public init(title: String = "", urls: [String] = [], username: String = "", password: String = "",
                notes: String = "", totpSecret: String = "", customFields: [CustomField] = [],
                tags: [String] = [], favorite: Bool = false, attachments: [AttachmentRef] = []) {
        self.title = title; self.urls = urls; self.username = username; self.password = password
        self.notes = notes; self.totpSecret = totpSecret; self.customFields = customFields
        self.tags = tags; self.favorite = favorite; self.attachments = attachments
    }

    public init(_ c: Credential) {
        self.init(title: c.title.value, urls: c.urls.value, username: c.username.value,
                  password: c.password.value, notes: c.notes.value, totpSecret: c.totpSecret.value,
                  customFields: c.customFields.value, tags: c.tags.value, favorite: c.favorite.value,
                  attachments: c.attachments.value)
    }

    public var isEmpty: Bool { username.isEmpty && password.isEmpty && totpSecret.isEmpty && attachments.isEmpty }
}
