import Foundation

extension LoginImport {
    /// Every value of an entry goes into its login or is listed. Left without a word are only: icons, colors, what
    /// plugins keep for themselves, and what an earlier version of an entry had besides its password.
    init(keePass contents: KeePassContents, _ cancellation: CancellationFlag) throws {
        let groups = try KeePassGroups(contents)
        let references = KeePassReferences(contents.entries.map(\.current), cancellation)
        var outside: [Omission] = []
        if !contents.description.isEmpty { outside.append(.init(nil, .outsideItems("The database", key: nil))) }
        for (index, group) in contents.groups.enumerated() where !groups.isTrashed[index] {
            let path = groups.paths[index]
            if !group.notes.isEmpty { outside.append(.init(nil, .outsideItems("Group “\(path.isEmpty ? group.name : path)”", key: nil))) }
            if !groups.hasEntries[index], !path.isEmpty { outside.append(.init(nil, .folder(path, trashed: false))) }
        }
        var items: [ImportItem?] = []
        for (index, entry) in contents.entries.enumerated() {
            try cancellation.check()
            if groups.isTrashed[entry.group] {
                // Only counted, and its title helps to find it.
                items.append(ImportItem(title: entry.current["Title"], trashed: true))
            } else {
                items.append(Self.item(entry, at: index, path: groups.paths[entry.group], tags: groups.tags[entry.group], references))
            }
        }
        self.init(items: items, from: .keePass, outsideItems: outside)
    }

    private static func item(_ entry: KeePassContents.Entry, at index: Int, path: String, tags: [String],
                             _ references: KeePassReferences) -> ImportItem {
        let current = entry.current
        var item = ImportItem()
        func resolved(_ field: KeePassContents.Field, allowsPasswords: Bool) -> KeePassReferences.Text {
            let text = references.resolve(field.value, in: index, allowsPasswords: allowsPasswords)
            if text.isBroken, !field.key.isEmpty { item.omitted.append(.reference(field.key)) }
            return text
        }
        var others: [ImportItem.Field] = []
        for field in current.fields where !field.value.isEmpty {
            switch field.key {
            case "Title": item.title = resolved(field, allowsPasswords: false).value
            case "UserName": item.username = resolved(field, allowsPasswords: false).value
            case "Password": item.password = resolved(field, allowsPasswords: true).value
            case "Notes": item.notes = resolved(field, allowsPasswords: false).value
            case "URL": item.urls.insert(resolved(field, allowsPasswords: false).value, at: 0)
            case let key where key.hasPrefix("KP2A_URL"): item.urls.append(resolved(field, allowsPasswords: false).value)
            default:
                let text = resolved(field, allowsPasswords: true)
                others.append(.init(title: field.key, value: text.value, isSecret: field.isProtected || text.holdsPassword))
            }
        }
        item.fields = KeePassCode.fields(from: others)
        if current.expires, current.expiry != 0, abs(current.expiry) < 1e11 {
            let time = Date(timeIntervalSince1970: current.expiry)
                .formatted(.iso8601.year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false))
            item.fields.append(.init(title: "Expires", value: "\(time) UTC"))
        }
        item.attachments = current.files
        if current.hasPasskey { item.omitted.append(.passkey) }
        if current.hasAutoType { item.omitted.append(.setting("Auto-Type")) }
        if !current.urlOverride.isEmpty { item.omitted.append(.setting("URL override")) }
        addOldPasswords(of: entry, to: &item)
        // A group alone makes no login of an entry that is empty.
        let isEmpty = [item.title, item.username, item.password, item.notes].allSatisfy(\.isEmpty)
            && item.urls.isEmpty && item.fields.isEmpty && item.attachments.isEmpty && item.history.isEmpty
        if !isEmpty { item.tags = tags + KeePassGroups.tags(current.tags) + (path.isEmpty ? [] : [path]) }
        return item
    }

    /// The passwords of the earlier versions, each until the version in which it was another.
    private static func addOldPasswords(of entry: KeePassContents.Entry, to item: inout ImportItem) {
        var versions = entry.earlier
        if versions.allSatisfy({ $0.modified != 0 }) {
            versions = versions.enumerated().sorted { ($0.element.modified, $0.offset) < ($1.element.modified, $1.offset) }.map(\.element)
        }
        guard let first = versions.first else { return }
        item.created = first.modified
        versions.append(entry.current)
        var isBroken = false
        for (version, next) in zip(versions, versions.dropFirst()) {
            let password = version["Password"]
            guard !password.hasSameBytes(as: next["Password"]) else { continue }
            // What it stood for then, nobody can say.
            guard !KeePassReferences.isIn(password) else {
                isBroken = isBroken || !password.hasSameBytes(as: entry.current["Password"])
                continue
            }
            item.history.append(.init(password: password, time: next.modified))
        }
        if isBroken { item.omitted.append(.oldReference) }
    }
}

/// The groups by their place in the file: where each stands, and what its entries get from it.
private struct KeePassGroups {
    /// All group names together, as each entry gets a whole path. Paths can be far longer than the file.
    static let maxPathBytes = 64 << 20

    /// The names from the outermost group on, which is not named itself.
    private(set) var paths: [String] = []
    /// What a group has, and the groups it is in.
    private(set) var tags: [[String]] = []
    private(set) var isTrashed: [Bool] = []
    /// Whether an entry is in it or in a group inside it.
    private(set) var hasEntries: [Bool]

    init(_ contents: KeePassContents) throws {
        var bytes = 0
        for group in contents.groups {
            let isBin = !contents.recycleBin.isEmpty && group.id == contents.recycleBin
            guard let parent = group.parent else {
                paths.append("")
                tags.append(Self.tags(group.tags))
                isTrashed.append(isBin)
                continue
            }
            let name = group.name.isEmpty ? "Group" : group.name
            let path = paths[parent].isEmpty ? name : "\(paths[parent])/\(name)"
            let own = Self.tags(group.tags)
            bytes += path.utf8.count + own.reduce(tags[parent].count * 16) { $0 + $1.utf8.count }
            guard bytes <= Self.maxPathBytes else { throw KeePassFileError.tooLarge }
            paths.append(path)
            tags.append(own.isEmpty ? tags[parent] : tags[parent] + own)
            isTrashed.append(isTrashed[parent] || isBin)
        }
        hasEntries = Array(repeating: false, count: contents.groups.count)
        for entry in contents.entries {
            var next: Int? = entry.group
            while let group = next, !hasEntries[group] {
                hasEntries[group] = true
                next = contents.groups[group].parent
            }
        }
    }

    static func tags(_ text: String) -> [String] {
        text.split { $0 == ";" || $0 == "," }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// Puts in what `{REF:…}` stands for: a field of another entry, which is found by its ID or by a text in it.
private final class KeePassReferences {
    struct Text {
        var value: String
        /// A reference in it leads to no entry, to several, or back to itself. It then stands there as it is.
        var isBroken = false
        /// It holds the password of another entry.
        var holdsPassword = false
    }

    /// References in what references stand for are followed this far, as far as KeePass does.
    private static let maxDepth = 12
    /// A search looks at every entry; people write few, and a file can hold millions.
    private static let maxSearches = 1000
    /// Entries can stand for each other's texts again and again until they fill the memory.
    private static let maxBytes = 64 << 20

    private struct Target: Hashable { let entry: Int, field: UInt8 }

    private let entries: [KeePassContents.Version]
    private let cancellation: CancellationFlag
    private lazy var places = Dictionary(grouping: entries.indices) { Self.id(entries[$0].id) }
    private var found: [Target: Text] = [:]
    private var open: Set<Target> = []
    private var searches: [String: Int?] = [:]
    /// The texts of each field in lowercase, made for the first search in it.
    private var texts: [UInt8: [String]] = [:]
    private var bytesLeft = maxBytes

    init(_ entries: [KeePassContents.Version], _ cancellation: CancellationFlag) {
        (self.entries, self.cancellation) = (entries, cancellation)
    }

    static func isIn(_ text: String) -> Bool { text.range(of: "{REF:", options: [.caseInsensitive, .literal]) != nil }

    /// With `allowsPasswords` false a reference to a password stays as it is: the field is shown to anyone who looks.
    func resolve(_ text: String, in entry: Int, allowsPasswords: Bool) -> Text {
        guard Self.isIn(text) else { return Text(value: text) }
        let bytes = Array(text.utf8), mark = Array("{REF:".utf8)
        var result = Text(value: ""), out: [UInt8] = [], index = 0
        while index < bytes.count {
            let isReference = bytes[index] == mark[0] && bytes.count - index > mark.count
                && zip(bytes[index...], mark).allSatisfy { $0 == $1 || $0 == $1 | 0x20 }
            guard isReference else {
                out.append(bytes[index])
                index += 1
                continue
            }
            guard let end = bytes[index...].firstIndex(of: UInt8(ascii: "}")) else {
                result.isBroken = true
                out += bytes[index...]
                break
            }
            if let value = value(of: bytes[index + mark.count..<end], allowsPasswords: allowsPasswords),
               value.value.utf8.count <= bytesLeft {
                bytesLeft -= value.value.utf8.count
                out += value.value.utf8
                result.holdsPassword = result.holdsPassword || value.holdsPassword
            } else {
                result.isBroken = true
                out += bytes[index...end]
            }
            index = end + 1
        }
        result.value = String(decoding: out, as: UTF8.self)
        return result
    }

    /// What a reference such as "P@I:46C9B1FFBD4ABC4BBB260C6190BAD20C" stands for. Nil if that is not one value.
    private func value(of reference: ArraySlice<UInt8>, allowsPasswords: Bool) -> Text? {
        let start = reference.startIndex
        guard reference.count > 4, reference[start + 1] == UInt8(ascii: "@"), reference[start + 3] == UInt8(ascii: ":") else { return nil }
        // Letters in uppercase.
        let wanted = reference[start] & 0xDF, searched = reference[start + 2] & 0xDF
        guard allowsPasswords || wanted != UInt8(ascii: "P"),
              let entry = entry(where: searched, is: String(decoding: reference[(start + 4)...], as: UTF8.self))
        else { return nil }
        if wanted == UInt8(ascii: "I") { return Text(value: Self.id(entries[entry].id)) }
        guard let key = Self.key(wanted), open.count < Self.maxDepth else { return nil }
        let target = Target(entry: entry, field: wanted)
        if let text = found[target] { return text.isBroken ? nil : text }
        guard open.insert(target).inserted else { return nil }
        defer { open.remove(target) }
        var text = resolve(entries[entry][key], in: entry, allowsPasswords: wanted == UInt8(ascii: "P"))
        text.holdsPassword = text.holdsPassword || wanted == UInt8(ascii: "P")
        found[target] = text
        return text.isBroken ? nil : text
    }

    private static func key(_ letter: UInt8) -> String? {
        switch letter {
        case UInt8(ascii: "T"): "Title"
        case UInt8(ascii: "U"): "UserName"
        case UInt8(ascii: "P"): "Password"
        case UInt8(ascii: "A"): "URL"
        case UInt8(ascii: "N"): "Notes"
        default: nil
        }
    }

    /// The only entry with this text in the field; nil if there is none or another.
    private func entry(where field: UInt8, is text: String) -> Int? {
        if field == UInt8(ascii: "I") {
            let places = places[text.filter { $0 != "-" }.uppercased()] ?? []
            return places.count == 1 ? places[0] : nil
        }
        let text = text.lowercased(), search = "\(field) \(text)"
        if let known = searches[search] { return known }
        // KeePass reads quotes and a leading minus in ways of its own. Better no password than another one.
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, !text.contains("\""), !words.contains(where: { $0.hasPrefix("-") }),
              searches.count < Self.maxSearches, !cancellation.isCancelled, let texts = texts(of: field)
        else { return nil }
        var match: Int?
        for (index, candidate) in texts.enumerated() where words.allSatisfy({ candidate.contains($0) }) {
            if match != nil {
                match = nil
                break
            }
            match = index
        }
        searches[search] = .some(match)
        return match
    }

    private func texts(of field: UInt8) -> [String]? {
        if let known = texts[field] { return known }
        let made: [String]
        if field == UInt8(ascii: "O") {
            let standard: Set = ["Title", "UserName", "Password", "URL", "Notes"]
            made = entries.map { entry in
                entry.fields.filter { !standard.contains($0.key) }.map { $0.value.lowercased() }.joined(separator: "\n")
            }
        } else {
            guard let key = Self.key(field) else { return nil }
            made = entries.map { $0[key].lowercased() }
        }
        texts[field] = made
        return made
    }

    /// The ID as references write it, in hexadecimal digits.
    private static func id(_ base64: String) -> String {
        (Data(base64Encoded: base64) ?? Data()).map { String(format: "%02X", $0) }.joined()
    }
}

/// The fields in which KeePass programs keep what a one-time code is made from.
private enum KeePassCode {
    /// `fields` with each code that can be computed put into one field. Fields of one that cannot stay, as secrets.
    static func fields(from fields: [ImportItem.Field]) -> [ImportItem.Field] {
        var codes: [String] = [], read: Set<String> = [], unusable: Set<String> = []
        let values = Dictionary(fields.map { ($0.title, $0.value) }, uniquingKeysWith: { first, _ in first })
        func take(_ names: [String], _ code: String?) {
            guard let code, TOTP(code) != nil else { return unusable.formUnion(names) }
            read.formUnion(names)
            if !codes.contains(where: { $0.isSameCode(as: code) }) { codes.append(code) }
        }
        if let otp = values["otp"] {
            take(["otp"], otp.lowercased().hasPrefix("key=") || otp.contains("&key=") ? keeOtp(otp) : otp)
        }
        // KeePass itself.
        let secrets = ["TimeOtp-Secret", "TimeOtp-Secret-Hex", "TimeOtp-Secret-Base32", "TimeOtp-Secret-Base64"].filter { values[$0] != nil }
        if let name = secrets.first {
            let secret = values[name] ?? "", key: Data? = switch name {
            case "TimeOtp-Secret": Data(secret.utf8)
            case "TimeOtp-Secret-Hex": hex(secret)
            case "TimeOtp-Secret-Base32": Base32.decode(secret)
            default: Data(base64Encoded: secret)
            }
            take(secrets + ["TimeOtp-Length", "TimeOtp-Period", "TimeOtp-Algorithm"], secrets.count > 1 ? nil : link(
                key, algorithm: values["TimeOtp-Algorithm"], digits: values["TimeOtp-Length"], period: values["TimeOtp-Period"]))
        }
        // A plugin, and older versions of KeePassXC: "30;6", or "30;S" for Steam.
        if let seed = values["TOTP Seed"] {
            let settings = (values["TOTP Settings"] ?? "30;6").split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            let key = Base32.decode(seed)
            take(["TOTP Seed", "TOTP Settings"], settings.count < 2 ? nil
                : settings[1] == "S" ? key.flatMap { settings[0] == "30" ? "steam://\(Base32.encode($0))" : nil }
                : link(key, algorithm: nil, digits: settings[1], period: settings[0]))
        }
        // Codes by a counter are not made here.
        let counted = values.keys.filter { $0.hasPrefix("HmacOtp-") }
        if counted.contains(where: { $0.hasPrefix("HmacOtp-Secret") }) { unusable.formUnion(counted) }

        let kept = fields.filter { !read.contains($0.title) }.map { field in
            var field = field
            if unusable.contains(field.title) { (field.isSecret, field.isUnusableCode) = (true, true) }
            return field
        }
        return codes.map { .init(title: "One-time code", value: $0, isOneTimeCode: true) } + kept
    }

    /// What the KeeOtp plugin writes: "key=…&step=30&size=6".
    private static func keeOtp(_ text: String) -> String? {
        let parts = Dictionary((URLComponents(string: "?\(text)")?.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
                               uniquingKeysWith: { first, _ in first })
        guard (parts["type"] ?? "totp").lowercased() == "totp" else { return nil }
        return link(parts["key"].flatMap(Base32.decode), algorithm: parts["otphashmode"], digits: parts["size"], period: parts["step"])
    }

    /// The secret alone if the rest is as usual, or a link that says it. Nil without a secret.
    private static func link(_ key: Data?, algorithm: String?, digits: String?, period: String?) -> String? {
        guard let key, !key.isEmpty else { return nil }
        let secret = Base32.encode(key)
        let algorithm = (algorithm ?? "SHA1").uppercased().replacingOccurrences(of: "HMAC-", with: "").replacingOccurrences(of: "-", with: "")
        guard let digits = Int(digits ?? "6"), let period = Int(period ?? "30") else { return nil }
        if algorithm == "SHA1", digits == 6, period == 30 { return secret }
        var link = URLComponents()
        (link.scheme, link.host, link.path) = ("otpauth", "totp", "/")
        link.queryItems = [.init(name: "secret", value: secret), .init(name: "algorithm", value: algorithm),
                           .init(name: "digits", value: String(digits)), .init(name: "period", value: String(period))]
        return link.string
    }

    private static func hex(_ text: String) -> Data? {
        let digits = text.filter { !$0.isWhitespace }.compactMap(\.hexDigitValue)
        guard digits.count == text.count(where: { !$0.isWhitespace }), digits.count % 2 == 0 else { return nil }
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }
}
