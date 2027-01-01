import CommonCrypto
import CryptoKit
import Foundation
import Testing
@testable import VaultCore
import zlib

@Suite struct KeePassCipherTests {
    private func bytes(_ hex: String) -> [UInt8] {
        let digits = hex.compactMap(\.hexDigitValue)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }

    /// RFC 8439, 2.4.2. Its stream starts with block 1.
    @Test func chaCha20() {
        var cipher = StreamCipher(.chaCha20, key: Array(0..<32), nonce: bytes("000000000000004a00000000"))
        var first = [UInt8](repeating: 0, count: 64)
        cipher.apply(to: &first)
        var text = Array("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        cipher.apply(to: &text)
        #expect(text == bytes("""
        6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b3571639d624e65152ab\
        8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365af90bbf74a35be6b40b8eedf2785e42874d
        """))
    }

    /// The first vector of set 1 for keys of 256 bits that the authors of Salsa20 sent to eSTREAM.
    @Test func salsa20() {
        var cipher = StreamCipher(.salsa20, key: [0x80] + [UInt8](repeating: 0, count: 31), nonce: [UInt8](repeating: 0, count: 8))
        var stream = [UInt8](repeating: 0, count: 64)
        cipher.apply(to: &stream)
        #expect(stream == bytes("""
        E3BE8FDD8BECA2E3EA8EF9475B29A6E7003951E1097A5C38D23B7A5FAD9F6844\
        B22C97559E2723C7CBBD3FE4FC8D9A0744652A83E72A9C461876AF4D7EF1A117
        """))
    }

    @Test(arguments: [StreamCipher.Algorithm.chaCha20, .salsa20])
    func aStreamInPiecesIsTheSame(_ algorithm: StreamCipher.Algorithm) {
        func cipher() -> StreamCipher { .init(algorithm, key: Array(0..<32), nonce: Array(0..<(algorithm == .chaCha20 ? 12 : 8))) }
        var whole = [UInt8](repeating: 0, count: 300), one = cipher(), other = cipher(), pieces: [UInt8] = []
        one.apply(to: &whole)
        for count in [1, 0, 62, 1, 65, 128, 43] {
            var piece = [UInt8](repeating: 0, count: count)
            other.apply(to: &piece)
            pieces += piece
        }
        #expect(pieces == whole)
    }

    /// More rounds than fit in one call of the cipher. The value is that of encrypting one block after the other.
    @Test func manyRoundsOfAESAreCountedRight() throws {
        let seed = [UInt8](repeating: 3, count: 32), key = Array(UInt8(0)..<32)
        var halves = key
        let rounds = 65_536 + 5
        for _ in 0..<rounds {
            let half = [UInt8](repeating: 0, count: 16)
            halves = [halves[0..<16], halves[16..<32]].flatMap { block in
                AES256.encrypt(Array(block), key: seed, iv: half)
            }
        }
        let derived = try KeePassKDF.aes(seed: seed, rounds: UInt64(rounds)).derive(from: key, CancellationFlag())
        #expect(derived == Array(SHA256.hash(data: halves)))
    }

    @Test(.timeLimit(.minutes(5)), arguments: [
        KeePassKDF.aes(seed: [UInt8](repeating: 1, count: 32), rounds: .max),
        .argon2(isArgon2id: false, version: 0x13, salt: [UInt8](repeating: 1, count: 32), memoryKiB: 1024, passes: 4_000_000_000, lanes: 2),
    ])
    func derivingEndsWhenCancelled(_ kdf: KeePassKDF) async {
        let flag = CancellationFlag()
        let work = Thread.detachedResult { try kdf.derive(from: [UInt8](repeating: 2, count: 32), flag) }
        try? await Task.sleep(for: .milliseconds(20))
        flag.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}

private enum AES256 {
    /// One block. CBC with an empty IV and one block is plain AES.
    static func encrypt(_ block: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16), written = 0
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, 32, iv, block, 16, &out, 16, &written)
        return out
    }
}

extension Thread {
    /// Not one of Swift's own threads, which work like this would use up.
    static func detachedResult<T: Sendable>(_ body: @escaping @Sendable () throws -> T) -> Task<T, any Error> {
        Task {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread { continuation.resume(with: Result { try body() }) }
            }
        }
    }
}

@Suite struct KeePassFileTests {
    private func error(_ body: () throws -> some Any) -> KeePassFileError? {
        do { _ = try body(); return nil } catch { return error as? KeePassFileError }
    }

    @Test func aKeyFileAloneOpensAFile() throws {
        let file = try KeePassFiles.data("keyfile.kdbx"), key = try KeePassKeyFile(KeePassFiles.data("only.keyx"))
        #expect(try KeePassFiles.open(file, password: "", keyFile: key).rowCount == 1)
        #expect(error { try KeePassFiles.open(file, password: "") } == .wrongKey)
        #expect(error { try KeePassFiles.open(file, password: "small", keyFile: key) } == .wrongKey)
    }

    @Test func aFileWithAnEmptyPasswordOpens() throws {
        let data = try KeePassFiles.file(KeePassFiles.xml(root: KeePassFiles.entry(1, [("Title", "One")])), password: "")
        #expect(try KeePassFiles.open(data, password: "").rows.count == 1)
        #expect(error { try KeePassFiles.open(data, password: "pw") } == .wrongKey)
    }

    @Test func aPasswordAndAKeyFileAreBothNeeded() throws {
        let file = try KeePassFiles.data("both.kdbx"), key = try KeePassKeyFile(KeePassFiles.data("both.keyx"))
        #expect(try KeePassFiles.open(file, password: "both", keyFile: key).rowCount == 1)
        #expect(error { try KeePassFiles.open(file, password: "both") } == .wrongKey)
        #expect(error { try KeePassFiles.open(file, password: "", keyFile: key) } == .wrongKey)
        #expect(error { try KeePassFiles.open(file, password: "both", keyFile: KeePassKeyFile(KeePassFiles.data("only.keyx"))) } == .wrongKey)
    }

    @Test(arguments: ["full-31", "full-41", "full-aes-argon2d"])
    func aWrongPasswordIsToldFromDamage(_ name: String) throws {
        let data = try KeePassFiles.data("\(name).kdbx")
        #expect(error { try KeePassFiles.open(data, password: "wrong") } == .wrongKey)
        #expect(error { try KeePassFiles.open(data, password: "") } == .wrongKey)
    }

    /// A Mac can hand over "ậ" as several characters, where the file was made with one.
    @Test func aPasswordTypedInAnotherSpellingOpensTheFile() throws {
        let typed = KeePassFiles.fullPassword.decomposedStringWithCanonicalMapping
        #expect(!typed.utf8.elementsEqual(KeePassFiles.fullPassword.utf8))
        #expect(try KeePassFiles.open(KeePassFiles.data("full-41.kdbx"), password: typed).rowCount == 12)
    }

    @Test func everyKindOfKeyFileGivesItsKey() throws {
        let key = Array(UInt8(0)..<32), base64 = Data(key).base64EncodedString()
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let hash = SHA256.hash(data: key).prefix(4).map { String(format: "%02X", $0) }.joined()
        func xml(_ version: String, _ data: String) -> Data {
            Data("<?xml version=\"1.0\"?><KeyFile><Meta><Version>\(version)</Version></Meta><Key>\(data)</Key></KeyFile>".utf8)
        }
        #expect(try KeePassKeyFile(Data(key)).key == key)
        #expect(try KeePassKeyFile(Data(hex.utf8)).key == key)
        #expect(try KeePassKeyFile(xml("1.00", "<Data>\(base64)</Data>")).key == key)
        #expect(try KeePassKeyFile(xml("2.0", "<Data Hash=\"\(hash)\">\n \(hex.prefix(32)) \(hex.suffix(32))\n</Data>")).key == key)
        for other in [Data(), Data("a photo".utf8), Data("<html></html>".utf8), Data(String(repeating: "z", count: 64).utf8)] {
            #expect(try KeePassKeyFile(other).key == Array(SHA256.hash(data: other)))
        }
        #expect(error { try KeePassKeyFile(xml("2.0", "<Data Hash=\"00000000\">\(hex)</Data>")) } == .damagedKeyFile)
        #expect(error { try KeePassKeyFile(xml("1.00", "<Data>AAAA</Data>")) } == .damagedKeyFile)
        #expect(error { try KeePassKeyFile(xml("3.0", "<Data>\(base64)</Data>")) } == .damagedKeyFile)
    }

    @Test(arguments: ["tiny-41", "small"]) func aFileCutShortIsDamaged(_ name: String) throws {
        let data = try KeePassFiles.data("\(name).kdbx")
        for count in 0..<data.count {
            // Version 3.1 says nowhere how long it is: cut by whole blocks it is only known to be damaged once it is
            // open. That takes a moment each time, so not every length is tried.
            guard let file = try? KeePassFile(data.prefix(count)) else { continue }
            #expect(name == "small" && count % 16 == data.count % 16, "\(count) bytes")
            guard count % 7 == 0 || count == data.count - 16 else { continue }
            #expect(error { try file.logins(password: "small", keyFile: nil, CancellationFlag()) } == .damaged, "\(count) bytes")
        }
    }

    /// Any byte: no flip may crash, hang or give another login than the file has.
    @Test func aFlippedByteIsNoticed() throws {
        let data = try KeePassFiles.data("tiny-41.kdbx")
        let headerEnd = try #require((0..<data.count - 32).first { Data(SHA256.hash(data: data.prefix($0))) == data[$0..<$0 + 32] })
        for index in data.indices {
            var flipped = data
            flipped[index] ^= 0x41
            let error = error { try KeePassFiles.open(flipped, password: "small") }
            // From the version on it is known to be damaged: an ID in the header is not taken for another one. Only the
            // check of the password cannot tell which of the two is wrong.
            if index < 12 {
                #expect(error != nil, "byte \(index)")
            } else {
                #expect(error == ((headerEnd + 32..<headerEnd + 64).contains(index) ? .wrongKey : .damaged), "byte \(index)")
            }
        }
    }

    @Test func aFlippedByteOfVersion31IsNoticed() throws {
        let data = try KeePassFiles.data("small.kdbx")
        // Each try takes as long as the file wants, so not every byte is tried.
        for index in Array(0..<12) + Array(stride(from: 12, to: data.count, by: 97)) {
            var flipped = data
            flipped[index] ^= 0x01
            #expect(error { try KeePassFiles.open(flipped, password: "small") } != nil, "byte \(index)")
        }
    }

    @Test func aHeaderThatAsksForTooMuchIsRefusedAtOnce() throws {
        func refusal(_ kdf: KeePassFiles.Argon2) throws -> KeePassFileError? {
            let data = try KeePassFiles.file("", kdf: kdf)
            return error { try KeePassFile(data) }
        }
        #expect(try refusal(.init(memory: 4 << 40)) == .tooCostly)
        #expect(try refusal(.init(memory: .max)) == .tooCostly)
        #expect(try refusal(.init(passes: 1 << 63)) == .tooCostly)
        #expect(try refusal(.init(memory: 1 << 31, passes: 33)) == .tooCostly)
        #expect(try refusal(.init(memory: 1 << 30, lanes: 257)) == .tooCostly)
        #expect(try refusal(.init(memory: 1024)) == .damaged)
        #expect(try refusal(.init(passes: 0)) == .damaged)
        #expect(try refusal(.init(lanes: 0)) == .damaged)
        #expect(try refusal(.init(lanes: .max)) == .damaged)
        #expect(try error { try KeePassFile(KeePassFiles.file("", rounds: 1 << 63)) } == .tooCostly)
    }

    @Test func whatIsNotReadIsRefusedByItsName() throws {
        func refusal(_ data: Data) -> KeePassFileError? { error { try KeePassFile(data) } }
        #expect(try refusal(KeePassFiles.file("", cipherID: KeePassFiles.twofish)) == .twofish)
        #expect(try refusal(KeePassFiles.file("", cipherID: [UInt8](repeating: 1, count: 16))) == .unknownCipher)
        #expect(try refusal(KeePassFiles.file("", kdfID: [UInt8](repeating: 1, count: 16))) == .unknownKeyDerivation)
        #expect(try refusal(KeePassFiles.file("", version: [0, 0, 5, 0])) == .version(major: 5, minor: 0))
        #expect(refusal(Data([0x03, 0xD9, 0xA2, 0x9A, 0x65, 0xFB, 0x4B, 0xB5, 4, 0, 3, 0])) == .keePass1)
        #expect(refusal(Data("url,username".utf8)) == .damaged)
    }

    @Test func aFileThatUnpacksWithoutEndIsRefused() throws {
        // 600 MB of zeros, in the size of a picture.
        let packed = try gzip(megabytes: 600)
        #expect(packed.count < 1 << 20)
        let file = try KeePassFiles.file("", packed: packed)
        #expect(error { try KeePassFiles.open(file, password: "pw") } == .tooLarge)
        let cut = try KeePassFiles.file("", packed: packed.prefix(packed.count / 1000))
        #expect(error { try KeePassFiles.open(cut, password: "pw") } == .damaged)
    }

    private func gzip(megabytes: Int) throws -> Data {
        var stream = z_stream(), out = [UInt8](repeating: 0, count: 1 << 20), zeros = [UInt8](repeating: 0, count: 1 << 20)
        try #require(deflateInit2_(&stream, 9, Z_DEFLATED, 31, 9, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { deflateEnd(&stream) }
        return zeros.withUnsafeMutableBufferPointer { zeros in
            out.withUnsafeMutableBufferPointer { out in
                (stream.next_out, stream.avail_out) = (out.baseAddress, UInt32(out.count))
                for index in 0..<megabytes {
                    (stream.next_in, stream.avail_in) = (zeros.baseAddress, UInt32(zeros.count))
                    deflate(&stream, index == megabytes - 1 ? Z_FINISH : Z_NO_FLUSH)
                }
                return Data(out[0..<Int(stream.total_out)])
            }
        }
    }

    @Test func groupsWithoutEndAreRefused() throws {
        let open = String(repeating: "<Group>", count: 100_000), close = String(repeating: "</Group>", count: 100_000)
        #expect(error { try KeePassFiles.logins(root: open + close) } == .tooDeep)
        #expect(error { try KeePassFiles.logins(root: open) } == .tooDeep)
        #expect(error { try KeePassFiles.logins(root: String(repeating: "<Entry/>", count: LoginImport.rowLimit + 1)) } == .tooManyEntries)
        #expect(error { try KeePassFiles.logins(root: String(repeating: "<Group/>", count: LoginImport.rowLimit + 1)) } == .tooManyEntries)
    }

    @Test(arguments: [
        "<!DOCTYPE a [<!ENTITY x \"y\">]><KeePassFile><Root><Group><Name>&x;</Name></Group></Root></KeePassFile>",
        "", "no XML", "<KeePassFile><Root><Group>", "<KeePassFile></KeePassFile>",
        "<KeePassFile><Root><Group><Entry><String><Key>Password</Key><Value>a<b/>c</Value></String></Entry></Group></Root></KeePassFile>",
        "<KeePassFile><Root><Group><Entry><String><Key>Password</Key><Value Protected=\"True\">?</Value></String></Entry></Group></Root></KeePassFile>",
    ])
    func xmlThatNoKeePassProgramWritesIsDamaged(_ xml: String) throws {
        let data = try KeePassFiles.file(xml)
        #expect(error { try KeePassFiles.open(data, password: "pw") } == .damaged)
    }

    /// The checksums are right, so that what is behind them is read. Every run changes the same bytes.
    @Test func changedBytesInAForgedFileDoNotCrash() throws {
        var random = UInt64(1)
        func next(_ limit: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(random >> 33) % limit
        }
        let entry = KeePassFiles.entry(1, [("Title", "One {REF:T@I:\(KeePassFiles.reference(1))}"), ("otp", "key=ABCD&amp;size=8")],
                                       more: "<String><Key>Password</Key><Value Protected=\"True\">AAAA</Value></String><History><Entry/></History>")
        let whole = KeePassFiles.innerHeader + Array(KeePassFiles.xml(root: KeePassFiles.group(2, "Home", entry)).utf8)
        for _ in 0..<1500 {
            var content = whole
            for _ in 0...next(3) { content[next(3) == 0 ? next(90) : next(content.count)] = UInt8(next(256)) }
            _ = try? KeePassFiles.open(KeePassFiles.file("", inner: content), password: "pw")
        }

        let file = try KeePassFiles.data("tiny-41.kdbx")
        let end = try #require((0..<file.count - 32).first { Data(SHA256.hash(data: file.prefix($0))) == file[$0..<$0 + 32] })
        for index in 0..<end {
            for value in [0, 1, 0x7F, 0x80, 0xFF, next(256)] {
                var forged = file
                forged[index] = UInt8(value)
                forged.replaceSubrange(end..<end + 32, with: Data(SHA256.hash(data: forged.prefix(end))))
                _ = try? KeePassFile(forged)
            }
        }
    }

    @Test func noOtherFileIsReadForAnEntity() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appending(path: "other.txt")
        try Data("from another file".utf8).write(to: other)
        let data = try KeePassFiles.file("<!DOCTYPE a [<!ENTITY x SYSTEM \"\(other.absoluteString)\">]>"
            + KeePassFiles.xml(root: KeePassFiles.entry(1, [("Title", "Login &x;"), ("Password", "pw")])))
        #expect(try !String(reflecting: KeePassFiles.open(data, password: "pw")).contains("from another file"))
    }

    @Test func readingEndsWhenCancelled() throws {
        let flag = CancellationFlag()
        flag.cancel()
        for name in ["small", "tiny-41"] {
            let file = try KeePassFile(KeePassFiles.data("\(name).kdbx"))
            #expect(throws: CancellationError.self) { try file.logins(password: "small", keyFile: nil, flag) }
        }
    }
}
