import Foundation

/// Why a 1Password file is refused as a whole.
public enum OnePasswordFileError: Error, Equatable, Sendable {
    /// Not a ZIP file, or one that is damaged or cut short.
    case damagedArchive
    case encrypted
    /// A ZIP file without the data file of a 1Password export.
    case notAnExport
    case damagedData
    /// The data file in the archive is over the limit.
    case tooLarge
    /// The whole file, attached files included, is over what a ZIP file without the large format holds.
    case fileTooLarge
    case tooManyItems
}

/// The reader of `.1pux` files, as https://support.1password.com/1pux-format/ describes them: a ZIP file whose
/// `export.data` is JSON, with accounts, their vaults and their items.
extension LoginImport {
    public static let onePuxDataLimit = 200 * 1024 * 1024
    static let onePuxDataName = "export.data"

    public init(onePux archive: Data) throws(OnePasswordFileError) {
        let data: Data
        do {
            data = try ZipArchive.file(Self.onePuxDataName, in: archive, limit: Self.onePuxDataLimit)
        } catch {
            throw switch error {
            case .damaged: .damagedArchive
            case .encrypted: .encrypted
            case .tooLarge: .tooLarge
            case .missing: .notAnExport
            }
        }
        let file = try OnePux.items(in: data)
        self.init(onePassword: file.items, outsideItems: file.outside)
    }
}

/// Reads the JSON. A value that is not as described is kept as it is, in a secret field, rather than dropped; a key
/// beyond what is described, of the file, an account, a vault, an item, its overview or its details, is told by its
/// name. Only the data file is read, so what the other files of the archive say of the export is not looked at.
private struct OnePux {
    private typealias Object = [String: Any]

    private var item = OnePasswordItem()
    /// The names of the item's documents, which the file can give in two places.
    private var documents: Set<String> = []

    static func items(in data: Data) throws(OnePasswordFileError)
        -> (items: [OnePasswordItem?], outside: [Omission]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let accounts = root["accounts"] as? [Any]
        else { throw .damagedData }
        var vaults: [(name: String, items: [Any])] = [], count = 0, number = 0
        var outside: [Omission] = []
        func note(_ place: String, _ object: Object, known: Set<String>) {
            outside += unknownKeys(of: object, known: known).map { .init(nil, .outsideItems(place, key: $0)) }
        }
        /// The attributes of an account or a vault, if they are as described.
        func attributes(_ owner: Object, _ place: String, known: Set<String>) -> Object {
            guard let value = owner["attrs"] else { return [:] }
            guard let attributes = value as? Object else {
                if !isEmpty(value) { outside.append(.init(nil, .outsideItems(place, key: "attrs"))) }
                return [:]
            }
            note(place, attributes, known: known)
            return attributes
        }
        note("File", root, known: ["accounts"])
        for account in accounts {
            guard let account = account as? Object, let list = account["vaults"] as? [Any] else { throw .damagedData }
            note("Account", account, known: ["attrs", "vaults"])
            _ = attributes(account, "Account", known: accountAttributes)
            for vault in list {
                guard let vault = vault as? Object, let items = vault["items"] as? [Any] else { throw .damagedData }
                count += items.count
                guard count <= LoginImport.rowLimit else { throw .tooManyItems }
                number += 1
                let name = (vault["attrs"] as? Object)?["name"] as? String ?? ""
                let place = name.isEmpty ? "Vault \(number)" : "Vault “\(name)”"
                note(place, vault, known: ["attrs", "items"])
                let attributes = attributes(vault, place, known: vaultAttributes)
                if let description = attributes["desc"], !isEmpty(description) {
                    outside.append(.init(nil, .outsideItems(place, key: nil)))
                }
                vaults.append((name, items))
            }
        }
        let items = vaults.flatMap { vault in
            vault.items.map { raw in
                var read = OnePux.item(raw)
                if vaults.count > 1, !vault.name.isEmpty { read?.vault = vault.name }
                return read
            }
        }
        return (items, outside)
    }

    /// Of the attributes above the items, only a vault's name is imported, as a tag where there are several, and its
    /// description, which the user typed, is listed. The others are left without a word: who the account is (its name,
    /// email address and address of the service) is not in the vault, and `uuid`, `avatar` and `type` are 1Password's own.
    private static let accountAttributes: Set = ["accountName", "name", "avatar", "email", "uuid", "domain"]
    private static let vaultAttributes: Set = ["uuid", "desc", "avatar", "name", "type"]

    private static func isEmpty(_ value: Any) -> Bool {
        value is NSNull || value as? String == "" || (value as? [Any])?.isEmpty == true
            || (value as? Object)?.isEmpty == true
    }

    private static func unknownKeys(of object: Object, known: Set<String>) -> [String] {
        object.filter { !known.contains($0.key) && !isEmpty($0.value) }.keys.sorted()
    }

    private static func item(_ raw: Any) -> OnePasswordItem? {
        guard var object = raw as? Object else { return nil }
        var beside: Any?
        if let wrapped = object["item"] as? Object { (beside, object) = (object["file"], wrapped) }
        // A file that stands by itself among the items.
        if object["overview"] == nil, object["details"] == nil, let file = object["file"] as? Object,
           let name = attachmentName(file) {
            return OnePasswordItem(type: "document", title: name, attachments: [name])
        }
        guard object["overview"] != nil || object["details"] != nil else { return nil }
        var reader = OnePux()
        reader.read(object)
        if let beside, !reader.item.trashed { reader.attach(beside, as: "Attached file") }
        return reader.item
    }

    private mutating func read(_ object: Object) {
        let category = object["categoryUuid"] as? String ?? ""
        item.type = category == "001" || category == "005" ? nil : Self.types[category] ?? "1Password item"
        item.created = (object["createdAt"] as? NSNumber)?.doubleValue ?? 0
        item.favorite = (object["favIndex"] as? NSNumber)?.intValue ?? 0 > 0
        let state = object["state"] as? String
        item.archived = state == "archived"
        item.trashed = (object["trashed"] as? NSNumber)?.boolValue == true || state == "trashed" || state == "deleted"
        let overview = dictionary(object["overview"], "Overview")
        item.title = text(overview["title"], "Title")
        guard !item.trashed else { return }
        noteUnknown(in: object, known: Self.itemKeys)
        noteUnknown(in: overview, known: Self.overviewKeys)

        item.urls = [text(overview["url"], "Website")]
        for entry in list(overview["urls"]) {
            if let url = (entry as? Object)?["url"] as? String { item.urls.append(url) } else { keep("Website", entry) }
        }
        item.urls.removeAll(where: \.isEmpty)
        for tag in list(overview["tags"]) {
            if let tag = tag as? String { item.tags.append(tag) } else { keep("Tag", tag) }
        }

        let details = dictionary(object["details"], "Details")
        noteUnknown(in: details, known: Self.detailKeys)
        item.notes = text(details["notesPlain"], "Notes")
        for field in list(details["loginFields"]) { loginField(field) }
        let password = text(details["password"], "Password")
        if item.password.isEmpty, item.type == nil {
            item.password = password
        } else if password != item.password {
            add("Password", password, secret: true)
        }
        for section in list(details["sections"]) {
            guard let section = section as? Object else {
                keep("Section", section)
                continue
            }
            let title = section["title"] as? String ?? ""
            for field in list(section["fields"]) { sectionField(field, in: title) }
        }
        for old in list(details["passwordHistory"]) {
            if let old = old as? Object, let value = old["value"] as? String {
                item.history.append(.init(password: value, time: (old["time"] as? NSNumber)?.doubleValue ?? 0))
            } else {
                keep("Old password", old)
            }
        }
        if let document = details["documentAttributes"] { attach(document, as: "Document") }
        if let file = object["file"] { attach(file, as: "Attached file") }
    }

    /// Those that are read, and 1Password's own: the line under the title, the strength of the password, icons and which
    /// warnings are hidden.
    private static let overviewKeys: Set = ["title", "url", "urls", "tags", "subtitle", "ainfo", "ps", "pbe", "pgrng",
                                            "icons", "watchtowerExclusions"]
    private static let itemKeys: Set = ["uuid", "favIndex", "createdAt", "updatedAt", "state", "trashed", "categoryUuid",
                                        "overview", "details", "file"]
    private static let detailKeys: Set = ["loginFields", "notesPlain", "sections", "passwordHistory", "password",
                                          "documentAttributes"]

    private mutating func noteUnknown(in object: Object, known: Set<String>) {
        item.unknown += Self.unknownKeys(of: object, known: known)
    }

    private mutating func attach(_ file: Any, as title: String) {
        guard let name = (file as? Object).flatMap(Self.attachmentName) else { return keep(title, file) }
        if documents.insert(name).inserted { item.attachments.append(name) }
    }

    /// A field of the web form the login was saved from.
    private mutating func loginField(_ raw: Any) {
        guard let field = raw as? Object, let value = field["value"] as? String else {
            if let value = (raw as? Object)?["value"] ?? (raw as? Object == nil ? raw : nil) { keep("Web form field", value) }
            return
        }
        let designation = field["designation"] as? String
        // Only a login or password has a username and password of its own.
        if item.type == nil, designation == "username", item.username.isEmpty {
            item.username = value
        } else if item.type == nil, designation == "password", item.password.isEmpty {
            item.password = value
        } else {
            let name = field["name"] as? String ?? ""
            add(name.isEmpty ? field["id"] as? String ?? designation ?? "" : name, value, secret: true)
        }
    }

    private mutating func sectionField(_ raw: Any, in section: String) {
        guard let field = raw as? Object else {
            keep("Field", raw, in: section)
            return
        }
        var title = field["title"] as? String ?? ""
        if title.isEmpty { title = field["id"] as? String ?? "" }
        guard let value = field["value"] else { return }
        // The value says its own type: an object with that name as its only key.
        guard let typed = value as? Object, typed.count == 1, let (type, content) = typed.first else {
            keep(title, value, in: section)
            return
        }
        if content is NSNull || content as? String == "" { return }
        func put(_ text: String, secret: Bool = false) {
            add(title, text, in: section, secret: secret)
        }
        let number = content as? NSNumber
        switch type {
        case "string", "url", "menu", "gender", "phone", "creditCardType", "reference":
            if let text = content as? String { put(text) } else { keep(title, content, in: section) }
        case "concealed", "creditCardNumber":
            if let text = content as? String { put(text, secret: true) } else { keep(title, content, in: section) }
        case "totp":
            if let text = content as? String {
                item.fields.append(.init(section: section, title: title, value: text, isOneTimeCode: true))
            } else {
                keep(title, content, in: section)
            }
        case "email":
            // An address with more to it than itself stays whole.
            let email = content as? Object
            let isAlone = email?.allSatisfy { $0.key == "email_address" || Self.isEmpty($0.value) } == true
            if let text = content as? String ?? (isAlone ? email?["email_address"] as? String : nil) {
                put(text)
            } else {
                keep(title, content, in: section)
            }
        case "date":
            // Further off than some thousand years is no date.
            if let number, abs(number.doubleValue) < 1e11 {
                put(Date(timeIntervalSince1970: number.doubleValue).formatted(.iso8601.year().month().day()))
            } else {
                keep(title, content, in: section)
            }
        case "monthYear":
            // 202512 is December 2025.
            if let value = number?.intValue, (1...12).contains(value % 100), value >= 100_000, value < 1_000_000 {
                put(String(format: "%04d-%02d", value / 100, value % 100))
            } else if number?.intValue != 0 {
                keep(title, content, in: section)
            }
        case "address":
            address(content, title: title, in: section)
        case "file":
            if let name = (content as? Object).flatMap(Self.attachmentName) {
                item.attachments.append(name)
            } else {
                keep(title, content, in: section)
            }
        default:
            keep(title, value, in: section)
        }
    }

    private mutating func address(_ content: Any, title: String, in section: String) {
        let parts = ["street", "city", "state", "zip", "country"]
        guard let address = content as? Object,
              address.allSatisfy({ parts.contains($0.key) && ($0.value is String || $0.value is NSNull) })
        else {
            keep(title, content, in: section)
            return
        }
        let text = parts.compactMap { address[$0] as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
        add(title, text, in: section, secret: false)
    }

    private mutating func add(_ title: String, _ value: String, in section: String = "", secret: Bool) {
        guard !value.isEmpty else { return }
        item.fields.append(.init(section: section, title: title, value: value, isSecret: secret))
    }

    /// A value that is not as the format describes it, as it stands in the file, in a secret field.
    private mutating func keep(_ title: String, _ value: Any, in section: String = "") {
        if value is NSNull { return }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        let text = value as? String
            ?? (try? JSONSerialization.data(withJSONObject: value, options: options)).map { String(decoding: $0, as: UTF8.self) }
        add(title, text ?? "", in: section, secret: true)
    }

    private mutating func text(_ value: Any?, _ name: String) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        keep(name, value)
        return ""
    }

    private mutating func dictionary(_ value: Any?, _ name: String) -> Object {
        guard let value else { return [:] }
        if let object = value as? Object { return object }
        keep(name, value)
        return [:]
    }

    /// The elements of a list; a value that is none is looked at as one element.
    private func list(_ value: Any?) -> [Any] {
        guard let value, !(value is NSNull) else { return [] }
        return value as? [Any] ?? [value]
    }

    /// The name of an attached file, which is only ever shown and stored as text.
    private static func attachmentName(_ file: Object) -> String? {
        if let name = file["fileName"] as? String, !name.isEmpty { return name }
        guard let path = file["path"] as? String, let last = path.split(separator: "/").last else { return nil }
        // The files folder of the archive puts the document's identifier in front.
        return last.range(of: "___").map { String(last[$0.upperBound...]) } ?? String(last)
    }

    private static let types = [
        "002": "credit card", "003": "secure note", "004": "identity", "006": "document", "100": "software license",
        "101": "bank account", "102": "database", "103": "driver license", "104": "outdoor license",
        "105": "membership", "106": "passport", "107": "reward program", "108": "social security number",
        "109": "wireless router", "110": "server", "111": "email account", "112": "API credential",
        "113": "medical record", "114": "SSH key", "115": "crypto wallet",
    ]
}
