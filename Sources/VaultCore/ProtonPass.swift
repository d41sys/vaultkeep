import Foundation

/// Why a Proton Pass file is refused as a whole.
public enum ProtonPassFileError: Error, Equatable, Sendable {
    case encrypted
    /// The data in it is not JSON, or is cut short.
    case damaged
    case noItems
    case tooLarge
    case tooManyItems
}

/// The reader of the exports of Proton Pass without encryption: a ZIP file with `data.json` and the attached files, or
/// that JSON alone. Proton describes only how to export (https://proton.me/support/pass-export); the names of the values
/// are those of its open-source apps, https://github.com/ProtonMail/WebClients/tree/main/packages/pass. Not yet
/// confirmed with a real export.
extension LoginImport {
    public static let protonPassDataLimit = onePasswordDataLimit
    private static let protonPassFolder = "Proton Pass/"

    /// Whether `data` starts like the encrypted export that is no ZIP file.
    public static func isPGPMessage(_ data: Data) -> Bool { data.starts(with: Data("-----BEGIN PGP MESSAGE-----".utf8)) }

    /// Whether `start`, the first 64 bytes of a ZIP file, is of an export that is not encrypted.
    static func isProtonPassArchive(_ start: Data) -> Bool {
        start.starts(with: [0x50, 0x4B, 0x03, 0x04]) && start.range(of: Data(protonPassFolder.utf8)) != nil
            && start.range(of: Data("data.pgp".utf8)) == nil
    }

    static func isProtonPass(_ root: [String: Any]) -> Bool { root["vaults"] is [String: Any] }

    /// A ZIP file of 1Password, Proton Pass or Dashlane: the names of the files in it tell which.
    public init(archive: Data) throws {
        do {
            try self.init(onePux: archive)
        } catch OnePasswordFileError.notAnExport {
            let data: Data
            do {
                data = try ZipArchive.file(Self.protonPassFolder + "data.json", in: archive, limit: Self.protonPassDataLimit)
            } catch {
                switch error {
                case .damaged: throw ProtonPassFileError.damaged
                case .encrypted: throw ProtonPassFileError.encrypted
                case .tooLarge: throw ProtonPassFileError.tooLarge
                case .missing:
                    if ZipArchive.hasFile(Self.protonPassFolder + "data.pgp", in: archive) { throw ProtonPassFileError.encrypted }
                    try self.init(dashlane: archive)
                    return
                }
            }
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw ProtonPassFileError.damaged
            }
            try self.init(protonPass: root)
        }
    }

    /// A `.json` file of Bitwarden or Proton Pass: what is in it tells which.
    public init(json data: Data) throws {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw BitwardenFileError.damaged }
        guard let root = json as? [String: Any] else { throw BitwardenFileError.notAnExport }
        if Self.isProtonPass(root) { try self.init(protonPass: root) } else { try self.init(bitwarden: root) }
    }

    init(protonPass root: [String: Any]) throws(ProtonPassFileError) {
        let file = try ProtonPass.items(in: root)
        self.init(items: file.items, from: .protonPass, outsideItems: file.outside, check: {})
    }
}

/// A value that is not as expected is kept as it is, in a secret field, rather than dropped; a key that is not known is
/// told by its name.
private struct ProtonPass {
    typealias Object = [String: Any]

    private var item = ImportItem()

    static func items(in root: Object) throws(ProtonPassFileError) -> (items: [ImportItem?], outside: [Omission]) {
        if (root["encrypted"] as? NSNumber)?.boolValue == true { throw .encrypted }
        // The file has the vaults by their identifier, in no order of meaning.
        let vaults = (root["vaults"] as? Object ?? [:]).map { id, value in
            let vault = value as? Object
            return (id: id, name: vault?["name"] as? String ?? "", vault: vault)
        }
        .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        var outside = ImportItem.unknownKeys(of: root, known: ["version", "userId", "encrypted", "vaults"])
            .map { Omission(nil, .outsideItems("File", key: $0)) }
        var items: [ImportItem?] = [], count = 0
        for (number, (_, name, vault)) in vaults.enumerated() {
            let place = name.isEmpty ? "Vault \(number + 1)" : "Vault “\(name)”"
            guard let vault, let list = vault["items"] as? [Any] else {
                outside.append(.init(nil, .outsideItems(place, key: "items")))
                continue
            }
            count += list.count
            guard count <= LoginImport.rowLimit else { throw .tooManyItems }
            outside += ImportItem.unknownKeys(of: vault, known: ["name", "description", "display", "folders", "items"])
                .map { .init(nil, .outsideItems(place, key: $0)) }
            if let description = vault["description"], !ImportItem.isEmpty(description) {
                outside.append(.init(nil, .outsideItems(place, key: nil)))
            }
            let folders = Folders(vault["folders"])
            if folders.hasUnreadable { outside.append(.init(nil, .outsideItems(place, key: "folders"))) }
            var used: Set<String> = []
            for raw in list {
                guard let object = raw as? Object, let data = object["data"] as? Object else {
                    items.append(nil)
                    continue
                }
                var reader = ProtonPass()
                reader.read(object, data)
                if !reader.item.trashed {
                    if vaults.count > 1, !name.isEmpty { reader.item.vault = name }
                    if let id = object["folderId"] as? String {
                        used.insert(id)
                        if let path = folders.path(of: id) { reader.item.tags.append(path) } else { reader.item.unknown.append("folderId") }
                    }
                }
                items.append(reader.item)
            }
            outside += folders.bare(besides: used).map { .init(nil, .folder($0, trashed: false)) }
        }
        guard !items.isEmpty else { throw .noItems }
        return (items, outside)
    }

    /// The folders of a vault, by their identifier.
    private struct Folders {
        private var folders: [String: (name: String, parent: String?)] = [:]
        private(set) var hasUnreadable = false

        init(_ value: Any?) {
            for entry in ImportItem.list(value) {
                guard let folder = entry as? Object, let id = folder["folderId"] as? String, let name = folder["name"] as? String else {
                    hasUnreadable = true
                    continue
                }
                folders[id] = (name, folder["parentFolderId"] as? String)
            }
        }

        /// The folder with those it is in, such as "Work/Servers".
        func path(of id: String) -> String? {
            guard folders[id] != nil else { return nil }
            var names: [String] = [], seen: Set<String> = [], next: String? = id
            while let current = next, seen.insert(current).inserted, let folder = folders[current] {
                if !folder.name.isEmpty { names.append(folder.name) }
                next = folder.parent
            }
            return names.reversed().joined(separator: "/")
        }

        /// The folders without an item and without a folder in them.
        func bare(besides used: Set<String>) -> [String] {
            let parents = Set(folders.values.compactMap(\.parent))
            return folders.keys.filter { !used.contains($0) && !parents.contains($0) }.compactMap(path).filter { !$0.isEmpty }.sorted()
        }
    }

    /// Read, or Proton's own.
    private static let itemKeys: Set = ["itemId", "shareId", "folderId", "data", "state", "aliasEmail", "contentFormatVersion",
                                        "createTime", "modifyTime", "pinned", "shareCount", "files"]

    private mutating func read(_ object: Object, _ data: Object) {
        let metadata = item.dictionary(data["metadata"], "Name and note")
        item.title = item.text(metadata["name"], "Name")
        item.trashed = (object["state"] as? NSNumber)?.intValue == 2
        guard !item.trashed else { return }
        item.noteUnknown(in: object, known: Self.itemKeys)
        item.noteUnknown(in: data, known: ["metadata", "type", "content", "extraFields", "platformSpecific"])
        item.noteUnknown(in: metadata, known: ["name", "note", "itemUuid"])
        item.notes = item.text(metadata["note"], "Notes")
        item.favorite = (object["pinned"] as? NSNumber)?.boolValue == true
        item.created = (object["createTime"] as? NSNumber)?.doubleValue ?? 0
        let contents = item.dictionary(data["content"], "Contents"), type = data["type"] as? String
        if type != "login" { item.type = type == "creditCard" ? "credit card" : "secure note" }
        switch type {
        case "login": readLogin(contents)
        case "note": item.noteUnknown(in: contents, known: [])
        case "creditCard": readCard(contents)
        case "alias":
            item.tags.append("alias")
            item.noteUnknown(in: contents, known: [])
        case "identity": readIdentity(contents)
        case "wifi": readWiFi(contents)
        case "sshKey":
            item.tags.append("SSH key")
            item.add("Private key", item.text(contents["privateKey"], "Private key"), secret: true)
            item.add("Public key", item.text(contents["publicKey"], "Public key"), secret: false)
            item.add("Fingerprint", item.text(contents["fingerprint"], "Fingerprint"), secret: false)
            readSections(contents["sections"])
            item.noteUnknown(in: contents, known: ["privateKey", "publicKey", "fingerprint", "sections"])
        case "custom":
            item.tags.append("custom item")
            readSections(contents["sections"])
            item.noteUnknown(in: contents, known: ["sections"])
        default:
            // A kind that Proton Pass got since: each value it holds is kept as it is.
            item.tags.append("Proton Pass item")
            for (name, value) in contents.sorted(by: { $0.key < $1.key }) where !ImportItem.isEmpty(value) { item.keep(name, value) }
        }
        item.add("Alias address", item.text(object["aliasEmail"], "Alias address"), secret: false)
        readFields(data["extraFields"])
        for file in ImportItem.list(object["files"]) {
            if let name = file as? String { item.attachments.append(name) } else { item.keep("Attached file", file) }
        }
        if let apps = (data["platformSpecific"] as? Object)?["android"] as? Object, !ImportItem.isEmpty(apps["allowedApps"] ?? "") {
            item.omitted.append(.setting("Linked Android apps"))
        }
    }

    private mutating func readLogin(_ login: Object) {
        let email = item.text(login["itemEmail"], "Email"), name = item.text(login["itemUsername"], "Username")
        item.username = name.isEmpty ? email : name
        if !name.isEmpty { item.add("Email", email, secret: false) }
        item.password = item.text(login["password"], "Password")
        let code = item.text(login["totpUri"], "One-time code")
        if !code.isEmpty { item.fields.append(.init(title: "One-time code", value: code, isOneTimeCode: true)) }

        // The newer list says how each website is matched, and the older one has again those of the usual way.
        var hasMatching = false, listed: Set<String> = []
        for entry in ImportItem.list(login["autofillUrls"]) {
            guard let website = entry as? Object, let address = website["url"] as? String else {
                item.keep("Website", entry)
                continue
            }
            listed.insert(address)
            switch (website["mode"] as? NSNumber)?.intValue {
            case nil, 0: item.urls.append(address)
            // Neither is a website to fill on: VaultKeep would.
            case 2: item.add("Website, never filled", address, secret: false)
            case 4, 5: item.add("Website pattern", address, secret: false)
            default:
                item.urls.append(address)
                hasMatching = true
            }
        }
        for entry in ImportItem.list(login["urls"]) {
            guard let address = entry as? String else {
                item.keep("Website", entry)
                continue
            }
            if !listed.contains(address) { item.urls.append(address) }
        }
        item.urls.removeAll(where: \.isEmpty)
        if hasMatching { item.omitted.append(.setting("Website matching")) }
        if !ImportItem.isEmpty(login["passkeys"] ?? "") { item.omitted.append(.passkey) }
        item.noteUnknown(in: login, known: ["itemEmail", "itemUsername", "password", "urls", "autofillUrls", "totpUri", "passkeys"])
    }

    private mutating func readCard(_ card: Object) {
        func add(_ id: String, _ title: String, _ value: String, secret: Bool = false) {
            guard !value.isEmpty else { return }
            item.fields.append(.init(id: id, title: title, value: value, isSecret: secret))
        }
        add("cardholder", "Cardholder name", item.text(card["cardholderName"], "Cardholder name"))
        add("ccnum", "Card number", item.text(card["number"], "Card number"), secret: true)
        add("expiry", "Expiry date", item.text(card["expirationDate"], "Expiry date"))
        add("cvv", "Security code", item.text(card["verificationNumber"], "Security code"), secret: true)
        add("pin", "PIN", item.text(card["pin"], "PIN"), secret: true)
        switch (card["cardType"] as? NSNumber)?.intValue {
        case 2: add("", "Brand", "Visa")
        case 3: add("", "Brand", "Mastercard")
        case 4: add("", "Brand", "American Express")
        default: break
        }
        item.noteUnknown(in: card, known: ["cardholderName", "cardType", "number", "expirationDate", "verificationNumber", "pin"])
    }

    private mutating func readWiFi(_ network: Object) {
        item.tags.append("Wi-Fi")
        item.add("Network", item.text(network["ssid"], "Network"), secret: false)
        item.add("Wi-Fi password", item.text(network["password"], "Wi-Fi password"), secret: true)
        let security = (network["security"] as? NSNumber)?.intValue ?? 0
        if let name = [1: "WPA", 2: "WPA2", 3: "WPA3", 4: "WEP"][security] {
            item.add("Security", name, secret: false)
        } else if security != 0 {
            item.add("Security", String(security), secret: false)
        }
        readSections(network["sections"])
        item.noteUnknown(in: network, known: ["ssid", "password", "security", "sections"])
    }

    private enum IdentityValue {
        case text(String, String), secret(String, String)
        /// A list of the user's own fields.
        case fields(String)

        var key: String {
            switch self {
            case .text(let key, _), .secret(let key, _), .fields(let key): key
            }
        }
    }

    private static let identity: [IdentityValue] = [
        .text("fullName", "Full name"), .text("firstName", "First name"), .text("middleName", "Middle name"),
        .text("lastName", "Last name"), .text("email", "Email"), .text("phoneNumber", "Phone"),
        .text("secondPhoneNumber", "Second phone"), .text("birthdate", "Birthdate"), .text("gender", "Gender"),
        .fields("extraPersonalDetails"),
        .text("organization", "Organization"), .text("streetAddress", "Street address"), .text("floor", "Floor"),
        .text("zipOrPostalCode", "Postal code"), .text("city", "City"), .text("county", "County"),
        .text("stateOrProvince", "State"), .text("countryOrRegion", "Country"), .fields("extraAddressDetails"),
        .secret("socialSecurityNumber", "Social security number"), .secret("passportNumber", "Passport number"),
        .secret("licenseNumber", "License number"), .text("website", "Website"), .text("xHandle", "X"),
        .text("linkedin", "LinkedIn"), .text("reddit", "Reddit"), .text("facebook", "Facebook"), .text("yahoo", "Yahoo"),
        .text("instagram", "Instagram"), .fields("extraContactDetails"),
        .text("company", "Company"), .text("jobTitle", "Job title"), .text("personalWebsite", "Personal website"),
        .text("workPhoneNumber", "Work phone"), .text("workEmail", "Work email"), .fields("extraWorkDetails"),
    ]

    private mutating func readIdentity(_ identity: Object) {
        item.tags.append("identity")
        for value in Self.identity {
            switch value {
            case .text(let key, let title): item.add(title, item.text(identity[key], title), secret: false)
            case .secret(let key, let title): item.add(title, item.text(identity[key], title), secret: true)
            case .fields(let key): readFields(identity[key])
            }
        }
        readSections(identity["extraSections"])
        item.noteUnknown(in: identity, known: Set(Self.identity.map(\.key) + ["extraSections"]))
    }

    private mutating func readSections(_ value: Any?) {
        for entry in ImportItem.list(value) {
            guard let section = entry as? Object else {
                item.keep("Section", entry)
                continue
            }
            readFields(section["sectionFields"], in: section["sectionName"] as? String ?? "")
            item.noteUnknown(in: section, known: ["sectionName", "sectionFields"])
        }
    }

    private mutating func readFields(_ value: Any?, in section: String = "") {
        for entry in ImportItem.list(value) {
            guard let field = entry as? Object else {
                item.keep("Field", entry, in: section)
                continue
            }
            let name = item.text(field["fieldName"], "Field name"), data = field["data"] as? Object
            item.noteUnknown(in: field, known: ["fieldName", "type", "data"])
            let type = field["type"] as? String
            if type == "totp", let code = data?["totpUri"] as? String {
                if !code.isEmpty { item.fields.append(.init(section: section, title: name, value: code, isOneTimeCode: true)) }
            } else if type == "timestamp", let time = data?["timestamp"], let text = Self.day(time) {
                item.add(name, text, in: section, secret: false)
            } else if type == "text" || type == "hidden", let text = data?["content"] as? String {
                item.add(name, text, in: section, secret: type == "hidden")
            } else if let data = field["data"], !ImportItem.isEmpty(data) {
                item.keep(name, data, in: section)
            }
        }
    }

    /// A date as a day, such as "2026-03-14". Nil for what is none, or has a time of the day.
    private static func day(_ value: Any) -> String? {
        guard let text = value as? String, let match = text.wholeMatch(of: /(\d{4}-\d{2}-\d{2})(T00:00:00(\.0+)?Z)?/) else { return nil }
        return String(match.1)
    }
}
