import Foundation

/// The other password manager that a file with items is from, as against one with columns.
public enum ItemSource: Sendable {
    case onePassword, keePass, bitwarden, protonPass, dashlane

    public var name: String {
        switch self {
        case .onePassword: "1Password"
        case .keePass: "KeePass"
        case .bitwarden: "Bitwarden"
        case .protonPass: "Proton Pass"
        case .dashlane: "Dashlane"
        }
    }
}

/// One item of a 1Password, Bitwarden, Proton Pass or Dashlane export or one entry of a KeePass file, as the reader of the format hands it on.
struct ImportItem {
    struct Field {
        var section = ""
        /// What 1Password calls the field, whatever the language of its title.
        var id = ""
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

    /// VaultKeep wrote it, so the values of a card are just what was saved.
    var isOwn = false
    /// Nil for a login or a password; otherwise what 1Password calls the item, which becomes a tag unless it is a `kind`.
    var type: String?
    var kind: ItemKind { type.flatMap { Self.kinds[$0] } ?? .login }
    private static let kinds: [String: ItemKind] = ["secure note": .note, "credit card": .card]
    /// The tag by which version 0.1 told an item of this kind apart.
    static func tag(of kind: ItemKind) -> String? { kinds.first { $0.value == kind }?.key }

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

extension ImportItem {
    /// Takes out of `fields` what a card has a place for. A second value for a place, and a date that is none, stay.
    static func takeCard(from fields: inout [Field], isOwn: Bool) -> CardDetails {
        func take(_ id: String, _ text: (String) -> String? = { $0 }) -> String {
            // A value that was no text stands there as JSON.
            guard let index = fields.firstIndex(where: {
                $0.id == id && !$0.value.isEmpty && !$0.value.hasPrefix("{") && !$0.value.hasPrefix("[")
            }),
                  let value = text(fields[index].value)
            else { return "" }
            fields.remove(at: index)
            return value
        }
        var card = CardDetails(holder: take("cardholder"), number: take("ccnum"), expiry: take("expiry") { isOwn ? $0 : CardDetails.expiry($0) },
                               code: take("cvv"), pin: take("pin"))
        if card.expiry.isEmpty, let month = fields.first(where: { $0.id == "expiry_mm" }),
           let year = fields.first(where: { $0.id == "expiry_yy" }), let date = CardDetails.expiry("\(month.value)/\(year.value)") {
            card.expiry = date
            fields.removeAll { $0.id == "expiry_mm" || $0.id == "expiry_yy" }
        }
        return card
    }
}

extension LoginImport {
    static let attachmentsName = "Attached files"
    /// What a field without a name is called.
    static let unnamedField = "Field"
    /// How many custom fields a login gets from files; adding one looks at all before it.
    public static let fieldLimit = 1000

    /// A nil item is one that could not be read; with `places`, where each item stands in the file, it is told by that, and so is
    /// one without a title.
    /// `check` is called often, and throws to end the work.
    init(items: [ImportItem?], from source: ItemSource, outsideItems: [Omission] = [], places: [String]? = nil,
         check: () throws -> Void) rethrows {
        var rows: [ImportPreview.Addition] = [], unreadable: [Int] = [], empty: [Int] = [], otherCodes: [Int] = []
        var names: [Int: String] = [:], attachments: [ImportAttachment] = [], trashed: [Int] = []
        var unknown = outsideItems, asLogins: [Int: ImportPreview.Addition] = [:]
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        for (index, item) in items.enumerated() {
            let number = index + 1, place = places?[index] ?? "item \(number)"
            try check()
            guard let item else {
                unreadable.append(number)
                names[number] = place
                continue
            }
            guard !item.trashed else {
                trashed.append(number)
                names[number] = item.title.isEmpty ? place : item.title
                continue
            }
            // Once, however many fields of the item have the key.
            var told: Set<String> = []
            unknown += item.unknown.filter { told.insert($0).inserted }.map { .init(number, .unknown($0)) }
            unknown += item.omitted.map { .init(number, $0) }
            let made = try Self.draft(of: item, as: item.kind, check: check)
            var draft = made.draft, madeUpTitle = made.madeUpTitle
            names[number] = draft.title.isEmpty ? place : draft.title
            if made.hasOtherCode { otherCodes.append(number) }
            attachments += item.attachments.map { .init(number: number, file: $0) }
            let (history, dropped) = try Self.history(of: item, password: draft.password, now: now, check: check)
            if item.kind != .login, draft != CredentialDraft(archived: item.archived) {
                let old = try Self.draft(of: item, as: .login, check: check)
                asLogins[number] = .init(number: number, draft: old.draft, history: history, madeUpTitle: old.madeUpTitle,
                                         joinedFields: old.joinedFields)
                madeUpTitle = draft.become(item.kind)
                rows.append(.init(number: number, draft: draft, madeUpTitle: madeUpTitle, joinedFields: made.joinedFields))
                continue
            }
            if draft == CredentialDraft(archived: item.archived) {
                guard !history.isEmpty else {
                    empty.append(number)
                    continue
                }
                (draft.title, madeUpTitle) = ("Old passwords", true)
            }
            rows.append(.init(number: number, draft: draft, history: history, droppedOldPasswords: dropped,
                              madeUpTitle: madeUpTitle, joinedFields: made.joinedFields))
        }
        self.init(sourceName: source.name, isOwnFile: false, rows: rows, unreadable: unreadable, empty: empty,
                  keptColumns: [], leftOut: [], unusableCodes: otherCodes, names: names, trashed: trashed,
                  attachments: attachments, unknown: unknown, itemSource: source)
        self.asLogins = asLogins
    }

    /// The values of `item`. A secure note or card `as` a login is what version 0.1 made of it, for finding it again.
    private static func draft(of item: ImportItem, as kind: ItemKind, check: () throws -> Void) rethrows
        -> (draft: CredentialDraft, madeUpTitle: Bool, joinedFields: (field: CustomField, count: Int)?, hasOtherCode: Bool) {
        let (websites, longWebsites) = item.urls.importedAddresses
        var draft = CredentialDraft(title: item.title, urls: unique(websites, by: ExactText.init), username: item.username,
                                    password: item.password, notes: item.notes, favorite: item.favorite,
                                    archived: item.archived)
        var madeUpTitle = false
        if draft.title.isEmpty, let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
            (draft.title, madeUpTitle) = (host, true)
        }
        var tags = item.tags.flatMap(\.lines)
        if kind == .login, let type = item.type { tags.append(type) }
        if let vault = item.vault { tags += vault.lines }
        draft.tags = unique(tags, by: \.self)

        var fields = item.fields
        if kind == .card { draft.card = ImportItem.takeCard(from: &fields, isOwn: item.isOwn) }
        // A title that two fields share does not say which is which.
        var titles: [String: Int] = [:]
        for field in fields { titles[field.title, default: 0] += 1 }
        fields += longWebsites.map { .init(title: "Website", value: $0) }
        // Only a login shows old passwords.
        if kind != .login { fields += item.history.map { .init(title: "Old password", value: $0.password, isSecret: true) } }
        var hasOtherCode = false, more: [String] = [], index = FieldIndex(draft.customFields)
        func add(_ field: CustomField) {
            if let new = index.insert(field) { draft.customFields.append(new) }
        }
        for field in fields where !field.value.isEmpty {
            try check()
            if field.isOneTimeCode {
                if kind == .login, draft.totpSecret.isEmpty, TOTP(field.value) != nil {
                    draft.totpSecret = field.value
                    continue
                }
                hasOtherCode = true
            }
            if field.isUnusableCode { hasOtherCode = true }
            var name = field.title.isEmpty ? unnamedField : field.title
            if titles[field.title, default: 0] > 1, !field.section.isEmpty { name = "\(field.section): \(name)" }
            guard draft.customFields.count < fieldLimit else {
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
        if !item.attachments.isEmpty { add(CustomField(name: attachmentsName, value: item.attachments.joined(separator: "\n"))) }
        return (draft, madeUpTitle, joinedFields, hasOtherCode)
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

    private static func unique<Key: Hashable>(_ values: [String], by key: (String) -> Key) -> [String] {
        var seen: Set<Key> = []
        return values.filter { seen.insert(key($0)).inserted }
    }
}
