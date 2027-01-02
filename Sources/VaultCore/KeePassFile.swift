import CryptoKit
import Foundation

/// Why a KeePass file is not opened. None of these holds anything that stands in the file.
public enum KeePassFileError: Error, Equatable, Sendable {
    /// Damaged or cut short, or not a KeePass file at all.
    case damaged
    /// The password or the key file is not the one of the file.
    case wrongKey
    /// A file of KeePass 1, which has another format.
    case keePass1
    /// A version of the format that is not read.
    case version(major: Int, minor: Int)
    /// A way to encrypt that is not read.
    case twofish, unknownCipher, unknownKeyDerivation, unknownProtection
    /// The header asks for more memory or time than any KeePass program sets.
    case tooCostly
    case tooLarge, tooManyEntries, tooDeep
    /// More text in groups and tags, more earlier versions, fields or attached files than an import takes.
    case tooManyParts
    /// An XML key file whose key is not what its checksum says, or is none.
    case damagedKeyFile
    case keyFileTooLarge
}

/// The file a KeePass file can need besides its password, or instead of it. Holds only the key that it stands for.
public struct KeePassKeyFile: Sendable {
    /// Any file can be a key file; this is far over what one is made with.
    public static let maxBytes = 64 << 20

    let key: [UInt8]

    public init(_ data: Data) throws(KeePassFileError) {
        guard data.count <= Self.maxBytes else { throw .keyFileTooLarge }
        if let xml = KeyFileXML(data) {
            key = try xml.key()
        } else if data.count == 32 {
            key = Array(data)
        } else if data.count == 64, let bytes = Self.bytes(hex: data) {
            key = bytes
        } else {
            key = Array(SHA256.hash(data: data))
        }
    }

    fileprivate static func bytes(hex: some Collection<UInt8>) -> [UInt8]? {
        var digits: [UInt8] = []
        for byte in hex {
            guard byte < 0x80, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { return nil }
            digits.append(UInt8(digit))
        }
        guard digits.count % 2 == 0 else { return nil }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }
}

/// The XML form of a key file. Nil for any other file.
private final class KeyFileXML: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private var version = "", data = "", checksum: String?

    init?(_ file: Data) {
        super.init()
        // None is near as long, and a picture need not be looked at as XML.
        guard file.count < 1 << 16 else { return nil }
        let parser = XMLParser(data: file)
        parser.delegate = self
        guard parser.parse(), isKeyFile else { return nil }
    }

    private var isKeyFile = false

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        if path.isEmpty { isKeyFile = name == "KeyFile" }
        path.append(name)
        if path == ["KeyFile", "Key", "Data"] { checksum = attributes["Hash"] }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        path.removeLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path == ["KeyFile", "Meta", "Version"] { version += string }
        if path == ["KeyFile", "Key", "Data"] { data += string }
    }

    func key() throws(KeePassFileError) -> [UInt8] {
        let text = data.filter { !$0.isWhitespace }
        switch version.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2) {
        case "1.":
            guard let key = Data(base64Encoded: text), key.count == 32 else { throw .damagedKeyFile }
            return Array(key)
        case "2.":
            guard let key = KeePassKeyFile.bytes(hex: text.utf8), key.count == 32,
                  let checksum, KeePassKeyFile.bytes(hex: checksum.utf8) == Array(SHA256.hash(data: key).prefix(4))
            else { throw .damagedKeyFile }
            return key
        default: throw .damagedKeyFile
        }
    }
}

/// A KeePass file (KDBX 4.0, 4.1 or 3.1) that is not open yet. Its header has been read: what cannot be opened with any
/// password is refused before one is asked for.
public struct KeePassFile: Sendable {
    /// Far over what a database with attached files has.
    public static let maxBytes = 256 << 20
    /// What is in the file can be a thousand times its size once unpacked.
    static let maxUnpackedBytes = 512 << 20
    /// The list that describes the key derivation has a few hundred bytes.
    private static let maxKDFBytes = 16 << 10
    /// KeePass programs write pieces of 1 MB.
    static let maxBlocks = 65_536
    /// Inside the encrypted data: two that say how values are protected, and one for each attached file.
    static let maxInnerFields = 200_000

    /// How the header names what it uses.
    static let chaCha20: [UInt8] = [0xD6, 0x03, 0x8A, 0x2B, 0x8B, 0x6F, 0x4C, 0xB5, 0xA5, 0x24, 0x33, 0x9A, 0x31, 0xDB, 0xB5, 0x9A]
    static let argon2id: [UInt8] = [0x9E, 0x29, 0x8B, 0x19, 0x56, 0xDB, 0x47, 0x73, 0xB2, 0x3D, 0xFC, 0x3E, 0xC6, 0xF0, 0xA1, 0xE6]

    private enum Cipher { case aes, chaCha20 }

    private let data: Data
    private var cipher = Cipher.aes, kdf: KeePassKDF
    private var masterSeed: [UInt8] = [], iv: [UInt8] = []
    private var isPacked = false
    /// Where the header ends, which the file checks by its hash.
    private var headerEnd = 0
    /// The pieces of the encrypted data, with their checksums. Empty for 3.1.
    private var blocks: [(hmac: Range<Int>, data: Range<Int>)] = []
    /// What only version 3.1 has in its header.
    private var legacy: (streamKey: [UInt8], start: [UInt8], stream: UInt32)?

    /// Whether the first bytes of a file are those of KeePass, of any version.
    public static func isKeePass(_ head: Data) -> Bool { head.starts(with: [0x03, 0xD9, 0xA2, 0x9A]) }

    public init(_ data: Data) throws(KeePassFileError) {
        guard data.count <= Self.maxBytes else { throw .tooLarge }
        self.data = data
        var reader = ByteReader(data)
        guard Self.isKeePass(data) else { throw .damaged }
        try reader.skip(4)
        switch try reader.number(4) {
        case 0xB54B_FB67: break
        case 0xB54B_FB65: throw .keePass1
        case 0xB54B_FB66: throw .version(major: 2, minor: 0)
        default: throw .damaged
        }
        let minor = Int(try reader.number(2)), major = Int(try reader.number(2))
        guard (major, minor) == (3, 1) || (major, minor) == (4, 0) || (major, minor) == (4, 1) else {
            throw .version(major: major, minor: minor)
        }
        let fields = try Self.headerFields(&reader, lengthBytes: major == 3 ? 2 : 4)
        headerEnd = reader.position
        // Before anything in it is believed: a damaged header must not be taken for one of another program. Version 3.1
        // has its hash inside the encrypted data.
        if major == 4 {
            guard Data(SHA256.hash(data: data.prefix(headerEnd))) == (try reader.bytes(32)) else { throw .damaged }
        }

        func field(_ id: UInt8, _ count: Int) throws(KeePassFileError) -> [UInt8] {
            guard let value = fields[id], value.count == count else { throw .damaged }
            return Array(value)
        }
        func number(_ id: UInt8, _ count: Int) throws(KeePassFileError) -> UInt64 {
            var reader = ByteReader(Data(try field(id, count)))
            return try reader.number(count)
        }
        switch try field(2, 16) {
        case [0x31, 0xC1, 0xF2, 0xE6, 0xBF, 0x71, 0x43, 0x50, 0xBE, 0x58, 0x05, 0x21, 0x6A, 0xFC, 0x5A, 0xFF]: cipher = .aes
        case Self.chaCha20: cipher = .chaCha20
        case [0xAD, 0x68, 0xF2, 0x9F, 0x57, 0x6F, 0x4B, 0xB9, 0xA3, 0x6A, 0xD4, 0x7A, 0xF9, 0x65, 0x34, 0x6C]: throw .twofish
        default: throw .unknownCipher
        }
        switch try number(3, 4) {
        case 0: isPacked = false
        case 1: isPacked = true
        default: throw .damaged
        }
        masterSeed = try field(4, 32)
        iv = try field(7, cipher == .aes ? 16 : 12)
        if major == 3 {
            kdf = .aes(seed: try field(5, 32), rounds: try number(6, 8))
            legacy = (try field(8, 32), try field(9, 32), UInt32(try number(10, 4)))
            guard legacy?.stream == 2 else { throw .unknownProtection }
            // The start of the data, and at least one block.
            guard data.count - headerEnd >= 48, (data.count - headerEnd) % 16 == 0 || cipher == .chaCha20 else { throw .damaged }
        } else {
            guard let parameters = fields[11], parameters.count <= Self.maxKDFBytes else { throw .damaged }
            kdf = try Self.kdf(parameters)
            try reader.skip(32)
            // Walked now, so that a file cut short is told from one with another password.
            while true {
                let hmac = reader.position..<reader.position + 32
                try reader.skip(32)
                let count = Int(try reader.number(4))
                guard count <= Int(Int32.max) else { throw .damaged }
                guard blocks.count < Self.maxBlocks else { throw .tooManyParts }
                blocks.append((hmac, reader.position..<reader.position + count))
                try reader.skip(count)
                if count == 0 { break }
            }
        }
        guard kdf.isWithinLimits else { throw .tooCostly }
    }

    private static func headerFields(_ reader: inout ByteReader, lengthBytes: Int) throws(KeePassFileError) -> [UInt8: Data] {
        var fields: [UInt8: Data] = [:]
        while true {
            let id = UInt8(try reader.number(1))
            let value = try reader.bytes(Int(try reader.number(lengthBytes)))
            if id == 0 { return fields }
            guard fields.updateValue(value, forKey: id) == nil else { throw .damaged }
        }
    }

    /// The key derivation that a file of version 4 describes in its list of named values.
    private static func kdf(_ data: Data) throws(KeePassFileError) -> KeePassKDF {
        var reader = ByteReader(data), values: [String: (type: UInt64, value: Data)] = [:]
        guard try reader.number(2) >> 8 == 1 else { throw .unknownKeyDerivation }
        while true {
            let type = try reader.number(1)
            if type == 0 { break }
            let name = String(decoding: try reader.bytes(Int(try reader.number(4))), as: UTF8.self)
            values[name] = (type, try reader.bytes(Int(try reader.number(4))))
        }
        func bytes(_ name: String) throws(KeePassFileError) -> [UInt8] {
            guard let value = values[name], value.type == 0x42 else { throw .damaged }
            return Array(value.value)
        }
        func number(_ name: String, _ count: Int) throws(KeePassFileError) -> UInt64 {
            guard let value = values[name], value.type == (count == 4 ? 0x04 : 0x05), value.value.count == count else { throw .damaged }
            var reader = ByteReader(value.value)
            return try reader.number(count)
        }
        let isArgon2id: Bool
        switch try bytes("$UUID") {
        case [0xC9, 0xD9, 0xF3, 0x9A, 0x62, 0x8A, 0x44, 0x60, 0xBF, 0x74, 0x0D, 0x08, 0xC1, 0x8A, 0x4F, 0xEA]:
            let seed = try bytes("S")
            guard seed.count == 32 else { throw .damaged }
            return .aes(seed: seed, rounds: try number("R", 8))
        case [0xEF, 0x63, 0x6D, 0xDF, 0x8C, 0x29, 0x44, 0x4B, 0x91, 0xF7, 0xA9, 0xA4, 0x03, 0xE3, 0x0A, 0x0C]: isArgon2id = false
        case Self.argon2id: isArgon2id = true
        default: throw .unknownKeyDerivation
        }
        // A secret or data of its own, which no KeePass program sets.
        guard values["K"]?.value.isEmpty ?? true, values["A"]?.value.isEmpty ?? true else { throw .unknownKeyDerivation }
        let version = UInt32(try number("V", 4)), salt = try bytes("S")
        guard version == 0x10 || version == 0x13 else { throw .unknownKeyDerivation }
        let memory = try number("M", 8) / 1024, passes = try number("I", 8), lanes = UInt32(try number("P", 4))
        // What Argon2 itself needs at least.
        guard passes >= 1, lanes >= 1, memory >= 8 * UInt64(lanes), salt.count >= 8 else { throw .damaged }
        guard salt.count <= KeePassKDF.maxSaltBytes else { throw .tooCostly }
        return .argon2(isArgon2id: isArgon2id, version: version, salt: salt, memoryKiB: memory, passes: passes, lanes: lanes)
    }

    /// Opens the file and reads what it holds. Takes as long as the file wants its key to take, often a second: not for
    /// the main thread. Throws `KeePassFileError`, or `CancellationError` soon after `cancellation` is raised.
    public func logins(password: String, keyFile: KeePassKeyFile?, _ cancellation: CancellationFlag) throws -> LoginImport {
        try LoginImport(keePass: contents(password: password, keyFile: keyFile, cancellation), cancellation)
    }

    func contents(password: String, keyFile: KeePassKeyFile?, _ cancellation: CancellationFlag) throws -> KeePassContents {
        // As typed, and then composed: a Mac and the program that made the file can write "ậ" in two ways.
        var typed = Array(password.utf8), composed = Array(password.precomposedStringWithCanonicalMapping.utf8)
        defer { typed.wipe(); composed.wipe() }
        do {
            return try contents(password: typed, keyFile: keyFile, cancellation)
        } catch KeePassFileError.wrongKey where composed != typed {
            return try contents(password: composed, keyFile: keyFile, cancellation)
        }
    }

    private func contents(password: [UInt8], keyFile: KeePassKeyFile?, _ cancellation: CancellationFlag) throws -> KeePassContents {
        // With a key file, no password and an empty one are not the same, and an empty one is hardly ever meant.
        var parts = password.isEmpty && keyFile != nil ? [] : Array(SHA256.hash(data: password))
        parts += keyFile?.key ?? []
        var composite = Array(SHA256.hash(data: parts))
        var transformed = try kdf.derive(from: composite, cancellation)
        var secret = masterSeed + transformed
        defer { parts.wipe(); composite.wipe(); transformed.wipe(); secret.wipe() }
        var cipherKey = Array(SHA256.hash(data: secret))
        defer { cipherKey.wipe() }
        var plain = try legacy == nil ? openedBlocks(secret: secret, cipherKey: cipherKey, cancellation)
            : openedLegacy(cipherKey: cipherKey, cancellation)
        defer { plain.wipe() }
        if isPacked { return try read(GZip.unpack(plain, limit: Self.maxUnpackedBytes, cancellation), cancellation) }
        let content = SecretBytes(capacity: plain.count)
        content.append(plain)
        return try read(content.data, cancellation)
    }

    /// The data of version 4, each piece checked before anything is decrypted.
    private func openedBlocks(secret: [UInt8], cipherKey: [UInt8], _ cancellation: CancellationFlag) throws -> [UInt8] {
        var base = Array(SHA512.hash(data: secret + [1]))
        defer { base.wipe() }
        func little(_ number: UInt64, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: number >> (8 * UInt64($0))) }
        }
        func isGenuine(_ hmac: Range<Int>, _ number: UInt64, _ parts: [Data]) -> Bool {
            var check = HMAC<SHA256>(key: SymmetricKey(data: SHA512.hash(data: little(number, 8) + base)))
            for part in parts { check.update(data: part) }
            return Data(check.finalize()) == data[at: hmac]
        }
        // The first of the checks that need the key, so this is where a wrong password shows.
        guard isGenuine(headerEnd + 32..<headerEnd + 64, .max, [data[at: 0..<headerEnd]]) else { throw KeePassFileError.wrongKey }
        var sealed: [UInt8] = []
        sealed.reserveCapacity(blocks.reduce(0) { $0 + $1.data.count })
        for (number, block) in blocks.enumerated() {
            try cancellation.check()
            let content = data[at: block.data]
            guard isGenuine(block.hmac, UInt64(number),
                            [Data(little(UInt64(number), 8) + little(UInt64(content.count), 4)), content])
            else { throw KeePassFileError.damaged }
            sealed += content
        }
        guard var plain = try decrypted(sealed, key: cipherKey, cancellation), cipher != .aes || AES256CBC.removePadding(&plain) else {
            throw KeePassFileError.damaged
        }
        return plain
    }

    /// The data of version 3.1, which only tells by what comes out whether the key is right.
    private func openedLegacy(cipherKey: [UInt8], _ cancellation: CancellationFlag) throws -> [UInt8] {
        guard let legacy, var plain = try decrypted(Array(data[at: headerEnd..<data.count]), key: cipherKey, cancellation),
              plain.starts(with: legacy.start)
        else { throw KeePassFileError.wrongKey }
        defer { plain.wipe() }
        guard cipher != .aes || AES256CBC.removePadding(&plain) else { throw KeePassFileError.damaged }
        let bytes = SecretBytes(capacity: plain.count)
        bytes.append(plain)
        var reader = ByteReader(bytes.data), content: [UInt8] = []
        // So that it never moves and leaves a copy behind.
        content.reserveCapacity(plain.count)
        try reader.skip(legacy.start.count)
        var number: UInt64 = 0
        while true {
            try cancellation.check()
            guard try reader.number(4) == number else { throw KeePassFileError.damaged }
            let hash = try reader.bytes(32), block = try reader.bytes(Int(try reader.number(4)))
            if block.isEmpty {
                guard hash.allSatisfy({ $0 == 0 }) else { throw KeePassFileError.damaged }
                return content
            }
            guard Data(SHA256.hash(data: block)) == hash else { throw KeePassFileError.damaged }
            content += block
            number += 1
        }
    }

    private func decrypted(_ sealed: [UInt8], key: [UInt8], _ cancellation: CancellationFlag) throws -> [UInt8]? {
        switch cipher {
        case .aes: return AES256CBC.decrypt(sealed, count: sealed.count, key: key, iv: iv)
        case .chaCha20:
            var plain = sealed, cipher = StreamCipher(.chaCha20, key: key, nonce: iv)
            for start in stride(from: 0, to: plain.count, by: 1 << 20) {
                try cancellation.check()
                cipher.apply(to: &plain, in: start..<min(start + 1 << 20, plain.count))
            }
            return plain
        }
    }

    private func read(_ content: Data, _ cancellation: CancellationFlag) throws -> KeePassContents {
        if let legacy {
            return try KeePassXML.read(content, stream: Self.salsa20(legacy.streamKey),
                                       headerHash: Data(SHA256.hash(data: data.prefix(headerEnd))), cancellation)
        }
        var reader = ByteReader(content), stream: UInt64?, key: [UInt8] = [], fields = 0
        while true {
            try cancellation.check()
            fields += 1
            guard fields <= Self.maxInnerFields else { throw KeePassFileError.tooManyParts }
            let id = try reader.number(1), count = Int(try reader.number(4))
            switch id {
            case 1 where count == 4: stream = try reader.number(4)
            case 2:
                // It has 32 or 64 bytes.
                guard count <= 1024 else { throw KeePassFileError.damaged }
                key = Array(try reader.bytes(count))
            // Among others an attached file, which is not imported.
            default: try reader.skip(count)
            }
            if id == 0 { break }
        }
        defer { key.wipe() }
        let cipher: StreamCipher
        switch stream {
        case 2: cipher = Self.salsa20(key)
        case 3:
            let hash = Array(SHA512.hash(data: key))
            cipher = StreamCipher(.chaCha20, key: Array(hash[0..<32]), nonce: Array(hash[32..<44]))
        default: throw KeePassFileError.unknownProtection
        }
        return try KeePassXML.read(content[at: reader.position..<content.count], stream: cipher, headerHash: nil, cancellation)
    }

    private static func salsa20(_ key: [UInt8]) -> StreamCipher {
        StreamCipher(.salsa20, key: Array(SHA256.hash(data: key)), nonce: [0xE8, 0x30, 0x09, 0x4B, 0x97, 0x20, 0x5D, 0x2A])
    }
}

extension Data {
    /// The bytes at these places, counted from the first one whatever this is a part of.
    fileprivate subscript(at range: Range<Int>) -> Data { self[startIndex + range.lowerBound..<startIndex + range.upperBound] }
}

/// Reads numbers and bytes, lowest byte first, and never past the end.
private struct ByteReader {
    private let data: Data
    private(set) var position = 0

    init(_ data: Data) { self.data = data }

    mutating func skip(_ count: Int) throws(KeePassFileError) {
        guard count >= 0, count <= data.count - position else { throw .damaged }
        position += count
    }

    mutating func bytes(_ count: Int) throws(KeePassFileError) -> Data {
        try skip(count)
        return data[at: position - count..<position]
    }

    /// Of at most 8 bytes.
    mutating func number(_ count: Int) throws(KeePassFileError) -> UInt64 {
        try bytes(count).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}
