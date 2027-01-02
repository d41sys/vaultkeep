import CryptoKit
import Foundation

/// Writes items as a KeePass file (KDBX 4.0), which KeePass programs open with the password it is given.
/// `KeePassFile` reads it back.
public enum KeePassExport {
    /// How much work opening the file takes. Little enough memory for a phone that fills in passwords.
    struct Cost {
        var memoryKiB: UInt64 = 64 * 1024, passes: UInt64 = 10, lanes: UInt32 = 2
    }

    /// The group of what is in the archive.
    static let archive = "Archive"
    /// The data of an entry that says what it was here; other programs keep it and do not show it.
    static let markKey = "VaultKeep", favoriteMark = "favorite"
    /// What the values of a card are called in the file, and how an import finds them again.
    static let cardFields: [(title: String, id: String, path: KeyPath<CardDetails, String> & Sendable, isSecret: Bool)] = [
        ("Name on Card", "cardholder", \.holder, false), ("Card Number", "ccnum", \.number, true),
        ("Expiry", "expiry", \.expiry, false), ("Security Code", "cvv", \.code, true), ("PIN", "pin", \.pin, true),
    ]

    /// Takes about a second: not for the main thread. Throws `CancellationError` soon after `cancellation` is raised.
    public static func data(_ items: [Credential], password: String, _ cancellation: CancellationFlag) throws -> Data {
        try data(items, password: password, cost: Cost(), cancellation)
    }

    /// Opens what was written, which fails where VaultKeep could not import it.
    public static func check(_ file: Data, password: String, _ cancellation: CancellationFlag) throws {
        _ = try KeePassFile(file).logins(password: password, keyFile: nil, cancellation)
    }

    static func data(_ items: [Credential], password: String, cost: Cost, _ cancellation: CancellationFlag) throws -> Data {
        let salt = Array(randomBytes(32)), masterSeed = Array(randomBytes(32)), nonce = Array(randomBytes(12))
        var file = header(salt: salt, cost: cost, masterSeed: masterSeed, nonce: nonce)

        let kdf = KeePassKDF.argon2(isArgon2id: true, version: 0x13, salt: salt, memoryKiB: cost.memoryKiB,
                                    passes: cost.passes, lanes: cost.lanes)
        // Composed: the same letter can be typed in two ways, and other programs take it as most keyboards write it.
        var typed = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var composite = Array(SHA256.hash(data: Array(SHA256.hash(data: typed))))
        var transformed = try kdf.derive(from: composite, cancellation)
        var secret = masterSeed + transformed
        var cipherKey = Array(SHA256.hash(data: secret)), macKey = Array(SHA512.hash(data: secret + [1]))
        defer {
            typed.wipe(); composite.wipe(); transformed.wipe(); secret.wipe(); cipherKey.wipe(); macKey.wipe()
        }
        func seal(_ number: UInt64, _ parts: [Data]) -> Data {
            var code = HMAC<SHA256>(key: SymmetricKey(data: SHA512.hash(data: little(number, 8) + macKey)))
            for part in parts { code.update(data: part) }
            return Data(code.finalize())
        }
        let hash = Data(SHA256.hash(data: file)), headerSeal = seal(.max, [file])
        file += hash + headerSeal

        var content = try content(items, cancellation), cipher = StreamCipher(.chaCha20, key: cipherKey, nonce: nonce)
        defer { content.wipe() }
        var number: UInt64 = 0
        for start in stride(from: 0, to: content.count, by: 1 << 20) {
            try cancellation.check()
            let range = start..<min(start + 1 << 20, content.count)
            cipher.apply(to: &content, in: range)
            append(Data(content[range]))
        }
        append(Data())
        return file

        /// A piece, with its checksum and length before it. An empty one ends the file.
        func append(_ piece: Data) {
            let count = Data(little(UInt64(piece.count), 4))
            file += seal(number, [Data(little(number, 8)) + count, piece]) + count + piece
            number += 1
        }
    }

    private static func little(_ number: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: number >> (8 * UInt64($0))) }
    }

    private static func header(salt: [UInt8], cost: Cost, masterSeed: [UInt8], nonce: [UInt8]) -> Data {
        var list = little(0x100, 2)
        func add(_ type: UInt8, _ name: String, _ value: [UInt8]) {
            list += [type] + little(UInt64(name.utf8.count), 4) + Array(name.utf8) + little(UInt64(value.count), 4) + value
        }
        add(0x42, "$UUID", KeePassFile.argon2id)
        add(0x42, "S", salt)
        add(0x05, "M", little(cost.memoryKiB * 1024, 8))
        add(0x05, "I", little(cost.passes, 8))
        add(0x04, "P", little(UInt64(cost.lanes), 4))
        add(0x04, "V", little(0x13, 4))
        list.append(0)

        var header = little(0x9AA2_D903, 4) + little(0xB54B_FB67, 4) + little(0x0004_0000, 4)
        for (id, value) in [(2, KeePassFile.chaCha20), (3, little(0, 4)), (4, masterSeed), (7, nonce), (11, list),
                            (0, Array("\r\n\r\n".utf8))] as [(UInt8, [UInt8])] {
            header += [id] + little(UInt64(value.count), 4) + value
        }
        return Data(header)
    }

    /// What is encrypted: how secret values are protected once more, and the XML. Its memory is never moved, which
    /// would leave copies behind.
    private static func content(_ items: [Credential], _ cancellation: CancellationFlag) throws -> [UInt8] {
        var key = Array(randomBytes(64)), hash = Array(SHA512.hash(data: key))
        defer { key.wipe(); hash.wipe() }
        var xml = KeePassXMLWriter(stream: StreamCipher(.chaCha20, key: Array(hash[0..<32]), nonce: Array(hash[32..<44])))
        xml.out.append([1] + little(4, 4) + little(3, 4))
        xml.out.append([2] + little(UInt64(key.count), 4) + key)
        xml.out.append([0] + little(0, 4))
        try xml.write(items, cancellation)
        return Array(xml.out.data)
    }
}

/// Writes the XML inside a KeePass file.
private struct KeePassXMLWriter {
    /// Protects the secret values, in the order they stand in.
    var stream: StreamCipher
    let out = SecretBytes(capacity: 1 << 16)

    mutating func write(_ items: [Credential], _ cancellation: CancellationFlag) throws {
        raw(#"<?xml version="1.0" encoding="utf-8" standalone="yes"?>"# + "\n<KeePassFile><Meta>")
        element("Generator", "VaultKeep")
        element("DatabaseName", "VaultKeep")
        // Programs keep 10 unless a file says otherwise, and drop the rest when they save it.
        element("HistoryMaxItems", String(Credential.historyLimit))
        raw("</Meta><Root><Group>")
        element("UUID", Self.id(UUID()))
        element("Name", "VaultKeep")
        for item in items where !item.archived.value { try entry(item, cancellation) }
        if items.contains(where: \.archived.value) {
            raw("<Group>")
            element("UUID", Self.id(UUID()))
            element("Name", KeePassExport.archive)
            for item in items where item.archived.value { try entry(item, cancellation) }
            raw("</Group>")
        }
        raw("</Group></Root></KeePassFile>")
    }

    private mutating func entry(_ item: Credential, _ cancellation: CancellationFlag) throws {
        try cancellation.check()
        raw("<Entry>")
        element("UUID", Self.id(item.id))
        // Programs end a tag at each of these.
        let tags = item.tags.value.map { tag in
            tag.split(whereSeparator: { $0 == ";" || $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
        }.filter { !$0.isEmpty }
        if !tags.isEmpty { element("Tags", tags.joined(separator: ";")) }
        time(item.lastModified)

        var used = KeePassContents.standardKeys, numbers: [String: Int] = [:]
        string("Title", item.title.value)
        string("UserName", item.username.value)
        string("Password", item.password.value, isSecret: true)
        let websites = item.urls.value.filter { !$0.isEmpty }
        string("URL", websites.first ?? "")
        string("Notes", item.notes.value, isSecret: item.kind == .note)
        for (index, website) in websites.dropFirst().enumerated() {
            string(index == 0 ? "KP2A_URL" : "KP2A_URL_\(index)", website)
        }
        if !item.totpSecret.value.isEmpty {
            used.insert("otp")
            string("otp", CSVExport.address(item.totpSecret.value, title: item.title.value), isSecret: true)
        }
        if let card = item.card?.details {
            for field in KeePassExport.cardFields where !card[keyPath: field.path].isEmpty {
                used.insert(field.title)
                string(field.title, card[keyPath: field.path], isSecret: field.isSecret)
            }
        }
        for field in item.customFields.value {
            var name = field.name.isEmpty ? LoginImport.unnamedField : field.name
            // To an import these mean something else.
            if ["KP2A_URL", "KPEX_PASSKEY_", "KPXC_PASSKEY_"].contains(where: name.hasPrefix) { name = "Field \(name)" }
            // An entry has one value for each name.
            let first = name
            var number = numbers[first] ?? 2
            while !used.insert(name).inserted {
                name = "\(first) \(number)"
                number += 1
            }
            numbers[first] = number
            string(name, field.value, isSecret: field.isSecret)
        }
        raw("<CustomData><Item>")
        element("Key", KeePassExport.markKey)
        element("Value", item.kind.rawValue + (item.favorite.value ? " \(KeePassExport.favoriteMark)" : ""))
        raw("</Item></CustomData>")
        if !item.passwordHistory.isEmpty {
            raw("<History>")
            // The oldest first, each from when it was set.
            for old in item.passwordHistory.sorted(by: { $0.stamp < $1.stamp }) {
                raw("<Entry>")
                element("UUID", Self.id(item.id))
                time(old.stamp)
                string("Title", item.title.value)
                string("Password", old.password, isSecret: true)
                raw("</Entry>")
            }
            raw("</History>")
        }
        raw("</Entry>")
    }

    private func raw(_ text: String) { out.append(Array(text.utf8)) }

    private func element(_ name: String, _ text: String) {
        raw("<\(name)>")
        escaped(text)
        raw("</\(name)>")
    }

    private func time(_ stamp: Stamp) {
        guard stamp.millis > 0 else { return }
        raw("<Times>")
        element("LastModificationTime", KeePassXML.time(stamp.date.timeIntervalSince1970))
        raw("</Times>")
    }

    private mutating func string(_ name: String, _ value: String, isSecret: Bool = false) {
        raw("<String>")
        element("Key", name)
        // Encoded, a value can also have the characters that XML has no way to write.
        if isSecret || !value.unicodeScalars.allSatisfy(Self.isAllowed) {
            var bytes = Array(value.utf8)
            stream.apply(to: &bytes)
            raw("<Value Protected=\"True\">")
            out.append(Data(bytes).base64EncodedData())
            raw("</Value>")
        } else {
            element("Value", value)
        }
        raw("</String>")
    }

    private func escaped(_ text: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars where Self.isAllowed(scalar) {
            switch scalar {
            case "&": bytes += "&amp;".utf8
            case "<": bytes += "&lt;".utf8
            case ">": bytes += "&gt;".utf8
            // A reader turns a bare one into a line feed.
            case "\r": bytes += "&#13;".utf8
            default: bytes += UTF8.encode(scalar)!
            }
        }
        out.append(bytes)
        bytes.wipe()
    }

    /// Whether XML 1.0 can have it.
    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xFFFD, 0x10000...: true
        default: false
        }
    }

    private static func id(_ id: UUID) -> String { withUnsafeBytes(of: id.uuid) { Data($0) }.base64EncodedString() }
}
