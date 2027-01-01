import Foundation

/// The other password manager that a file with items is from, as against one with columns.
public enum ItemSource: Sendable {
    case onePassword, keePass

    public var name: String {
        switch self {
        case .onePassword: "1Password"
        case .keePass: "KeePass"
        }
    }
}

/// One item of a 1Password export or one entry of a KeePass file, as the reader of the format hands it on.
struct ImportItem {
    struct Field {
        var section = ""
        var title: String
        var value: String
        var isSecret = false
        var isOneTimeCode = false
        /// Part of a one-time code that cannot be computed, kept as it is.
        var isUnusableCode = false
    }

    struct OldPassword {
        var password: String
        /// When the password stopped being used, in seconds since 1970; zero if the file does not say.
        var time: Double
    }

    /// Nil for a login or a password; otherwise what 1Password calls the item, which becomes a tag.
    var type: String?
    var title = "", username = "", password = "", notes = ""
    var urls: [String] = [], tags: [String] = [], fields: [Field] = [], history: [OldPassword] = []
    var attachments: [String] = []
    /// The keys of the item that the format does not describe.
    var unknown: [String] = []
    /// What else the reader leaves out of the item.
    var omitted: [Omission.What] = []
    /// When the item was made, in seconds since 1970; zero if the file does not say.
    var created = 0.0
    /// The vault's name, if the file has more than one vault.
    var vault: String?
    var favorite = false, archived = false, trashed = false
}

extension LoginImport {
    static let attachmentsName = "Attached files"
    /// What a field without a name is called.
    static let unnamedField = "Field"
    /// How many custom fields a login gets from files; adding one looks at all before it.
    public static let fieldLimit = 1000

    /// A nil item is one that could not be read; with `lines`, the line each item stands on, it is told by that.
    /// `check` is called often, and throws to end the work.
    init(items: [ImportItem?], from source: ItemSource, outsideItems: [Omission] = [], lines: [Int]? = nil,
         check: () throws -> Void) rethrows {
        var rows: [ImportPreview.Addition] = [], unreadable: [Int] = [], empty: [Int] = [], otherCodes: [Int] = []
        var names: [Int: String] = [:], attachments: [ImportAttachment] = [], trashed: [Int] = []
        var unknown = outsideItems
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        for (index, item) in items.enumerated() {
            let number = index + 1
            try check()
            guard let item else {
                unreadable.append(number)
                names[number] = lines.map { "Line \($0[index])" } ?? "item \(number)"
                continue
            }
            guard !item.trashed else {
                trashed.append(number)
                names[number] = item.title.isEmpty ? "item \(number)" : item.title
                continue
            }
            // Once, however many fields of the item have the key.
            var told: Set<String> = []
            unknown += item.unknown.filter { told.insert($0).inserted }.map { .init(number, .unknown($0)) }
            unknown += item.omitted.map { .init(number, $0) }
            let (websites, longWebsites) = item.urls.importedAddresses
            var draft = CredentialDraft(title: item.title, urls: Self.unique(websites), username: item.username,
                                        password: item.password, notes: item.notes, favorite: item.favorite)
            var madeUpTitle = false
            if draft.title.isEmpty, let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
                (draft.title, madeUpTitle) = (host, true)
            }
            names[number] = draft.title.isEmpty ? "item \(number)" : draft.title
            var tags = item.tags.flatMap(\.lines) + (item.type.map { [$0] } ?? [])
            if let vault = item.vault { tags += vault.lines }
            if item.archived { tags.append("archived") }
            draft.tags = Self.unique(tags)

            // A title that two fields share does not say which is which.
            var titles: [String: Int] = [:]
            for field in item.fields { titles[field.title, default: 0] += 1 }
            var hasOtherCode = false, more: [String] = [], fields = FieldIndex(draft.customFields)
            func add(_ field: CustomField) {
                if let new = fields.insert(field) { draft.customFields.append(new) }
            }
            for field in item.fields + longWebsites.map({ .init(title: "Website", value: $0) }) where !field.value.isEmpty {
                try check()
                if field.isOneTimeCode {
                    if draft.totpSecret.isEmpty, TOTP(field.value) != nil {
                        draft.totpSecret = field.value
                        continue
                    }
                    hasOtherCode = true
                }
                if field.isUnusableCode { hasOtherCode = true }
                var name = field.title.isEmpty ? Self.unnamedField : field.title
                if titles[field.title, default: 0] > 1, !field.section.isEmpty { name = "\(field.section): \(name)" }
                guard draft.customFields.count < Self.fieldLimit else {
                    more.append("\(name): \(field.value)")
                    continue
                }
                add(CustomField(name: name, value: field.value, isSecret: field.isSecret || field.isOneTimeCode))
            }
            var joinedFields: (field: CustomField, count: Int)?
            if !more.isEmpty {
                let field = CustomField(name: "More fields", value: more.joined(separator: "\n"), isSecret: true)
                add(field)
                joinedFields = (field, more.count)
            }
            if hasOtherCode { otherCodes.append(number) }
            if !item.attachments.isEmpty {
                add(CustomField(name: Self.attachmentsName, value: item.attachments.joined(separator: "\n")))
                attachments += item.attachments.map { .init(number: number, file: $0) }
            }
            let (history, dropped) = try Self.history(of: item, password: draft.password, now: now, check: check)
            if draft == CredentialDraft() {
                guard !history.isEmpty else {
                    empty.append(number)
                    continue
                }
                (draft.title, madeUpTitle) = ("Old passwords", true)
            }
            rows.append(.init(number: number, draft: draft, history: history, droppedOldPasswords: dropped,
                              madeUpTitle: madeUpTitle, joinedFields: joinedFields))
        }
        self.init(sourceName: source.name, isOwnFile: false, rows: rows, unreadable: unreadable, empty: empty,
                  keptColumns: [], leftOut: [], unusableCodes: otherCodes, names: names, trashed: trashed,
                  attachments: attachments, unknown: unknown, itemSource: source)
    }

    /// The old passwords of `item`, newest first, each stamped with when it was set: when the one before it stopped
    /// being used, and for the oldest when the item was made. A password without a time of its own neither dates
    /// another nor is dated: those come last. Also how many there are over what a history keeps.
    private static func history(of item: ImportItem, password: String, now: UInt64,
                                check: () throws -> Void) rethrows -> ([PasswordHistoryEntry], dropped: Int) {
        let timed = item.history.filter { $0.time > 0 }.sorted { $0.time > $1.time }
        let old = timed + item.history.filter { $0.time <= 0 }
        // Not `Data`, which need not hash all of its bytes.
        var seen: Set<[UInt8]> = [Array(password.utf8)]
        let distinct = try old.indices.filter {
            try check()
            return !old[$0].password.isEmpty && seen.insert(Array(old[$0].password.utf8)).inserted
        }
        let entries = distinct.prefix(Credential.historyLimit).enumerated().map { position, index in
            var set = 0.0
            if index + 1 < timed.count {
                set = timed[index + 1].time
            } else if index < timed.count, timed.count == old.count, item.created <= timed[index].time {
                set = item.created
            }
            let millis = set > 0 ? min(set * 1000, Double(now)) : 0
            // The counter keeps the order of two of the same time, or of none.
            return PasswordHistoryEntry(password: old[index].password, stamp: Stamp(
                millis: UInt64(millis), counter: UInt32(Credential.historyLimit - position), node: importNode))
        }
        return (entries, distinct.count - entries.count)
    }

    /// The device that imported passwords are said to be from: the same in every import, so that a password two
    /// devices import from one file is one entry of the history after they sync, unless the login of one of them already
    /// had another with its stamp.
    private static let importNode = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
