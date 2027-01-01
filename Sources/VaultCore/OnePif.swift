import Foundation

/// How a `.1pif` export was picked, which decides whether its attached files can be named.
public enum OnePifPick: Sendable { case file, folder }

/// The reader of the `.1pif` files of 1Password 7. 1Password does not describe them. What is read here follows what
/// these converters read and write, all under the MIT licence:
///
/// - https://github.com/IngmarStein/1pif-to-csv: one object a line and lines of `***` between them, the folder with
///   `data.1pif`, `title`, `location`, `URLs`, web form fields, old passwords, sections and their `k`, `n`, `t`, `v`.
/// - https://github.com/rubenv/1pif-to-kdbx: `typeName`, `trashed`, the values a type has beside its sections, and
///   `htmlAction` as the address of an item that has no other.
/// - https://github.com/buttercup/buttercup-importer: `folderUuid` and the `system.folder` items.
/// - https://github.com/joewilliams/1pass2apple: the `attachments` folder, with a folder for each item by its `uuid`.
/// - https://github.com/martinvehmas/bitwarden-1password: `openContents.tags`.
///
/// Guesses, which no source shows: `faveIndex` marks a favorite; a `TOTP_` name or an `otpauth:` value is a one-time
/// code (one source shows both at once); `system.Tombstone` is a deleted item; some of the type names; that an address
/// is written as in `.1pux`. No source shows how an archived item is marked, so that is not read.
///
/// Every value of the file goes into its login or is listed, and a key that is not read is listed by its name. Left
/// without a word are only: what 1Password keeps for itself (the identifiers, times, hashes and security level of an
/// item, `scope`, the settings of a field, and `htmlMethod`, `htmlName` and `htmlID` of the web form); the labels of
/// websites; the label of a field that has no value; and the title of a section whose fields' labels tell them apart.
extension LoginImport {
    /// Whether `data` is of this format, by its first line.
    public static func isOnePif(_ data: Data) -> Bool { OnePif.startsWithAnItem(data) }

    /// `data` is the `data.1pif` of an export. `attached` names the files in the export's folder, by the ID of the item
    /// each belongs to, with those of no item under an empty ID; nil if the data file itself was picked. `beside` names
    /// what else the folder holds.
    public init(onePif data: Data, attached: [String: [String]]? = nil,
                beside: [String] = []) throws(OnePasswordFileError) {
        var file = try OnePif.read(data, attached: attached ?? [:])
        file.outside += beside.map { .init(nil, .besideData($0)) }
        self.init(onePassword: file.items, outsideItems: file.outside, lines: file.lines)
        onePif = attached == nil ? .file : .folder
        leavesFiles = !(attached ?? [:]).isEmpty || !beside.isEmpty
    }
}

private enum OnePif {
    private typealias Object = [String: Any]

    private struct Folder {
        let title: String
        let parent: String?
        let trashed: Bool
    }

    /// Whether the first line is one of an item or a folder of this format.
    static func startsWithAnItem(_ data: Data) -> Bool {
        var start = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.startIndex + 3 : data.startIndex
        while start < data.endIndex, isSpace(data[start]) || data[start] == 0x0A { start += 1 }
        let line = data[start..<(data[start...].firstIndex(of: 0x0A) ?? data.endIndex)]
        let object = try? JSONSerialization.jsonObject(with: line) as? Object
        return object?["typeName"] is String || object?["secureContents"] != nil
    }

    static func read(_ data: Data, attached: [String: [String]]) throws(OnePasswordFileError)
        -> (items: [OnePasswordItem?], lines: [Int], outside: [Omission]) {
        /// An object of nil is a line that cannot be read.
        var entries: [(line: Int, object: Object?)] = []
        var folders: [String: Folder] = [:], folderOrder: [String] = []
        var outside: [Omission] = []
        var line = 0, start = data.startIndex
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { start += 3 }
        while start < data.endIndex {
            line += 1
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            var text = data[start..<end].drop(while: isSpace)
            start = end < data.endIndex ? end + 1 : end
            while let last = text.last, isSpace(last) { text.removeLast() }
            // The separator lines.
            if text.isEmpty || text.starts(with: "***".utf8) { continue }
            let object = autoreleasepool { try? JSONSerialization.jsonObject(with: text) as? Object }
            let type = object?["typeName"] as? String
            if let object, let type, type.hasPrefix("system.folder") {
                let id = object["uuid"] as? String ?? "line \(line)"
                let title = object["title"] as? String ?? ""
                if let value = object["title"], !(value is String), !OnePasswordItem.isEmpty(value) {
                    outside.append(.init(nil, .outsideItems("Folder on line \(line)", key: "title")))
                }
                folders[id] = .init(title: title, parent: object["folderUuid"] as? String, trashed: isTrashed(object))
                folderOrder.append(id)
                let place = title.isEmpty ? "Folder on line \(line)" : "Folder “\(title)”"
                var keys = OnePasswordItem.unknownKeys(of: object, known: itemKeys.subtracting(["location"]))
                for name in ["secureContents", "openContents"] {
                    guard let value = object[name], !OnePasswordItem.isEmpty(value) else { continue }
                    keys += (value as? Object).map { OnePasswordItem.unknownKeys(of: $0, known: ["scope"]) } ?? [name]
                }
                outside += keys.map { .init(nil, .outsideItems(place, key: $0)) }
                continue
            }
            let isItem = type != nil || object?["secureContents"] != nil
            entries.append((line, isItem ? object : nil))
            guard entries.count <= LoginImport.rowLimit else { throw .tooManyItems }
        }
        guard entries.contains(where: { $0.object != nil }) else { throw .noItems }

        var unclaimed = attached, used: Set<String> = []
        let items = entries.map { entry -> OnePasswordItem? in
            guard let object = entry.object else { return nil }
            var item = item(object)
            let files = (object["uuid"] as? String).flatMap { unclaimed.removeValue(forKey: $0) }
            guard !item.trashed else { return item }
            item.attachments = files ?? []
            // The names of the folder and of those it is in, as tags.
            var id = object["folderUuid"] as? String, seen: Set<String> = []
            while let current = id, let folder = folders[current], seen.insert(current).inserted {
                used.insert(current)
                if !folder.title.isEmpty { item.tags.append(folder.title) }
                id = folder.parent
            }
            return item
        }
        for id in folderOrder where !used.contains(id) {
            if let folder = folders[id], !folder.title.isEmpty || folder.trashed {
                outside.append(.init(nil, .folder(folder.title, trashed: folder.trashed)))
            }
        }
        outside += unclaimed.sorted { $0.key < $1.key }.flatMap(\.value).map { .init(nil, .attachment($0)) }
        return (items, entries.map(\.line), outside)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D }

    private static func isTrashed(_ object: Object) -> Bool {
        (object["trashed"] as? NSNumber)?.boolValue == true || object["typeName"] as? String == "system.Tombstone"
    }

    private static func item(_ object: Object) -> OnePasswordItem {
        var item = OnePasswordItem()
        let type = object["typeName"] as? String ?? ""
        item.type = type == "webforms.WebForm" || type == "passwords.Password" ? nil
            : types[type] ?? (type.isEmpty ? "1Password item" : type)
        item.created = (object["createdAt"] as? NSNumber)?.doubleValue ?? 0
        item.trashed = isTrashed(object)
        item.title = item.text(object["title"], "Title")
        guard !item.trashed else { return item }
        item.noteUnknown(in: object, known: itemKeys)
        if let value = object["typeName"], !(value is String) { item.keep("Type", value) }
        let open = item.dictionary(object["openContents"], "Tags")
        item.noteUnknown(in: open, known: openKeys)
        for tag in OnePasswordItem.list(open["tags"]) {
            if let tag = tag as? String { item.tags.append(tag) } else { item.keep("Tag", tag) }
        }
        let favorite = object["faveIndex"] ?? open["faveIndex"]
        item.favorite = (favorite as? NSNumber)?.intValue ?? 0 > 0

        var contents = item.dictionary(object["secureContents"], "Details")
        item.urls = [item.text(object["location"], "Website")]
        for entry in OnePasswordItem.list(contents["URLs"]) {
            if let entry = entry as? Object, let url = entry["url"] as? String {
                item.urls.append(url)
                note(&item, entry, texts: ["url", "label"])
            } else {
                item.keep("Website", entry)
            }
        }
        item.urls.removeAll(where: \.isEmpty)
        // The address the web form was sent to: the only one there is, or one more thing to keep.
        if let action = contents["htmlAction"], !OnePasswordItem.isEmpty(action) {
            if item.urls.isEmpty, let url = action as? String {
                item.urls = [url]
            } else if !item.urls.contains(where: { $0 == action as? String }) {
                if let url = action as? String {
                    item.add("Form address", url, secret: false)
                } else {
                    item.keep("Form address", action)
                }
            }
        }
        for field in OnePasswordItem.list(contents["fields"]) {
            if let field = field as? Object { note(&item, field, texts: ["name", "designation", "id", "type"], others: ["value"]) }
        }
        for old in OnePasswordItem.list(contents["passwordHistory"]) {
            if let old = old as? Object { note(&item, old, texts: [], others: ["value", "time"]) }
        }
        // What a type other than a login has as its password is one of its values, which a section may hold already.
        let password = item.type == nil ? nil : contents.removeValue(forKey: "password")

        // The values of the section fields as they were imported, by the fields' own names.
        var imported: [String: [(type: String, value: String)]] = [:]
        item.readContents(contents, webFields: "fields") { item, raw, section in
            let count = item.fields.count
            sectionField(&item, raw, in: section)
            if let field = raw as? Object, let name = field["n"] as? String, item.fields.count > count {
                item.fields[count].id = name
                imported[name, default: []].append((field["k"] as? String ?? "", item.fields[count].value))
            }
        }
        for section in OnePasswordItem.list(contents["sections"]) {
            guard let section = section as? Object else { continue }
            note(&item, section, texts: ["name", "title"], others: ["fields"])
            for field in OnePasswordItem.list(section["fields"]) {
                if let field = field as? Object { note(&item, field, texts: ["n", "t", "k"], others: ["v", "a"]) }
            }
        }

        var beside = contents.filter { !contentKeys.contains($0.key) }
        beside["password"] = password
        for key in beside.keys.sorted() {
            guard let value = beside[key], !OnePasswordItem.isEmpty(value) else { continue }
            // Only a login or password has a username of its own, which no section takes from it.
            if item.type == nil, key == "username", let username = value as? String {
                if item.username.isEmpty { item.username = username }
                if item.username.hasSameBytes(as: username) { continue }
            }
            if holds(imported, key, value) { continue }
            let count = item.fields.count
            item.keep(key == "password" ? "Password" : key, value)
            if item.fields.count > count { item.fields[count].id = key }
        }
        return item
    }

    /// Whether a section field of the value's name was imported with the same value, so that `value`, which stands
    /// beside the sections, is there already.
    private static func holds(_ imported: [String: [(type: String, value: String)]], _ name: String,
                              _ value: Any) -> Bool {
        if imported[name]?.contains(where: { field in
            // As the field's type would import it: a date is a number in the file.
            var other = OnePasswordItem()
            if !other.addTyped("", type: field.type, value, in: "") { other.keep("", value) }
            return other.fields.first?.value.hasSameBytes(as: field.value) == true
        }) == true {
            return true
        }
        // The day, month or year of a date of a section.
        guard let part = ["_yy", "_mm", "_dd"].firstIndex(where: name.hasSuffix),
              let number = (value as? NSNumber)?.intValue ?? (value as? String).flatMap({ Int($0) })
        else { return false }
        return imported[String(name.dropLast(3))]?.contains { field in
            let date = field.value.split(separator: "-")
            return (field.type == "date" || field.type == "monthYear") && part < date.count && Int(date[part]) == number
        } == true
    }

    /// Lists the keys of `object` that are not read, and those that should hold text and hold something else.
    private static func note(_ item: inout OnePasswordItem, _ object: Object, texts: Set<String>,
                             others: Set<String> = []) {
        item.noteUnknown(in: object.filter { !($0.value is String && texts.contains($0.key)) }, known: others)
    }

    private static func sectionField(_ item: inout OnePasswordItem, _ raw: Any, in section: String) {
        guard let field = raw as? Object else {
            item.keep("Field", raw, in: section)
            return
        }
        let name = field["n"] as? String ?? ""
        var title = field["t"] as? String ?? ""
        if title.isEmpty { title = name }
        guard let value = field["v"], !(value is NSNull), value as? String != "" else { return }
        if let code = value as? String, name.hasPrefix("TOTP_") || code.hasPrefix("otpauth://") {
            item.fields.append(.init(section: section, title: title, value: code, isOneTimeCode: true))
        } else if !item.addTyped(title, type: field["k"] as? String ?? "", value, in: section, isSecret: name == "ccnum") {
            item.keep(title, value, in: section)
        }
    }

    /// Those that are read, and 1Password's own.
    private static let itemKeys: Set = ["uuid", "updatedAt", "createdAt", "txTimestamp", "locationKey", "securityLevel",
                                        "contentsHash", "title", "location", "typeName", "folderUuid", "openContents",
                                        "secureContents", "trashed", "faveIndex"]
    private static let openKeys: Set = ["tags", "faveIndex", "scope"]
    private static let contentKeys: Set = ["fields", "URLs", "notesPlain", "password", "passwordHistory", "sections",
                                           "htmlAction", "htmlMethod", "htmlName", "htmlID"]

    private static let types = [
        "wallet.financial.CreditCard": "credit card", "securenotes.SecureNote": "secure note",
        "identities.Identity": "identity", "wallet.computer.License": "software license",
        "wallet.financial.BankAccountUS": "bank account", "wallet.computer.Database": "database",
        "wallet.government.DriversLicense": "driver license", "wallet.government.HuntingLicense": "outdoor license",
        "wallet.membership.Membership": "membership", "wallet.government.Passport": "passport",
        "wallet.membership.RewardProgram": "reward program", "wallet.government.SsnUS": "social security number",
        "wallet.computer.Router": "wireless router", "wallet.computer.UnixServer": "server",
        "wallet.onlineservices.Email.v2": "email account",
    ]
}
