import Foundation

/// The passwords of a vault, to be looked for in the bytes of files. Without those of fewer than 8 characters and the
/// most common ones, which files can have by chance.
public struct PasswordPatterns: Sendable {
    /// By their first 8 bytes.
    private let passwords: [UInt64: [Data]]
    /// One bit for each 16-bit hash of such a beginning: nearly every place in a file is settled by this.
    private let bits: [UInt64]

    public init(_ items: [Credential]) {
        var passwords: [UInt64: [Data]] = [:], bits = [UInt64](repeating: 0, count: 1024)
        for password in Set(items.map { Data($0.password.value.utf8) }) {
            let text = String(decoding: password, as: UTF8.self)
            guard text.count >= 8, PasswordStrength(text).guess != .commonPassword else { continue }
            let start = password.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            passwords[start, default: []].append(password)
            let hash = Self.hash(start)
            bits[hash >> 6] |= 1 << UInt64(hash & 63)
        }
        self.passwords = passwords
        self.bits = bits
    }

    private static func hash(_ start: UInt64) -> Int { Int(truncatingIfNeeded: (start &* 0x9E37_79B9_7F4A_7C15) >> 48) }

    /// How many different passwords are in `data`. One that is only a part of a longer word does not count.
    func count(in data: Data) -> Int {
        guard !passwords.isEmpty, data.count >= 8 else { return 0 }
        var found: Set<Data> = []
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var window: UInt64 = 0
            for end in bytes.indices {
                window = window << 8 | UInt64(bytes[end])
                guard end >= 7 else { continue }
                let hash = Self.hash(window)
                guard bits[hash >> 6] & (1 << UInt64(hash & 63)) != 0, let candidates = passwords[window] else { continue }
                let start = end - 7
                for password in candidates where start + password.count <= bytes.count {
                    let next = start + password.count
                    if bytes[start..<next].elementsEqual(password),
                       start == 0 || !(Self.isWord(bytes[start - 1]) && Self.isWord(password.first!)),
                       next == bytes.count || !(Self.isWord(bytes[next]) && Self.isWord(password.last!)) {
                        found.insert(password)
                    }
                }
            }
        }
        return found.count
    }

    /// An ASCII letter or digit, or a part of another letter.
    private static func isWord(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x80...: true
        default: false
        }
    }
}

/// What a file holds that should not lie around in plain text. Only kinds and numbers, never a value.
public struct FileSecrets: Equatable, Sendable {
    public enum Export: Equatable, Sendable {
        case onePassword, bitwarden, protonPass, dashlane, keePass
        /// A table with a column of passwords, and the app it is from, if VaultKeep knows.
        case table(app: String?, rows: Int)
    }

    public var export: Export?
    /// How many different passwords of the vault.
    public var vaultPasswords = 0
    /// How many values in an `.env` file whose names say that they are secret.
    public var settings = 0

    /// Larger text files are not looked at.
    public static let byteLimit = 5 * 1024 * 1024

    public init(export: Export? = nil, vaultPasswords: Int = 0, settings: Int = 0) {
        self.export = export; self.vaultPasswords = vaultPasswords; self.settings = settings
    }

    /// Whether a file is worth reading, and how much of it. Nil if it is not.
    public static func bytesToRead(name: String, size: Int) -> Int? {
        // An archive, with the logins in it in plain text. Its name and its first bytes tell.
        if name.lowercased().hasSuffix(".1pux") { return 4 }
        if name.lowercased().hasSuffix(".zip") { return 64 }
        return size > 0 && size <= byteLimit ? size : nil
    }

    /// Nil if nothing was found.
    public init?(of data: Data, name: String, passwords: PasswordPatterns) {
        let name = name.lowercased()
        if name.hasSuffix(".1pux") {
            guard data.starts(with: [0x50, 0x4B, 0x03, 0x04]) else { return nil }
            self.init(export: .onePassword)
            return
        }
        if name.hasSuffix(".zip") {
            guard let export: Export = LoginImport.isProtonPassArchive(data) ? .protonPass
                : LoginImport.isDashlaneArchive(data) ? .dashlane : nil
            else { return nil }
            self.init(export: export)
            return
        }
        guard let text = Self.text(data) else { return nil }
        self.init(export: Self.export(text, name: name), vaultPasswords: passwords.count(in: text),
                  settings: Self.isSettings(name) ? Self.secrets(inSettings: text) : 0)
        if self == FileSecrets() { return nil }
    }

    /// The text as UTF-8. Nil for other files: they have a zero byte near the start.
    private static func text(_ data: Data) -> Data? {
        for (mark, encoding) in [([0xFF, 0xFE], String.Encoding.utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian)] as [([UInt8], String.Encoding)]
        where data.starts(with: mark) {
            return String(data: data.dropFirst(2), encoding: encoding).map { Data($0.utf8) }
        }
        return data.prefix(8192).contains(0) ? nil : data
    }

    private static func export(_ text: Data, name: String) -> Export? {
        if LoginImport.startsAsJSON(text) {
            if LoginImport.isOnePif(text) { return .onePassword }
            guard text.range(of: Data("\"encrypted\"".utf8)) != nil || text.range(of: Data("\"vaults\"".utf8)) != nil,
                  let root = (try? JSONSerialization.jsonObject(with: text)) as? [String: Any]
            else { return nil }
            if LoginImport.isProtonPass(root) { return (try? LoginImport(protonPass: root)) == nil ? nil : .protonPass }
            guard (root["encrypted"] as? NSNumber)?.boolValue == false, (root["items"] as? [Any])?.isEmpty == false
            else { return nil }
            return .bitwarden
        }
        if text.prefix(300).range(of: Data("<KeePassFile".utf8)) != nil { return .keePass }
        if name.hasSuffix(".1pif") { return LoginImport.isOnePif(text) ? .onePassword : nil }
        // The names of the columns are looked at first: most files are no tables, and some are long.
        let end = text.prefix(4096).firstIndex { $0 == 0x0A || $0 == 0x0D } ?? text.prefix(4096).endIndex
        let first = String(decoding: text[..<end], as: UTF8.self)
        guard name.hasSuffix(".csv") || first.localizedCaseInsensitiveContains("password"), first.contains(where: { ",;\t".contains($0) }),
              let table = try? CSVTable(text)
        else { return nil }
        // Any table can have the two or three columns of Dashlane's secure notes.
        if let file = DashlaneFile(columns: table.columns), file != .secureNotes { return .dashlane }
        guard table.namesAreKnown, let column = ColumnAssignment(suggestedFor: table.columns).uses.firstIndex(of: .field(.password))
        else { return nil }
        let rows = table.records.count { $0.cells.indices.contains(column) && !$0.cells[column].isEmpty }
        return rows > 0 ? .table(app: table.source?.name, rows: rows) : nil
    }

    // MARK: .env

    private static func isSettings(_ name: String) -> Bool { name == ".env" || name.hasPrefix(".env.") || name.hasSuffix(".env") }

    private static func secrets(inSettings text: Data) -> Int {
        String(decoding: text, as: UTF8.self).split(whereSeparator: \.isNewline).count { line in
            var line = line.drop(while: \.isWhitespace)
            if line.hasPrefix("export ") { line = line.dropFirst(7) }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { return false }
            let key = line[..<equals].uppercased()
            guard ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "APIKEY", "PRIVATE_KEY", "ACCESS_KEY"].contains(where: key.contains)
            else { return false }
            return isValue(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"'"))))
        }
    }

    /// Not one that stands for a value to fill in, or for one that is elsewhere.
    private static func isValue(_ value: String) -> Bool {
        let plain = value.lowercased()
        return plain.count >= 6 && !["$", "<", "{", "your", "change", "xxx", "***", "...", "example", "todo", "placeholder"].contains(where: plain.hasPrefix)
    }
}
