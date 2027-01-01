import Foundation

/// What a KeePass file holds, as far as an import has a use for it.
struct KeePassContents {
    struct Group {
        var id = "", name = "", notes = "", tags = ""
        /// The place in `groups` of the group this one is in, which comes before it. Nil for the outermost.
        var parent: Int?
    }

    struct Field {
        var key = "", value = ""
        /// The file wants it kept from sight.
        var isProtected = false
    }

    /// An entry as it is now.
    struct Version {
        var id = "", tags = "", urlOverride = ""
        /// The fields every entry has, by their keys. Of several with one key the last that is not empty, as KeePass
        /// programs take it.
        var standard: [String: Field] = [:]
        /// The keys of those that had another value before.
        var repeated: Set<String> = []
        /// All others.
        var fields: [Field] = []
        var files: [String] = []
        /// In seconds since 1970; zero if the file does not say.
        var modified = 0.0
        /// Nil if it cannot be read.
        var expiry: Double?
        var expires = false
        var hasPasskey = false, hasAutoType = false
        /// What VaultKeep says of an entry that it wrote. Empty for all others.
        var mark = ""

        /// The value of a field every entry has, like "Title".
        subscript(key: String) -> String { standard[key]?.value ?? "" }
    }

    /// What an import has a use for of an entry as it was once.
    struct Earlier {
        var password = "", modified = 0.0
    }

    struct Entry {
        let group: Int
        var current = Version()
        /// As the file has them, which is the oldest first.
        var earlier: [Earlier] = []
    }

    static let standardKeys: Set = ["Title", "UserName", "Password", "URL", "Notes"]

    var groups: [Group] = []
    var entries: [Entry] = []
    /// The group that is the bin, unless the file says that it uses none: then it is a group like any other.
    var recycleBin = "", usesRecycleBin = true
    var description = ""
}

/// Reads the XML that is inside a KeePass file.
final class KeePassXML: NSObject, XMLParserDelegate {
    /// Groups can hold groups without end. KeePass programs have trouble with fewer.
    static let maxDepth = 250
    /// Some hundred for each login that one import takes; the time goes by elements, not by bytes.
    static let maxElements = 20_000_000
    /// Of all texts of one entry, or one group, that are used. Attached files are not.
    static let maxEntryBytes = 16 << 20
    /// Of all texts that are used. Some thousand for each login that one import takes.
    static let maxTextBytes = 128 << 20
    /// Of what people write in one line, like a title, username or password, and of an ID or a time.
    static let maxLineBytes = 16 << 10
    /// Of the name of a field or an attached file.
    static let maxNameBytes = 1000
    /// Of the websites of one entry: each is taken apart into all the domains it is under.
    static let maxWebsites = 1000
    /// Of one tag with its attributes. The parser compares each attribute with all before it, and says nothing meanwhile.
    private static let maxTagBytes = 4096
    /// Of a comment, or a text marked as `CDATA`, which the parser also reads in one go. No KeePass program writes them.
    private static let maxMarkedBytes = 1 << 20
    /// Of all entries together: twenty for each login that one import takes, where KeePassXC keeps ten.
    static let maxEarlier = 400_000
    /// Of all entries together: fifty for each login that one import takes.
    static let maxFields = 1_000_000

    private enum Place {
        case file, meta, root, group, entry, history, times, string, binary, autoType, customData, customItem
        /// An element that holds only text, which is used.
        case text
        case other
    }

    private var contents = KeePassContents()
    private var stream: StreamCipher
    private let headerHash: Data?
    private let cancellation: CancellationFlag
    private var failure: (any Error)?
    private var places: [(place: Place, name: String, isProtected: Bool)] = []
    private var calls = 0, elements = 0, earlierCount = 0, fieldCount = 0, fileCount = 0
    /// Of the entry or group being read, and of all.
    private var entryBytes = 0, textBytes = 0
    /// The text of the element being read, if it is used.
    private var text = ""
    /// Of a protected value that is not used: how many digits of Base64 it has, and how many of them only fill it up.
    private var digits = 0, padding = 0
    /// The groups that are open, the innermost last.
    private var groups: [Int] = []
    private var entry: KeePassContents.Entry?
    /// The earlier version being read, if one is.
    private var earlier: KeePassContents.Earlier?
    private var field = KeePassContents.Field()

    private init(stream: StreamCipher, headerHash: Data?, _ cancellation: CancellationFlag) {
        (self.stream, self.headerHash, self.cancellation) = (stream, headerHash, cancellation)
    }

    /// `stream` decrypts the protected values, in the order they stand in. `headerHash` is what version 3.1 repeats.
    static func read(_ xml: Data, stream: StreamCipher, headerHash: Data?, _ cancellation: CancellationFlag) throws -> KeePassContents {
        let reader = KeePassXML(stream: stream, headerHash: headerHash, cancellation)
        try checkMarkup(xml, cancellation)
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let isComplete = parser.parse()
        if let failure = reader.failure { throw failure }
        guard isComplete, !reader.contents.groups.isEmpty else { throw KeePassFileError.damaged }
        return reader.contents
    }

    /// Refuses what the parser would read without a word for far too long. All of it is UTF-8, as KeePass programs write
    /// it, or "<" could be another byte to the parser than it is here.
    private static func checkMarkup(_ xml: Data, _ cancellation: CancellationFlag) throws {
        try xml.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            /// The place after the first `mark` from `start` on, if that is within `limit`.
            func end(of mark: String, from start: Int, within limit: Int) -> Int? {
                var mark = mark
                return mark.withUTF8 { mark in
                    guard start <= bytes.count, let base = bytes.baseAddress,
                          let found = memmem(base + start, min(limit, bytes.count - start), mark.baseAddress!, mark.count)
                    else { return nil }
                    return UnsafeRawPointer(found) - base + mark.count
                }
            }
            func starts(with mark: String, at place: Int) -> Bool { bytes[place...].starts(with: mark.utf8) }

            let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
            let start = bytes.starts(with: mark) ? mark.count : 0
            guard let first = bytes[start...].first(where: { $0 > 0x20 || $0 == 0 }), first == UInt8(ascii: "<"),
                  memchr(bytes.baseAddress!, 0, bytes.count) == nil
            else { throw KeePassFileError.damaged }
            if starts(with: "<?xml", at: start), let end = end(of: "?>", from: start, within: maxTagBytes) {
                let declaration = String(decoding: bytes[start..<end], as: UTF8.self).lowercased()
                guard !declaration.contains("encoding") || declaration.contains("utf-8") else { throw KeePassFileError.damaged }
            }
            var index = start, count = 0
            while let tag = end(of: "<", from: index, within: bytes.count) {
                count += 1
                if count % 1024 == 0 { try cancellation.check() }
                let next: Int?
                if starts(with: "!--", at: tag) {
                    next = end(of: "-->", from: tag + 3, within: maxMarkedBytes)
                } else if starts(with: "![CDATA[", at: tag) {
                    next = end(of: "]]>", from: tag + 8, within: maxMarkedBytes)
                } else if starts(with: "?", at: tag) {
                    next = end(of: "?>", from: tag, within: maxTagBytes)
                } else if starts(with: "!", at: tag) {
                    // A document type. No KeePass program writes one, and entities in it can stand for endless text.
                    next = nil
                } else {
                    var quote: UInt8?
                    next = bytes[tag..<min(tag + maxTagBytes, bytes.count)].firstIndex { byte in
                        if let open = quote {
                            if byte == open { quote = nil }
                        } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                            quote = byte
                        } else {
                            return byte == UInt8(ascii: ">")
                        }
                        return false
                    }
                }
                guard let next else { throw KeePassFileError.damaged }
                index = next
            }
        }
    }

    /// Whether to go on. Every call of the parser asks: a file can make it call for each of its bytes.
    private func goesOn(_ parser: XMLParser) -> Bool {
        calls += 1
        if calls % 1024 == 0, cancellation.isCancelled { stop(parser, CancellationError()) }
        return failure == nil
    }

    /// Counts a text that is kept.
    private func keep(_ text: String, _ parser: XMLParser) {
        entryBytes += text.utf8.count
        textBytes += text.utf8.count
        if entryBytes > Self.maxEntryBytes || textBytes > Self.maxTextBytes { stop(parser, KeePassFileError.tooManyParts) }
    }

    private func stop(_ parser: XMLParser, _ error: any Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? { nil }

    func parser(_ parser: XMLParser, foundComment comment: String) { _ = goesOn(parser) }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) { _ = goesOn(parser) }

    func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespace: String) { _ = goesOn(parser) }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        guard goesOn(parser) else { return }
        elements += 1
        guard elements <= Self.maxElements else { return stop(parser, KeePassFileError.tooLarge) }
        guard places.count < Self.maxDepth else { return stop(parser, KeePassFileError.tooDeep) }
        if let last = places.last, last.place == .text || last.isProtected { return stop(parser, KeePassFileError.damaged) }

        let place: Place = switch (places.last?.place, name) {
        case (nil, "KeePassFile"): .file
        case (.file, "Meta"): .meta
        case (.file, "Root"): .root
        case (.root, "Group"), (.group, "Group"): .group
        case (.group, "Entry"): .entry
        case (.entry, "History") where earlier == nil: .history
        case (.history, "Entry"): .entry
        case (.entry, "Times"): .times
        case (.entry, "String"): .string
        case (.entry, "Binary"): .binary
        case (.entry, "AutoType"): .autoType
        case (.entry, "CustomData"): .customData
        case (.customData, "Item"): .customItem
        case (.meta, "HeaderHash"), (.meta, "RecycleBinUUID"), (.meta, "RecycleBinEnabled"), (.meta, "DatabaseDescription"),
             (.group, "UUID"), (.group, "Name"), (.group, "Notes"), (.group, "Tags"),
             (.entry, "UUID"), (.entry, "Tags"), (.entry, "OverrideURL"),
             (.times, "LastModificationTime"), (.times, "ExpiryTime"), (.times, "Expires"),
             (.string, "Key"), (.string, "Value"), (.customItem, "Key"), (.customItem, "Value"), (.binary, "Key"), (.autoType, "DefaultSequence"): .text
        default: .other
        }
        switch place {
        case .group:
            entryBytes = 0
            guard contents.groups.count < LoginImport.rowLimit else { return stop(parser, KeePassFileError.tooManyEntries) }
            groups.append(contents.groups.count)
            contents.groups.append(.init(parent: groups.dropLast().last))
        case .entry where places.last?.place == .history:
            earlierCount += 1
            guard earlierCount <= Self.maxEarlier else { return stop(parser, KeePassFileError.tooManyParts) }
            earlier = .init()
        case .entry:
            entryBytes = 0
            guard contents.entries.count < LoginImport.rowLimit else { return stop(parser, KeePassFileError.tooManyEntries) }
            entry = groups.last.map { .init(group: $0) }
        case .string, .customItem: field = .init()
        case .other where places.last?.place == .autoType && name == "Association": change { $0.hasAutoType = true }
        default: break
        }
        (text, digits, padding) = ("", 0, 0)
        places.append((place, name, attributes["Protected"]?.lowercased() == "true"))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // The rest, like icons, can be large and is not used.
        guard goesOn(parser), let last = places.last else { return }
        if last.place == .text {
            text += string
            let limit = switch last.name {
            case "Value", "Notes", "DatabaseDescription": Self.maxEntryBytes
            case "Key": Self.maxNameBytes
            default: Self.maxLineBytes
            }
            if text.utf8.count > limit { stop(parser, KeePassFileError.tooManyParts) }
        } else if last.isProtected {
            for byte in string.utf8 where byte > 0x20 {
                digits += 1
                if byte == UInt8(ascii: "=") { padding += 1 }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
    }

    /// Goes past a protected value that is not used, such as an attached file: each takes its part of the stream.
    private func skipProtected() -> Bool {
        guard digits % 4 == 0, padding <= 2 else { return false }
        stream.skip(digits / 4 * 3 - padding)
        return true
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard goesOn(parser), let (place, name, isProtected) = places.popLast() else { return }
        switch place {
        case .group: groups.removeLast()
        case .entry:
            if let version = earlier {
                entry?.earlier.append(version)
                earlier = nil
            } else if let entry {
                contents.entries.append(entry)
                self.entry = nil
            }
        case .customItem where field.key == KeePassExport.markKey: change { $0.mark = field.value }
        case .string:
            if earlier == nil { fieldCount += 1 }
            guard fieldCount <= Self.maxFields else { return stop(parser, KeePassFileError.tooManyParts) }
            // What makes up a passkey goes no further than here.
            if ["KPEX_PASSKEY_", "KPXC_PASSKEY_"].contains(where: field.key.hasPrefix) {
                change { $0.hasPasskey = true }
            } else if earlier != nil {
                guard field.key == "Password", !field.value.isEmpty else { break }
                guard field.value.utf8.count <= Self.maxLineBytes else { return stop(parser, KeePassFileError.tooManyParts) }
                keep(field.value, parser)
                earlier?.password = field.value
            } else if KeePassContents.standardKeys.contains(field.key) {
                guard !field.value.isEmpty else { break }
                // It can be added to thousands of lists and is shown in one line.
                if ["Title", "UserName", "Password"].contains(field.key), field.value.utf8.count > Self.maxLineBytes {
                    return stop(parser, KeePassFileError.tooManyParts)
                }
                change {
                    guard let old = $0.standard.updateValue(field, forKey: field.key) else { return }
                    if !old.value.hasSameBytes(as: field.value) { $0.repeated.insert(field.key) }
                }
            } else {
                change { $0.fields.append(field) }
            }
        default: break
        }
        if place == .text {
            if isProtected {
                guard let value = decrypted(text) else { return stop(parser, KeePassFileError.damaged) }
                text = value
            }
            take(name, isProtected: isProtected, parser)
        } else if isProtected, !skipProtected() {
            stop(parser, KeePassFileError.damaged)
        }
        (text, digits, padding) = ("", 0, 0)
    }

    private func decrypted(_ text: String) -> String? {
        guard var bytes = Data(base64Encoded: Data(text.utf8.filter { $0 > 0x20 })).map(Array.init) else { return nil }
        defer { bytes.wipe() }
        stream.apply(to: &bytes)
        // Bytes that are no text would be a password that only looks like one. A file can hold anything elsewhere.
        return places.last?.place == .string ? String(validating: bytes, as: UTF8.self) : ""
    }

    /// Changes the entry being read, unless what is being read is an earlier version of it.
    private func change(_ body: (inout KeePassContents.Version) -> Void) {
        if earlier == nil, entry != nil { body(&entry!.current) }
    }

    private func take(_ name: String, isProtected: Bool, _ parser: XMLParser) {
        let text = text
        // Of an earlier version only the password is kept, which is known at its end.
        if earlier == nil { keep(text, parser) }
        switch (places.last?.place, name) {
        case (.meta, "HeaderHash"):
            // The only check of the header that version 3.1 has.
            if let headerHash, !text.isEmpty, Data(base64Encoded: text) != headerHash { stop(parser, KeePassFileError.damaged) }
        case (.meta, "RecycleBinUUID"): contents.recycleBin = text
        case (.meta, "RecycleBinEnabled"): contents.usesRecycleBin = text.lowercased() != "false"
        case (.meta, "DatabaseDescription"): contents.description = text
        case (.group, _):
            guard let group = groups.last else { return }
            switch name {
            case "UUID": contents.groups[group].id = text
            case "Name": contents.groups[group].name = text
            case "Notes": contents.groups[group].notes = text
            default: contents.groups[group].tags = text
            }
        case (.entry, "UUID"): change { $0.id = text }
        case (.entry, "Tags"): change { $0.tags = text }
        case (.entry, "OverrideURL"): change { $0.urlOverride = text }
        case (.times, "LastModificationTime"):
            let time = Self.seconds(text) ?? 0
            earlier?.modified = time
            change { $0.modified = time }
        case (.times, "ExpiryTime"): change { $0.expiry = Self.seconds(text) }
        case (.times, "Expires"): change { $0.expires = text.lowercased() == "true" }
        case (.string, "Key"), (.customItem, "Key"): field.key = text
        case (.string, "Value"), (.customItem, "Value"):
            field.value = text
            field.isProtected = isProtected
        case (.binary, "Key") where earlier == nil:
            fileCount += 1
            guard fileCount <= LoginImport.maxKeePassParts else { return stop(parser, KeePassFileError.tooManyParts) }
            change { $0.files.append(text) }
        case (.autoType, "DefaultSequence"): change { $0.hasAutoType = $0.hasAutoType || !text.isEmpty }
        default: break
        }
    }

    /// Seconds since 1970 of a time as version 4 writes it, in seconds since the year 1 in Base64, or as 3.1 does. Nil
    /// if it is neither, or after the year 9999, where the time of KeePass ends.
    static func seconds(_ text: String) -> Double? {
        let years = -62_135_596_800.0...253_402_300_799
        if let data = Data(base64Encoded: text), data.count == 8 {
            let value = data.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let seconds = Double(value) + years.lowerBound
            return years.contains(seconds) ? seconds : nil
        }
        // Not by `Date`, which counts the days before 1582 by another calendar than KeePass, nor by `timegm`, which
        // knows none before 1900.
        var parts = tm()
        if strptime(text, "%Y-%m-%dT%H:%M:%SZ", &parts) != nil {
            // Years from March on, so that the day of a leap year is the last.
            let month = (Int(parts.tm_mon) + 10) % 12, year = Int(parts.tm_year) + 1900 - (month > 9 ? 1 : 0)
            let days = 365 * year + year / 4 - year / 100 + year / 400 + (153 * month + 2) / 5 + Int(parts.tm_mday) - 719_469
            let seconds = Double(days * 86_400 + Int(parts.tm_hour) * 3600 + Int(parts.tm_min) * 60 + Int(parts.tm_sec))
            // A day that no month has comes back as another.
            return self.text(of: seconds, separator: "T").map { "\($0)Z" == text } == true ? seconds : nil
        }
        // A time with a zone.
        guard let seconds = (try? Date(text, strategy: .iso8601))?.timeIntervalSince1970, years.contains(seconds) else { return nil }
        return seconds
    }

    /// The time as version 4 writes it, which `seconds` reads.
    static func time(_ seconds: Double) -> String {
        withUnsafeBytes(of: UInt64(max(0, seconds.rounded(.down) + 62_135_596_800)).littleEndian) { Data($0) }.base64EncodedString()
    }

    /// The date and time in UTC, like "2027-09-30 10:30:00". Nil if the system cannot say it.
    static func text(of seconds: Double, separator: String) -> String? {
        guard var time = time_t(exactly: seconds.rounded(.down)) else { return nil }
        var parts = tm()
        guard gmtime_r(&time, &parts) != nil else { return nil }
        return String(format: "%04ld-%02d-%02d%@%02d:%02d:%02d", Int(parts.tm_year) + 1900, parts.tm_mon + 1, parts.tm_mday,
                      separator, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}
