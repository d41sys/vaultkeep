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
    var recycleBin = ""
    var description = ""
}

/// Reads the XML that is inside a KeePass file.
final class KeePassXML: NSObject, XMLParserDelegate {
    /// Groups can hold groups without end. KeePass programs have trouble with fewer.
    static let maxDepth = 250
    /// Some hundred for each login that one import takes; the time goes by elements, not by bytes.
    static let maxElements = 20_000_000
    /// Of one value that is used. Longer ones are attached files, which are not.
    static let maxTextBytes = 16 << 20
    /// Of all entries together: twenty for each login that one import takes, where KeePassXC keeps ten.
    static let maxEarlier = 400_000
    /// Of all entries together: fifty for each login that one import takes.
    static let maxFields = 1_000_000

    private enum Place {
        case file, meta, root, group, entry, history, times, string, binary, autoType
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
    private var elements = 0, earlierCount = 0, fieldCount = 0, fileCount = 0
    private var text = ""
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
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let isComplete = parser.parse()
        if let failure = reader.failure { throw failure }
        guard isComplete, !reader.contents.groups.isEmpty else { throw KeePassFileError.damaged }
        return reader.contents
    }

    private func stop(_ parser: XMLParser, _ error: any Error) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    // No KeePass program writes a document type, and entities in one can stand for endless text. One that stands for
    // another file stands for nothing here.
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        stop(parser, KeePassFileError.damaged)
    }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? { nil }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        guard failure == nil else { return }
        elements += 1
        if elements % 1024 == 0, cancellation.isCancelled { return stop(parser, CancellationError()) }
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
        case (.meta, "HeaderHash"), (.meta, "RecycleBinUUID"), (.meta, "DatabaseDescription"),
             (.group, "UUID"), (.group, "Name"), (.group, "Notes"), (.group, "Tags"),
             (.entry, "UUID"), (.entry, "Tags"), (.entry, "OverrideURL"),
             (.times, "LastModificationTime"), (.times, "ExpiryTime"), (.times, "Expires"),
             (.string, "Key"), (.string, "Value"), (.binary, "Key"), (.autoType, "DefaultSequence"): .text
        default: .other
        }
        switch place {
        case .group:
            guard contents.groups.count < LoginImport.rowLimit else { return stop(parser, KeePassFileError.tooManyEntries) }
            groups.append(contents.groups.count)
            contents.groups.append(.init(parent: groups.dropLast().last))
        case .entry where places.last?.place == .history:
            earlierCount += 1
            guard earlierCount <= Self.maxEarlier else { return stop(parser, KeePassFileError.tooManyParts) }
            earlier = .init()
        case .entry:
            guard contents.entries.count < LoginImport.rowLimit else { return stop(parser, KeePassFileError.tooManyEntries) }
            entry = groups.last.map { .init(group: $0) }
        case .string: field = .init()
        case .other where places.last?.place == .autoType && name == "Association": change { $0.hasAutoType = true }
        default: break
        }
        text = ""
        places.append((place, name, attributes["Protected"]?.lowercased() == "true"))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // The rest, like icons, can be large and is not used.
        guard failure == nil, let last = places.last, last.place == .text || last.isProtected else { return }
        text += string
        if last.place == .text, text.utf8.count > Self.maxTextBytes { stop(parser, KeePassFileError.tooManyParts) }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard failure == nil, let (place, name, isProtected) = places.popLast() else { return }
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
        case .string:
            if earlier == nil { fieldCount += 1 }
            guard fieldCount <= Self.maxFields else { return stop(parser, KeePassFileError.tooManyParts) }
            // What makes up a passkey goes no further than here.
            if ["KPEX_PASSKEY_", "KPXC_PASSKEY_"].contains(where: field.key.hasPrefix) {
                change { $0.hasPasskey = true }
            } else if earlier != nil {
                if field.key == "Password", !field.value.isEmpty { earlier?.password = field.value }
            } else if KeePassContents.standardKeys.contains(field.key) {
                guard !field.value.isEmpty else { break }
                change {
                    guard let old = $0.standard.updateValue(field, forKey: field.key) else { return }
                    if !old.value.hasSameBytes(as: field.value) { $0.repeated.insert(field.key) }
                }
            } else {
                change { $0.fields.append(field) }
            }
        default: break
        }
        // Also what is not used: each protected value uses up its part of the stream.
        if isProtected {
            guard let value = decrypted(text) else { return stop(parser, KeePassFileError.damaged) }
            text = value
        }
        if place == .text { take(name, isProtected: isProtected, parser) }
        text = ""
    }

    private func decrypted(_ text: String) -> String? {
        // An attached file can be here too, so only what needs it is copied.
        let hasBreaks = text.utf8.contains { $0 <= 0x20 }
        let base64 = hasBreaks ? String(decoding: text.utf8.filter { $0 > 0x20 }, as: UTF8.self) : text
        guard var bytes = Data(base64Encoded: base64).map(Array.init) else { return nil }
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
        switch (places.last?.place, name) {
        case (.meta, "HeaderHash"):
            // The only check of the header that version 3.1 has.
            if let headerHash, !text.isEmpty, Data(base64Encoded: text) != headerHash { stop(parser, KeePassFileError.damaged) }
        case (.meta, "RecycleBinUUID"): contents.recycleBin = text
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
        case (.string, "Key"): field.key = text
        case (.string, "Value"):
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
        if let data = Data(base64Encoded: text), data.count == 8 {
            let value = data.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return value <= 315_537_897_599 ? Double(value) - 62_135_596_800 : nil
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
            return "\(self.text(of: seconds, separator: "T"))Z" == text ? seconds : nil
        }
        return (try? Date(text, strategy: .iso8601))?.timeIntervalSince1970
    }

    /// The date and time in UTC, like "2027-09-30 10:30:00".
    static func text(of seconds: Double, separator: String) -> String {
        var time = time_t(seconds), parts = tm()
        gmtime_r(&time, &parts)
        return String(format: "%04d-%02d-%02d%@%02d:%02d:%02d", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                      separator, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}
