import CryptoKit
import Foundation
@testable import VaultCore

/// The files in `Tests/KeePass`, and ones written here, which can also lie. All data is made up.
///
/// KeePassXC 2.8.0 saved the files: `full-…` all hold the same logins, each encrypted another way, and `small`, `keyfile`
/// and `both` the same single one. Only `tiny-41` and `full-41` were saved by KDBXKit, with its dates corrected:
/// KeePassXC writes version 4.1 for few files.
enum KeePassFiles {
    static let fullPassword = "mật-khẩu thử 1"

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "KeePass/\(name)"))
    }

    static func open(_ data: Data, password: String, keyFile: KeePassKeyFile? = nil) throws -> LoginImport {
        try KeePassFile(data).logins(password: password, keyFile: keyFile, CancellationFlag())
    }

    /// The logins of a file with these groups and entries.
    static func logins(root: String, meta: String = "") throws -> LoginImport {
        try open(file(xml(root: root, meta: meta)), password: "pw")
    }

    static func xml(root: String, meta: String = "") -> String {
        "<KeePassFile><Meta>\(meta)</Meta><Root><Group><UUID>\(id(0))</UUID><Name>Root</Name>\(root)</Group></Root></KeePassFile>"
    }

    /// The ID of entry or group `number`, as the XML has it and as references have it.
    static func id(_ number: Int) -> String { Data(idBytes(number)).base64EncodedString() }
    static func reference(_ number: Int) -> String { idBytes(number).map { String(format: "%02X", $0) }.joined() }
    private static func idBytes(_ number: Int) -> [UInt8] { Array(repeating: 0xA0, count: 14) + [UInt8(number >> 8), UInt8(number & 255)] }

    static func entry(_ number: Int, _ fields: [(String, String)], more: String = "") -> String {
        let strings = fields.map { "<String><Key>\($0.0)</Key><Value>\($0.1)</Value></String>" }.joined()
        return "<Entry><UUID>\(id(number))</UUID>\(strings)\(more)</Entry>"
    }

    static func group(_ number: Int, _ name: String, _ content: String) -> String {
        "<Group><UUID>\(id(number))</UUID><Name>\(name)</Name>\(content)</Group>"
    }

    // MARK: A writer of version 4

    struct Argon2 {
        var memory: UInt64 = 8192, passes: UInt64 = 1, lanes: UInt32 = 1
    }

    /// A file whose values are not protected a second time. Everything in the header can be given.
    static func file(_ xml: String, kdf: Argon2 = .init(), rounds: UInt64? = nil, packed: Data? = nil, inner: [UInt8]? = nil,
                     cipherID: [UInt8] = chaCha20, kdfID: [UInt8]? = nil, version: [UInt8] = [1, 0, 4, 0],
                     password: String = "pw", blockSize: Int = .max, moreKDFBytes: Int = 0) throws -> Data {
        let seed = [UInt8](repeating: 7, count: 32), nonce = [UInt8](repeating: 9, count: 12)
        func field(_ id: UInt8, _ value: [UInt8]) -> [UInt8] { [id] + little(UInt64(value.count), 4) + value }
        func named(_ type: UInt8, _ name: String, _ value: [UInt8]) -> [UInt8] {
            [type] + little(UInt64(name.utf8.count), 4) + name.utf8 + little(UInt64(value.count), 4) + value
        }
        var parameters: [UInt8] = [0, 1]
        if let rounds {
            parameters += named(0x42, "$UUID", kdfID ?? aesKDF) + named(0x05, "R", little(rounds, 8)) + named(0x42, "S", seed)
        } else {
            parameters += named(0x42, "$UUID", kdfID ?? argon2id) + named(0x04, "V", little(0x13, 4)) + named(0x42, "S", seed)
                + named(0x05, "M", little(kdf.memory, 8)) + named(0x05, "I", little(kdf.passes, 8)) + named(0x04, "P", little(UInt64(kdf.lanes), 4))
        }
        if moreKDFBytes > 0 { parameters += named(0x42, "More", [UInt8](repeating: 0, count: moreKDFBytes)) }
        parameters.append(0)
        var file = Data([0x03, 0xD9, 0xA2, 0x9A, 0x67, 0xFB, 0x4B, 0xB5] + version)
        file.append(contentsOf: field(2, cipherID) + field(3, little(packed == nil ? 0 : 1, 4)) + field(4, seed)
            + field(7, nonce) + field(11, parameters) + field(0, []))

        // Only a file that is meant to open gets real keys.
        let composite = Array(SHA256.hash(data: Data(SHA256.hash(data: Data(password.utf8)))))
        let setting = rounds.map { KeePassKDF.aes(seed: seed, rounds: $0) }
            ?? .argon2(isArgon2id: true, version: 0x13, salt: seed, memoryKiB: kdf.memory / 1024, passes: kdf.passes, lanes: kdf.lanes)
        let isReal = (8192...1 << 20).contains(kdf.memory) && kdf.passes == 1 && kdf.lanes == 1 && rounds ?? 0 < 100_000
        let transformed = isReal ? try setting.derive(from: composite, CancellationFlag()) : composite
        let base = Array(SHA512.hash(data: seed + transformed + [1]))
        func hmac(_ number: UInt64, _ data: [UInt8]) -> [UInt8] {
            Array(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: SHA512.hash(data: little(number, 8) + base))))
        }
        let header = Array(file)
        file.append(contentsOf: SHA256.hash(data: header))
        file.append(contentsOf: hmac(.max, header))
        var content = packed.map(Array.init) ?? (inner ?? innerHeader) + Array(xml.utf8)
        var cipher = StreamCipher(.chaCha20, key: Array(SHA256.hash(data: seed + transformed)), nonce: nonce)
        cipher.apply(to: &content)
        let blocks = stride(from: 0, to: content.count, by: min(blockSize, max(content.count, 1))).map {
            Array(content[$0..<min($0 + min(blockSize, content.count), content.count)])
        }
        for (number, block) in (blocks + [[]]).enumerated() {
            let sized = little(UInt64(block.count), 4) + block
            file.append(contentsOf: hmac(UInt64(number), little(UInt64(number), 8) + sized) + sized)
        }
        return file
    }

    /// What stands before the XML: how its values are protected.
    static let innerHeader: [UInt8] = [1, 4, 0, 0, 0, 3, 0, 0, 0] + [2, 64, 0, 0, 0] + [UInt8](repeating: 5, count: 64) + [0, 0, 0, 0, 0]

    static let chaCha20: [UInt8] = [0xD6, 0x03, 0x8A, 0x2B, 0x8B, 0x6F, 0x4C, 0xB5, 0xA5, 0x24, 0x33, 0x9A, 0x31, 0xDB, 0xB5, 0x9A]
    static let twofish: [UInt8] = [0xAD, 0x68, 0xF2, 0x9F, 0x57, 0x6F, 0x4B, 0xB9, 0xA3, 0x6A, 0xD4, 0x7A, 0xF9, 0x65, 0x34, 0x6C]
    static let argon2id: [UInt8] = [0x9E, 0x29, 0x8B, 0x19, 0x56, 0xDB, 0x47, 0x73, 0xB2, 0x3D, 0xFC, 0x3E, 0xC6, 0xF0, 0xA1, 0xE6]
    static let aesKDF: [UInt8] = [0xC9, 0xD9, 0xF3, 0x9A, 0x62, 0x8A, 0x44, 0x60, 0xBF, 0x74, 0x0D, 0x08, 0xC1, 0x8A, 0x4F, 0xEA]

    static func little(_ number: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: number >> (8 * UInt64($0))) }
    }
}
