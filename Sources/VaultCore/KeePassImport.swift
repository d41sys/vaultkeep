import Foundation

extension LoginImport {
    /// What the entries of a file can have that is listed as not imported, and the websites, which can come to be: far
    /// over what people have, and still a list that can be shown.
    static let maxKeePassParts = 200_000
    /// The lines of all notes. The comparison with the vault looks each up.
    static let maxKeePassNoteLines = 2_000_000

    /// An entry that VaultKeep wrote gets back its kind, and its place in the archive unless it was moved since.
    ///
    /// Every value of an entry goes into its login or is listed. Left without a word are only: icons, colors, what
    /// plugins keep for themselves, and what an earlier version of an entry had besides its password.
    init(keePass contents: KeePassContents, _ cancellation: CancellationFlag) throws {
        let groups = try KeePassGroups(contents, cancellation)
        let references = KeePassReferences(contents.entries.map(\.current), cancellation)
        var outside: [Omission] = []
        if !contents.description.isEmpty { outside.append(.init(nil, .outsideItems("The database", key: nil))) }
        for (index, group) in contents.groups.enumerated() where !groups.isTrashed[index] {
            let path = groups.paths[index]
            if !group.notes.isEmpty {
                // The outermost group has no path, and its name can be long.
                let name = path.isEmpty ? String(group.name.prefix(100)) : path
                outside.append(.init(nil, .outsideItems("Group “\(name)”", key: nil)))
            }
            if !groups.hasEntries[index], !path.isEmpty { outside.append(.init(nil, .folder(path, trashed: false))) }
        }
        var items: [ImportItem?] = [], parts = outside.count, lines = 0
        func breaks(in text: String) -> Int { text.utf8.count { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") } }
        for (index, entry) in contents.entries.enumerated() {
            try cancellation.check()
            if groups.isTrashed[entry.group] {
                // Only counted, and its title helps to find it.
                items.append(ImportItem(title: entry.current["Title"], trashed: true))
                continue
            }
            let isPutAway = !entry.current.mark.isEmpty && groups.paths[entry.group] == KeePassExport.archive
            var item = try Self.item(entry, at: index, tags: isPutAway ? [] : groups.given[entry.group], references, cancellation)
            item.archived = isPutAway
            // A website of several lines is as many.
            let websites = item.urls.reduce(0) { $0 + 1 + breaks(in: $1) }
            guard websites <= KeePassXML.maxWebsites else { throw KeePassFileError.tooManyParts }
            parts += item.attachments.count + item.omitted.count + websites
            lines += breaks(in: item.notes)
            guard parts <= Self.maxKeePassParts, lines <= Self.maxKeePassNoteLines else { throw KeePassFileError.tooManyParts }
            items.append(item)
        }
        try self.init(items: items, from: .keePass, outsideItems: outside, check: cancellation.check)
    }

    private static func item(_ entry: KeePassContents.Entry, at index: Int, tags: [String], _ references: KeePassReferences,
                             _ cancellation: CancellationFlag) throws -> ImportItem {
        let current = entry.current
        var item = ImportItem()
        func resolved(_ field: KeePassContents.Field, allowsPasswords: Bool) throws -> KeePassReferences.Text {
            try cancellation.check()
            let text = try references.resolve(field.value, in: index, allowsPasswords: allowsPasswords)
            if text.isBroken { item.omitted.append(.reference(field.key.isEmpty ? unnamedField : field.key)) }
            return text
        }
        func standard(_ key: String) throws -> String {
            guard let field = current.standard[key] else { return "" }
            return try resolved(field, allowsPasswords: key == "Password").value
        }
        (item.title, item.username, item.password) = try (standard("Title"), standard("UserName"), standard("Password"))
        // A reference can put the longest notes there.
        guard [item.title, item.username, item.password].allSatisfy({ $0.utf8.count <= KeePassXML.maxLineBytes }) else {
            throw KeePassFileError.tooManyParts
        }
        item.notes = try standard("Notes")
        let url = try standard("URL")
        if !url.isEmpty { item.urls.append(url) }
        var others: [ImportItem.Field] = []
        for field in current.fields where !field.value.isEmpty {
            if field.key.hasPrefix("KP2A_URL") {
                item.urls.append(try resolved(field, allowsPasswords: false).value)
            } else {
                let text = try resolved(field, allowsPasswords: true)
                others.append(.init(title: field.key, value: text.value, isSecret: field.isProtected || text.holdsPassword))
            }
        }
        item.fields = KeePassCode.fields(from: others)
        let mark = current.mark.split(separator: " ")
        item.favorite = mark.contains { $0 == KeePassExport.favoriteMark }
        if let kind = mark.first.flatMap({ ItemKind(rawValue: String($0)) }) {
            item.isOwn = true
            item.type = ImportItem.tag(of: kind)
            for field in KeePassExport.cardFields where kind == .card {
                if let index = item.fields.firstIndex(where: { $0.title == field.title }) { item.fields[index].id = field.id }
            }
        }
        if current.expires {
            if let expiry = current.expiry.flatMap({ KeePassXML.text(of: $0, separator: " ") }) {
                item.fields.append(.init(title: "Expires", value: "\(expiry) UTC"))
            } else {
                item.omitted.append(.expiry)
            }
        }
        item.omitted += current.repeated.sorted().map { .repeated($0) }
        item.attachments = current.files
        if current.hasPasskey { item.omitted.append(.passkey) }
        if current.hasAutoType { item.omitted.append(.setting("Auto-Type")) }
        if !current.urlOverride.isEmpty { item.omitted.append(.setting("URL override")) }
        try addOldPasswords(of: entry, to: &item, cancellation)
        // A group alone makes no login of an entry that is empty.
        let isEmpty = [item.title, item.username, item.password, item.notes].allSatisfy(\.isEmpty)
            && item.urls.isEmpty && item.fields.isEmpty && item.attachments.isEmpty && item.history.isEmpty
        if !isEmpty {
            // The entry's own stand before the path, which is the last one given.
            item.tags = try KeePassGroups.tags(current.tags) + tags
        }
        return item
    }

    /// The passwords of the earlier versions, each until the version in which it was another.
    private static func addOldPasswords(of entry: KeePassContents.Entry, to item: inout ImportItem,
                                        _ cancellation: CancellationFlag) throws {
        var versions = entry.earlier
        if versions.allSatisfy({ $0.modified != 0 }) {
            versions = versions.enumerated().sorted { ($0.element.modified, $0.offset) < ($1.element.modified, $1.offset) }.map(\.element)
        }
        guard let first = versions.first else { return }
        item.created = first.modified
        let now = KeePassContents.Earlier(password: entry.current["Password"], modified: entry.current.modified)
        versions.append(now)
        var isBroken = false
        for (version, next) in zip(versions, versions.dropFirst()) {
            try cancellation.check()
            guard !version.password.hasSameBytes(as: next.password) else { continue }
            // What it stood for then, nobody can say.
            guard !KeePassReferences.isIn(version.password) else {
                isBroken = isBroken || !version.password.hasSameBytes(as: now.password)
                continue
            }
            item.history.append(.init(password: version.password, time: next.modified))
        }
        // Newest first: of those without a time, the first are kept.
        item.history.reverse()
        if isBroken { item.omitted.append(.oldReference) }
    }
}

/// The groups by their place in the file: where each stands, and what its entries get from it.
private struct KeePassGroups {
    /// For one path, or the tags of one group or entry. People write some dozen letters.
    static let maxTagBytes = 16 << 10
    /// For all paths and tags together, those of the groups and again those that the entries get: a file can give a long
    /// one to every entry. Some hundred times what a large file has.
    static let maxBytes = 64 << 20

    /// The names from the outermost group on, which is not named itself.
    private(set) var paths: [String] = []
    /// What each entry of the group gets: the tags of the groups it is in, and its path. Split only here.
    private(set) var given: [[String]] = []
    private(set) var isTrashed: [Bool] = []
    /// Whether an entry is in it or in a group inside it.
    private(set) var hasEntries: [Bool] = []

    init(_ contents: KeePassContents, _ cancellation: CancellationFlag) throws {
        var tags: [[String]] = [], sizes: [Int] = [], bytes = 0
        func count(_ more: Int) throws {
            bytes += more
            guard bytes <= Self.maxBytes else { throw KeePassFileError.tooManyParts }
        }
        for group in contents.groups {
            try cancellation.check()
            let isBin = contents.usesRecycleBin && !contents.recycleBin.isEmpty && group.id == contents.recycleBin
            var path = "", inherited: [String] = [], size = 0
            if let parent = group.parent {
                guard group.name.utf8.count <= Self.maxTagBytes else { throw KeePassFileError.tooManyParts }
                let name = group.name.isEmpty ? "Group" : group.name
                path = paths[parent].isEmpty ? name : "\(paths[parent])/\(name)"
                guard path.utf8.count <= Self.maxTagBytes else { throw KeePassFileError.tooManyParts }
                (inherited, size) = (tags[parent], sizes[parent])
            }
            let own = try Self.tags(group.tags)
            size += Self.size(of: own)
            try count(size + path.utf8.count)
            paths.append(path)
            tags.append(own.isEmpty ? inherited : inherited + own)
            sizes.append(size)
            let lines = path.lines
            given.append(tags[tags.count - 1] + lines)
            isTrashed.append(isBin || group.parent.map { isTrashed[$0] } == true)
        }
        hasEntries = Array(repeating: false, count: contents.groups.count)
        let givenSizes = given.map(Self.size)
        for entry in contents.entries {
            try count(givenSizes[entry.group] + entry.current.tags.utf8.count)
            var next: Int? = entry.group
            while let group = next, !hasEntries[group] {
                hasEntries[group] = true
                next = contents.groups[group].parent
            }
        }
    }

    /// With what each takes in a list.
    private static func size(of tags: [String]) -> Int { tags.reduce(0) { $0 + $1.utf8.count + 16 } }

    static func tags(_ text: String) throws -> [String] {
        guard text.utf8.count <= maxTagBytes else { throw KeePassFileError.tooManyParts }
        return text.split { $0 == ";" || $0 == "," }.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap(\.lines)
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
    /// Of one reference: an ID has 32 letters, and a text to search for a few words.
    private static let maxReferenceBytes = 1000
    /// What one field of all entries can have to be searched, as a copy in lowercase is made of it.
    private static let maxSearchedBytes = 64 << 20
    /// What all searches together look through, each word counted, and each look a little more: about a second.
    private static let maxReadBytes = 1 << 30
    /// Entries can stand for each other's texts again and again until they fill the memory.
    private static let maxBytes = 64 << 20

    private struct Target: Hashable { let entry: Int, field: UInt8 }

    private let entries: [KeePassContents.Version]
    private let cancellation: CancellationFlag
    /// The ID of each entry as references write it; empty if it has none that can be read.
    private lazy var ids = entries.map { Self.id($0.id) }
    private lazy var places = Dictionary(grouping: ids.indices.filter { !ids[$0].isEmpty }) { ids[$0] }
    private var found: [Target: Text] = [:]
    private var open: Set<Target> = []
    private var searches: [String: Int?] = [:]
    /// The texts of each field in lowercase, made for the first search in it. Nil where they are too long.
    private var texts: [UInt8: [[UInt8]]?] = [:]
    private var bytesLeft = maxBytes, readBytesLeft = maxReadBytes

    init(_ entries: [KeePassContents.Version], _ cancellation: CancellationFlag) {
        (self.entries, self.cancellation) = (entries, cancellation)
    }

    static func isIn(_ text: String) -> Bool { text.range(of: "{REF:", options: [.caseInsensitive, .literal]) != nil }

    /// With `allowsPasswords` false a reference to a password stays as it is: the field is shown to anyone who looks.
    func resolve(_ text: String, in entry: Int, allowsPasswords: Bool) throws -> Text {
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
            try cancellation.check()
            guard let end = bytes[index...].firstIndex(of: UInt8(ascii: "}")) else {
                result.isBroken = true
                out += bytes[index...]
                break
            }
            if let value = try value(of: bytes[index + mark.count..<end], allowsPasswords: allowsPasswords),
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
    private func value(of reference: ArraySlice<UInt8>, allowsPasswords: Bool) throws -> Text? {
        let start = reference.startIndex
        guard (5...Self.maxReferenceBytes).contains(reference.count), reference[start + 1] == UInt8(ascii: "@"),
              reference[start + 3] == UInt8(ascii: ":")
        else { return nil }
        // Letters in uppercase.
        let wanted = reference[start] & 0xDF, searched = reference[start + 2] & 0xDF
        guard allowsPasswords || wanted != UInt8(ascii: "P"),
              let entry = try entry(where: searched, is: String(decoding: reference[(start + 4)...], as: UTF8.self))
        else { return nil }
        if wanted == UInt8(ascii: "I") { return ids[entry].isEmpty ? nil : Text(value: ids[entry]) }
        guard let key = Self.key(wanted), open.count < Self.maxDepth else { return nil }
        let target = Target(entry: entry, field: wanted)
        if let text = found[target] { return text.isBroken ? nil : text }
        guard open.insert(target).inserted else { return nil }
        defer { open.remove(target) }
        var text = try resolve(entries[entry][key], in: entry, allowsPasswords: wanted == UInt8(ascii: "P"))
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
    private func entry(where field: UInt8, is text: String) throws -> Int? {
        if field == UInt8(ascii: "I") {
            let places = places[text.filter { $0 != "-" }.uppercased()] ?? []
            return places.count == 1 ? places[0] : nil
        }
        let text = Self.searchable(text), search = "\(field) \(text)"
        if let known = searches[search] { return known }
        // KeePass reads quotes and a leading minus in ways of its own. Better no password than another one.
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, !text.contains("\""), !words.contains(where: { $0.hasPrefix("-") }),
              searches.count < Self.maxSearches, readBytesLeft > 0, let texts = try texts(of: field)
        else { return nil }
        let wanted = words.map { Array($0.utf8) }
        var match: Int?
        for (index, candidate) in texts.enumerated() {
            guard try wanted.allSatisfy({ word in
                try cancellation.check()
                readBytesLeft -= candidate.count + 32
                // Whether another entry matches too is then not known.
                guard readBytesLeft >= 0 else { return false }
                return memmem(candidate, candidate.count, word, word.count) != nil
            }) else { continue }
            if match != nil {
                match = nil
                break
            }
            match = index
        }
        if readBytesLeft < 0 { match = nil }
        searches[search] = .some(match)
        return match
    }

    private func texts(of field: UInt8) throws -> [[UInt8]]? {
        if let known = texts[field] { return known }
        var made: [[UInt8]] = [], bytes = 0
        for entry in entries {
            try cancellation.check()
            let values: [String]
            if field == UInt8(ascii: "O") {
                values = entry.fields.map(\.value)
            } else {
                guard let key = Self.key(field) else { return nil }
                values = [entry[key]]
            }
            bytes += values.reduce(0) { $0 + $1.utf8.count }
            guard bytes <= Self.maxSearchedBytes else {
                texts[field] = .some(nil)
                return nil
            }
            made.append(Array(Self.searchable(values.joined(separator: "\n")).utf8))
        }
        texts[field] = made
        return made
    }

    /// An accented letter can be written in two ways, and is looked for by its bytes.
    private static func searchable(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }

    /// The ID as references write it, in hexadecimal digits.
    private static func id(_ base64: String) -> String {
        guard base64.utf8.count < 32, let id = Data(base64Encoded: base64), id.count == 16 else { return "" }
        return id.map { String(format: "%02X", $0) }.joined()
    }
}

/// The fields in which KeePass programs keep what a one-time code is made from.
private enum KeePassCode {
    /// Far over what the longest link has.
    private static let maxBytes = 10_000
    private static let names: Set = ["otp", "TOTP Seed", "TOTP Settings", "TimeOtp-Secret", "TimeOtp-Secret-Hex", "TimeOtp-Secret-Base32",
                                     "TimeOtp-Secret-Base64", "TimeOtp-Length", "TimeOtp-Period", "TimeOtp-Algorithm"]

    /// `fields` with each code that can be computed put into one field. Fields of one that cannot stay, as secrets, and
    /// so do those that say more than the code can hold.
    static func fields(from fields: [ImportItem.Field]) -> [ImportItem.Field] {
        var codes: [String] = [], read: Set<String> = [], unusable: Set<String> = [], saysMore: Set<String> = []
        var values: [String: String] = [:]
        for field in fields where names.contains(field.title) || field.title.hasPrefix("HmacOtp-") {
            // The code is made from the first; another one stays.
            if values[field.title] == nil { values[field.title] = field.value }
        }
        func take(_ names: [String], _ code: String?) {
            guard let code, names.allSatisfy({ values[$0]?.utf8.count ?? 0 <= maxBytes }), TOTP(code) != nil else {
                return unusable.formUnion(names)
            }
            read.formUnion(names)
            if !codes.contains(where: { $0.isSameCode(as: code) }) { codes.append(code) }
        }
        func usable(_ name: String) -> String? { values[name].flatMap { $0.utf8.count <= maxBytes ? $0 : "" } }
        if let otp = usable("otp") {
            if otp.lowercased().hasPrefix("key=") || otp.contains("&key=") {
                let (code, hasMore) = keeOtp(otp)
                take(["otp"], code)
                if hasMore { saysMore.insert("otp") }
            } else {
                take(["otp"], otp)
            }
        }
        // KeePass itself.
        let secrets = ["TimeOtp-Secret", "TimeOtp-Secret-Hex", "TimeOtp-Secret-Base32", "TimeOtp-Secret-Base64"].filter { values[$0] != nil }
        if let name = secrets.first {
            let secret = usable(name) ?? "", key: Data? = switch name {
            case "TimeOtp-Secret": Data(secret.utf8)
            case "TimeOtp-Secret-Hex": hex(secret)
            case "TimeOtp-Secret-Base32": Base32.decode(secret)
            default: Data(base64Encoded: secret)
            }
            take(secrets + ["TimeOtp-Length", "TimeOtp-Period", "TimeOtp-Algorithm"], secrets.count > 1 ? nil : link(
                key, algorithm: values["TimeOtp-Algorithm"], digits: values["TimeOtp-Length"], period: values["TimeOtp-Period"]))
        }
        // A plugin, and older versions of KeePassXC: "30;6", or "30;S" for Steam.
        if let seed = usable("TOTP Seed") {
            let settings = (usable("TOTP Settings") ?? "30;6").split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            // A third part is a server to ask for the time.
            if settings.dropFirst(2).contains(where: { !$0.isEmpty }) { saysMore.insert("TOTP Settings") }
            let key = Base32.decode(seed)
            take(["TOTP Seed", "TOTP Settings"], settings.count < 2 ? nil
                : settings[1] == "S" ? key.flatMap { settings[0] == "30" ? "steam://\(Base32.encode($0))" : nil }
                : link(key, algorithm: nil, digits: settings[1], period: settings[0]))
        }
        // Codes by a counter are not made here.
        let counted = values.keys.filter { $0.hasPrefix("HmacOtp-") }
        if counted.contains(where: { $0.hasPrefix("HmacOtp-Secret") }) { unusable.formUnion(counted) }

        var seen: Set<String> = []
        let kept = fields.filter { field in
            !read.contains(field.title) || !seen.insert(field.title).inserted || saysMore.contains(field.title)
        }.map { field in
            var field = field
            if unusable.contains(field.title) { field.isUnusableCode = true }
            if unusable.contains(field.title) || read.contains(field.title) { field.isSecret = true }
            return field
        }
        return codes.map { .init(title: "One-time code", value: $0, isOneTimeCode: true) } + kept
    }

    /// What the KeeOtp plugin writes: "key=…&step=30&size=6". Also whether there is more than goes into the code.
    private static func keeOtp(_ text: String) -> (code: String?, hasMore: Bool) {
        let items = (URLComponents(string: "?\(text)")?.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }
        let parts = Dictionary(items, uniquingKeysWith: { first, _ in first })
        let hasMore = items.count > parts.count || !Set(parts.keys).isSubset(of: ["type", "key", "otphashmode", "size", "step"])
        guard (parts["type"] ?? "totp").lowercased() == "totp" else { return (nil, hasMore) }
        return (link(parts["key"].flatMap(Base32.decode), algorithm: parts["otphashmode"], digits: parts["size"], period: parts["step"]), hasMore)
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
