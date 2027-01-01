import Foundation

/// Why a Bitwarden file is refused as a whole.
public enum BitwardenFileError: Error, Equatable, Sendable {
    case encrypted
    /// Not JSON, or cut short.
    case damaged
    /// JSON without the items of a Bitwarden export.
    case notAnExport
    case tooLarge
    case tooManyItems
}

/// The reader of the unencrypted `.json` export of Bitwarden, as its help pages describe it:
///
/// - https://bitwarden.com/help/condition-bitwarden-import/ and the sample of
///   https://bitwarden.com/help/export-your-data/: folders, collections, items and their keys.
/// - https://bitwarden.com/help/cli/#enums: the numbers of the kinds of items, fields and website matching.
/// - https://bitwarden.com/help/custom-fields/: linked fields.
///
/// Guesses, which no page shows: `archivedDate` marks an archived item, as `deletedDate` marks a deleted one; `type` 3
/// is a linked field; `fido2Credentials` are the passkeys of a login; and the keys of an SSH key.
extension LoginImport {
    public static let bitwardenDataLimit = onePasswordDataLimit

    /// Whether `data` starts like a JSON object, which no CSV file does.
    public static func startsAsJSON(_ data: Data) -> Bool {
        let text = data.prefix(1000).drop { isJSONSpace($0) || [0xEF, 0xBB, 0xBF].contains($0) }
        guard text.first == UInt8(ascii: "{") else { return false }
        return text.dropFirst().first { !isJSONSpace($0) } == UInt8(ascii: "\"")
    }

    private static func isJSONSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }

    public init(bitwarden data: Data) throws(BitwardenFileError) {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw .damaged }
        guard let root = json as? [String: Any] else { throw .notAnExport }
        try self.init(bitwarden: root)
    }

    init(bitwarden root: [String: Any]) throws(BitwardenFileError) {
        let file = try Bitwarden.items(in: root)
        self.init(items: file.items, from: .bitwarden, outsideItems: file.outside, check: {})
    }
}

/// Reads the JSON. A value that is not as described is kept as it is, in a secret field, rather than dropped; a key
/// beyond what is described is told by its name.
private struct Bitwarden {
    typealias Object = [String: Any]

    private var item = ImportItem()

    static func items(in root: Object) throws(BitwardenFileError) -> (items: [ImportItem?], outside: [Omission]) {
        if (root["encrypted"] as? NSNumber)?.boolValue == true { throw .encrypted }
        guard let list = root["items"] as? [Any], !list.isEmpty else { throw .notAnExport }
        guard list.count <= LoginImport.rowLimit else { throw .tooManyItems }
        var outside = ImportItem.unknownKeys(of: root, known: ["encrypted", "folders", "collections", "items"])
            .map { Omission(nil, .outsideItems("File", key: $0)) }

        // The folders of a person's vault, and the collections of a shared one.
        var names: [String: String] = [:], order: [String] = []
        for key in ["folders", "collections"] {
            for entry in ImportItem.list(root[key]) {
                guard let folder = entry as? Object, let id = folder["id"] as? String, let name = folder["name"] as? String else {
                    outside.append(.init(nil, .outsideItems("File", key: key)))
                    continue
                }
                if names.updateValue(name, forKey: id) == nil { order.append(id) }
                outside += ImportItem.unknownKeys(of: folder, known: ["id", "name", "organizationId", "externalId"])
                    .map { .init(nil, .outsideItems("Folder “\(name)”", key: $0)) }
            }
        }

        var used: Set<String> = []
        let items = list.map { raw -> ImportItem? in
            guard let object = raw as? Object else { return nil }
            var reader = Bitwarden()
            reader.read(object)
            guard !reader.item.trashed else { return reader.item }
            for key in ["folderId", "collectionIds"] {
                for id in ImportItem.list(object[key]) {
                    guard let id = id as? String, let name = names[id] else {
                        reader.item.unknown.append(key)
                        continue
                    }
                    used.insert(id)
                    reader.item.tags.append(name)
                }
            }
            return reader.item
        }
        for id in order where !used.contains(id) {
            if let name = names[id], !name.isEmpty { outside.append(.init(nil, .folder(name, trashed: false))) }
        }
        return (items, outside)
    }

    /// Read, or Bitwarden's own: identifiers, when the item was changed, and the `key` it was encrypted with there.
    private static let itemKeys: Set = ["id", "organizationId", "folderId", "collectionIds", "type", "reprompt", "name",
                                        "notes", "favorite", "fields", "passwordHistory", "creationDate", "revisionDate",
                                        "deletedDate", "archivedDate", "key"]

    private mutating func read(_ object: Object) {
        item.title = item.text(object["name"], "Name")
        item.trashed = !ImportItem.isEmpty(object["deletedDate"] ?? "")
        guard !item.trashed else { return }
        item.archived = !ImportItem.isEmpty(object["archivedDate"] ?? "")
        item.favorite = (object["favorite"] as? NSNumber)?.boolValue == true
        item.created = Self.time(object["creationDate"])
        item.notes = item.text(object["notes"], "Notes")
        var known = Self.itemKeys
        /// What the item holds under the key of its kind.
        func contents(_ key: String, _ name: String) -> Object {
            known.insert(key)
            return item.dictionary(object[key], name)
        }
        switch (object["type"] as? NSNumber)?.intValue {
        case 1:
            readLogin(contents("login", "Login"))
        case 2:
            item.type = "secure note"
            item.noteUnknown(in: contents("secureNote", "Secure note"), known: ["type"])
        case 3:
            item.type = "credit card"
            readCard(contents("card", "Card"))
        case 4:
            readValues(contents("identity", "Identity"), Self.identityValues, tag: "identity")
        case 5:
            readValues(contents("sshKey", "SSH key"), Self.sshKeyValues, tag: "SSH key")
        default:
            // A kind that Bitwarden got since: each value it holds is kept as it is.
            item.type = "secure note"
            item.tags.append("Bitwarden item")
            for key in ImportItem.unknownKeys(of: object, known: known) {
                known.insert(key)
                if let contents = object[key] as? Object {
                    for (name, value) in contents.sorted(by: { $0.key < $1.key }) { item.keep(name, value) }
                } else {
                    item.keep(key, object[key] ?? "")
                }
            }
        }
        item.noteUnknown(in: object, known: known)
        for field in ImportItem.list(object["fields"]) { readField(field) }
        for old in ImportItem.list(object["passwordHistory"]) {
            if let old = old as? Object, let password = old["password"] as? String {
                item.history.append(.init(password: password, time: Self.time(old["lastUsedDate"])))
            } else {
                item.keep("Old password", old)
            }
        }
        if (object["reprompt"] as? NSNumber)?.intValue ?? 0 != 0 { item.omitted.append(.setting("Master password re-prompt")) }
    }

    private mutating func readLogin(_ login: Object) {
        item.username = item.text(login["username"], "Username")
        item.password = item.text(login["password"], "Password")
        let code = item.text(login["totp"], "One-time code")
        if !code.isEmpty { item.fields.append(.init(title: "One-time code", value: code, isOneTimeCode: true)) }
        var hasMatching = false
        for entry in ImportItem.list(login["uris"]) {
            guard let website = entry as? Object, let address = website["uri"] as? String else {
                item.keep("Website", (entry as? Object)?["uri"] ?? entry)
                continue
            }
            switch (website["match"] as? NSNumber)?.intValue {
            case nil, 0: item.urls.append(address)
            // Neither is a website to fill on: VaultKeep would.
            case 4: item.add("Website pattern", address, secret: false)
            case 5: item.add("Website, never filled", address, secret: false)
            default:
                item.urls.append(address)
                hasMatching = true
            }
        }
        item.urls.removeAll(where: \.isEmpty)
        if hasMatching { item.omitted.append(.setting("Website matching")) }
        if !ImportItem.isEmpty(login["fido2Credentials"] ?? "") { item.omitted.append(.passkey) }
        if (login["autofillOnPageLoad"] as? NSNumber) != nil { item.omitted.append(.setting("Autofill on page load")) }
        if (login["httpAuthenticationEnabled"] as? NSNumber)?.boolValue == true {
            item.omitted.append(.setting("HTTP authentication"))
        }
        item.noteUnknown(in: login, known: ["uris", "username", "password", "totp", "fido2Credentials",
                                            "passwordRevisionDate", "autofillOnPageLoad", "httpAuthenticationEnabled"])
    }

    private mutating func readCard(_ card: Object) {
        func add(_ id: String, _ title: String, _ value: String, secret: Bool = false) {
            guard !value.isEmpty else { return }
            item.fields.append(.init(id: id, title: title, value: value, isSecret: secret))
        }
        add("cardholder", "Cardholder name", item.text(card["cardholderName"], "Cardholder name"))
        add("ccnum", "Card number", item.text(card["number"], "Card number"), secret: true)
        let month = item.text(card["expMonth"], "Expiry month"), year = item.text(card["expYear"], "Expiry year")
        if let date = CardDetails.expiry("\(month)/\(year)") {
            add("expiry", "Expiry date", date)
        } else {
            add("", "Expiry month", month)
            add("", "Expiry year", year)
        }
        add("cvv", "Security code", item.text(card["code"], "Security code"), secret: true)
        add("", "Brand", item.text(card["brand"], "Brand"))
        item.noteUnknown(in: card, known: ["cardholderName", "number", "expMonth", "expYear", "code", "brand"])
    }

    private typealias Value = (key: String, title: String, isSecret: Bool)

    private static let identityValues: [Value] = [
        ("title", "Title", false), ("firstName", "First name", false), ("middleName", "Middle name", false),
        ("lastName", "Last name", false), ("username", "Username", false), ("company", "Company", false),
        ("email", "Email", false), ("phone", "Phone", false), ("address1", "Address 1", false),
        ("address2", "Address 2", false), ("address3", "Address 3", false), ("city", "City", false),
        ("state", "State", false), ("postalCode", "Postal code", false), ("country", "Country", false),
        ("ssn", "Social security number", true), ("passportNumber", "Passport number", true),
        ("licenseNumber", "License number", true),
    ]
    private static let sshKeyValues: [Value] = [
        ("privateKey", "Private key", true), ("publicKey", "Public key", false), ("keyFingerprint", "Fingerprint", false),
    ]

    /// A kind VaultKeep has none of, as a secure note with a field for each of its values.
    private mutating func readValues(_ contents: Object, _ values: [Value], tag: String) {
        item.type = "secure note"
        item.tags.append(tag)
        for (key, title, isSecret) in values { item.add(title, item.text(contents[key], title), secret: isSecret) }
        item.noteUnknown(in: contents, known: Set(values.map(\.key)))
    }

    private mutating func readField(_ raw: Any) {
        guard let field = raw as? Object else { return item.keep("Field", raw) }
        let name = item.text(field["name"], "Field name"), type = (field["type"] as? NSNumber)?.intValue
        item.noteUnknown(in: field, known: ["name", "value", "type", "linkedId"])
        // It stands for the username or password of its item, and has no value of its own.
        if type == 3 { return item.omitted.append(.setting("Linked field “\(name)”")) }
        if let value = field["value"] as? String {
            item.add(name, value, secret: type != 0 && type != 2)
        } else if let value = field["value"] {
            item.keep(name, value)
        }
    }

    /// Seconds since 1970; zero if `value` is no time. Some are written with seven digits after the point.
    private static func time(_ value: Any?) -> Double {
        guard let text = value as? String, let match = text.wholeMatch(of: /([^.]+)(\.\d+)?(Z|[+-]\d\d:\d\d)/),
              let date = try? Date("\(match.1)\(match.3)", strategy: .iso8601)
        else { return 0 }
        return date.timeIntervalSince1970 + (match.2.flatMap { Double("0\($0)") } ?? 0)
    }
}
