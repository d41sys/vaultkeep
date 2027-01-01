import Foundation

/// One item of a 1Password export, as the reader of either of its formats hands it on.
struct OnePasswordItem {
    struct Field {
        var section = ""
        /// What 1Password calls the field, whatever the language of its title.
        var id = ""
        var title: String
        var value: String
        var isSecret = false
        var isOneTimeCode = false
    }

    struct OldPassword {
        var password: String
        /// When the password stopped being used, in seconds since 1970; zero if the file does not say.
        var time: Double
    }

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
    /// When the item was made, in seconds since 1970; zero if the file does not say.
    var created = 0.0
    /// The vault's name, if the file has more than one vault.
    var vault: String?
    var favorite = false, archived = false, trashed = false
}

extension OnePasswordItem {
    /// Takes out of `fields` what a card has a place for. A second value for a place, and a date that is none, stay.
    static func takeCard(from fields: inout [Field]) -> CardDetails {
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
        var card = CardDetails(holder: take("cardholder"), number: take("ccnum"), expiry: take("expiry", expiry),
                               code: take("cvv"), pin: take("pin"))
        if card.expiry.isEmpty, let month = fields.first(where: { $0.id == "expiry_mm" }),
           let year = fields.first(where: { $0.id == "expiry_yy" }), let date = expiry("\(month.value)/\(year.value)") {
            card.expiry = date
            fields.removeAll { $0.id == "expiry_mm" || $0.id == "expiry_yy" }
        }
        return card
    }

    /// `2027-08`, as `addTyped` writes a month, or `8/27` or `8/2027`, as on the card. Nil for what is no month.
    private static func expiry(_ text: String) -> String? {
        let month: Int?, year: Substring
        if let match = text.wholeMatch(of: /(\d{4})-(\d{2})/) {
            (month, year) = (Int(match.2), match.1)
        } else if let match = text.wholeMatch(of: /(\d{1,2})\/(\d{4}|\d{2})/) {
            (month, year) = (Int(match.1), match.2)
        } else {
            return nil
        }
        guard let month, (1...12).contains(month) else { return nil }
        return String(format: "%02d/", month) + year
    }
}

/// What both formats say the same way. A value that is not as expected is kept as it is, in a secret field.
extension OnePasswordItem {
    static func isEmpty(_ value: Any) -> Bool {
        value is NSNull || value as? String == "" || (value as? [Any])?.isEmpty == true
            || (value as? [String: Any])?.isEmpty == true
    }

    static func unknownKeys(of object: [String: Any], known: Set<String>) -> [String] {
        object.filter { !known.contains($0.key) && !isEmpty($0.value) }.keys.sorted()
    }

    /// The elements of a list; a value that is none is looked at as one element.
    static func list(_ value: Any?) -> [Any] {
        guard let value, !(value is NSNull) else { return [] }
        return value as? [Any] ?? [value]
    }

    mutating func noteUnknown(in object: [String: Any], known: Set<String>) {
        unknown += Self.unknownKeys(of: object, known: known)
    }

    /// The notes, web form fields, password, sections and old passwords of an item.
    mutating func readContents(_ contents: [String: Any], webFields: String,
                               sectionField: (_ item: inout OnePasswordItem, _ field: Any, _ section: String) -> Void) {
        notes = text(contents["notesPlain"], "Notes")
        for field in Self.list(contents[webFields]) { webField(field) }
        let other = text(contents["password"], "Password")
        if password.isEmpty, type == nil {
            password = other
        } else if !other.hasSameBytes(as: password) {
            add("Password", other, secret: true)
        }
        for section in Self.list(contents["sections"]) {
            guard let section = section as? [String: Any] else {
                keep("Section", section)
                continue
            }
            let title = section["title"] as? String ?? ""
            for field in Self.list(section["fields"]) { sectionField(&self, field, title) }
        }
        for old in Self.list(contents["passwordHistory"]) {
            if let old = old as? [String: Any], let value = old["value"] as? String {
                history.append(.init(password: value, time: (old["time"] as? NSNumber)?.doubleValue ?? 0))
            } else {
                keep("Old password", old)
            }
        }
    }

    /// A field of the web form the login was saved from.
    private mutating func webField(_ raw: Any) {
        guard let field = raw as? [String: Any] else {
            keep("Web form field", raw)
            return
        }
        let designation = field["designation"] as? String
        let name = [field["name"], field["id"], designation].lazy.compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
        guard let value = field["value"] as? String else {
            if let value = field["value"] { keep(name.isEmpty ? "Web form field" : name, value) }
            return
        }
        // Only a login or password has a username and password of its own.
        if type == nil, designation == "username", username.isEmpty {
            username = value
        } else if type == nil, designation == "password", password.isEmpty {
            password = value
        } else {
            add(name, value, secret: true)
        }
    }

    /// Adds the value of a section field of a type either format has. False if the type is none of them.
    mutating func addTyped(_ title: String, type: String, _ content: Any, in section: String,
                           isSecret: Bool = false) -> Bool {
        let number = content as? NSNumber
        func put(secret: Bool) {
            if let text = content as? String {
                add(title, text, in: section, secret: secret)
            } else {
                keep(title, content, in: section)
            }
        }
        switch type {
        case "string", "url", "URL", "menu", "gender", "phone", "creditCardType", "cctype", "reference":
            put(secret: isSecret)
        case "concealed", "creditCardNumber":
            put(secret: true)
        case "totp":
            if let text = content as? String {
                fields.append(.init(section: section, title: title, value: text, isOneTimeCode: true))
            } else {
                keep(title, content, in: section)
            }
        case "email":
            // An address with more to it than itself stays whole.
            let email = content as? [String: Any]
            let isAlone = email?.allSatisfy { $0.key == "email_address" || Self.isEmpty($0.value) } == true
            if let text = content as? String ?? (isAlone ? email?["email_address"] as? String : nil) {
                add(title, text, in: section, secret: false)
            } else {
                keep(title, content, in: section)
            }
        case "date":
            // Further off than some thousand years is no date.
            if let number, abs(number.doubleValue) < 1e11 {
                add(title, Date(timeIntervalSince1970: number.doubleValue).formatted(.iso8601.year().month().day()),
                    in: section, secret: false)
            } else {
                keep(title, content, in: section)
            }
        case "monthYear":
            // 202512 is December 2025.
            if let value = number?.intValue, (1...12).contains(value % 100), value >= 100_000, value < 1_000_000 {
                add(title, String(format: "%04d-%02d", value / 100, value % 100), in: section, secret: false)
            } else if number?.intValue != 0 {
                keep(title, content, in: section)
            }
        case "address":
            addAddress(title, content, in: section)
        default:
            return false
        }
        return true
    }

    private mutating func addAddress(_ title: String, _ content: Any, in section: String) {
        let parts = ["street", "city", "state", "zip", "country"]
        guard let address = content as? [String: Any],
              address.allSatisfy({ parts.contains($0.key) && ($0.value is String || $0.value is NSNull) })
        else {
            keep(title, content, in: section)
            return
        }
        let text = parts.compactMap { address[$0] as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
        add(title, text, in: section, secret: false)
    }

    mutating func add(_ title: String, _ value: String, in section: String = "", secret: Bool) {
        guard !value.isEmpty else { return }
        fields.append(.init(section: section, title: title, value: value, isSecret: secret))
    }

    /// A value that is not as the format describes it, as it stands in the file, in a secret field.
    mutating func keep(_ title: String, _ value: Any, in section: String = "") {
        if value is NSNull { return }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        let text = value as? String
            ?? (try? JSONSerialization.data(withJSONObject: value, options: options)).map { String(decoding: $0, as: UTF8.self) }
        add(title, text ?? "", in: section, secret: true)
    }

    mutating func text(_ value: Any?, _ name: String) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        keep(name, value)
        return ""
    }

    mutating func dictionary(_ value: Any?, _ name: String) -> [String: Any] {
        guard let value else { return [:] }
        if let object = value as? [String: Any] { return object }
        keep(name, value)
        return [:]
    }
}

extension LoginImport {
    static let attachmentsName = "Attached files"
    /// How many custom fields a login gets from files; adding one looks at all before it.
    public static let fieldLimit = 1000

    /// The logins of a 1Password export. A nil item is one that could not be read; with `lines`, the line each item
    /// stands on, it is told by that.
    init(onePassword items: [OnePasswordItem?], outsideItems: [Omission] = [], lines: [Int]? = nil) {
        var rows: [ImportPreview.Addition] = [], unreadable: [Int] = [], empty: [Int] = [], otherCodes: [Int] = []
        var names: [Int: String] = [:], attachments: [ImportAttachment] = [], trashed: [Int] = []
        var unknown = outsideItems, asLogins: [Int: ImportPreview.Addition] = [:]
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        for (index, item) in items.enumerated() {
            let number = index + 1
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
            let made = Self.draft(of: item, as: item.kind)
            var draft = made.draft, madeUpTitle = made.madeUpTitle
            names[number] = draft.title.isEmpty ? "item \(number)" : draft.title
            if made.hasOtherCode { otherCodes.append(number) }
            attachments += item.attachments.map { .init(number: number, file: $0) }
            let (history, dropped) = Self.history(of: item, password: draft.password, now: now)
            if item.kind != .login, draft != CredentialDraft(archived: item.archived) {
                let old = Self.draft(of: item, as: .login)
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
        self.init(sourceName: "1Password", isOwnFile: false, rows: rows, unreadable: unreadable, empty: empty,
                  keptColumns: [], leftOut: [], unusableCodes: otherCodes, names: names, trashed: trashed,
                  attachments: attachments, unknown: unknown, isFromOnePassword: true)
        self.asLogins = asLogins
    }

    /// The values of `item`. A secure note or card `as` a login is what version 0.1 made of it, for finding it again.
    private static func draft(of item: OnePasswordItem, as kind: ItemKind)
        -> (draft: CredentialDraft, madeUpTitle: Bool, joinedFields: (field: CustomField, count: Int)?, hasOtherCode: Bool) {
        var draft = CredentialDraft(title: item.title, urls: unique(item.urls.addresses), username: item.username,
                                    password: item.password, notes: item.notes, favorite: item.favorite,
                                    archived: item.archived)
        var madeUpTitle = false
        if draft.title.isEmpty, let host = draft.urls.lazy.compactMap({ URLMatcher.site($0)?.host }).first {
            (draft.title, madeUpTitle) = (host, true)
        }
        var tags = item.tags.flatMap(\.lines)
        if kind == .login, let type = item.type { tags.append(type) }
        if let vault = item.vault { tags += vault.lines }
        if item.archived, kind != item.kind { tags.append("archived") }
        draft.tags = unique(tags)

        var fields = item.fields
        if kind == .card { draft.card = OnePasswordItem.takeCard(from: &fields) }
        // A title that two fields share does not say which is which.
        var titles: [String: Int] = [:]
        for field in fields { titles[field.title, default: 0] += 1 }
        var hasOtherCode = false, more: [String] = []
        func add(_ name: String, _ value: String, secret: Bool) {
            if draft.customFields.count < fieldLimit {
                draft.add(CustomField(name: name, value: value, isSecret: secret))
            } else {
                more.append("\(name): \(value)")
            }
        }
        for field in fields where !field.value.isEmpty {
            if field.isOneTimeCode {
                if kind == .login, draft.totpSecret.isEmpty, TOTP(field.value) != nil {
                    draft.totpSecret = field.value
                    continue
                }
                hasOtherCode = true
            }
            var name = field.title.isEmpty ? "Field" : field.title
            if titles[field.title, default: 0] > 1, !field.section.isEmpty { name = "\(field.section): \(name)" }
            add(name, field.value, secret: field.isSecret || field.isOneTimeCode)
        }
        // Only a login shows old passwords.
        if kind != .login { for old in item.history where !old.password.isEmpty { add("Old password", old.password, secret: true) } }
        var joinedFields: (field: CustomField, count: Int)?
        if !more.isEmpty {
            let field = CustomField(name: "More fields", value: more.joined(separator: "\n"), isSecret: true)
            draft.add(field)
            joinedFields = (field, more.count)
        }
        if !item.attachments.isEmpty {
            draft.add(CustomField(name: attachmentsName, value: item.attachments.joined(separator: "\n")))
        }
        return (draft, madeUpTitle, joinedFields, hasOtherCode)
    }

    /// The old passwords of `item`, newest first, each stamped with when it was set: when the one before it stopped
    /// being used, and for the oldest when the item was made. A password without a time of its own neither dates
    /// another nor is dated: those come last. Also how many there are over what a history keeps.
    private static func history(of item: OnePasswordItem, password: String,
                                now: UInt64) -> ([PasswordHistoryEntry], dropped: Int) {
        let timed = item.history.filter { $0.time > 0 }.sorted { $0.time > $1.time }
        let old = timed + item.history.filter { $0.time <= 0 }
        var seen: Set<Data> = [Data(password.utf8)]
        let distinct = old.indices.filter { !old[$0].password.isEmpty && seen.insert(Data(old[$0].password.utf8)).inserted }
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
