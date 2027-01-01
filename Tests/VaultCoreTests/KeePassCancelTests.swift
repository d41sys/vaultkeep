import Foundation
import Testing
@testable import VaultCore

/// Counts how often it is looked at, and is raised by the look number `last`.
private final class CountingFlag: CancellationFlag, @unchecked Sendable {
    private let counting = NSLock(), clock = ContinuousClock(), last: Int
    private var looked: ContinuousClock.Instant
    private(set) var looks = 0
    private(set) var longestPause = Duration.zero

    init(raisedBy last: Int = .max) {
        self.last = last
        looked = clock.now
    }

    override var isCancelled: Bool {
        counting.withLock {
            looks += 1
            notePause()
            return looks >= last
        }
    }

    func notePause() {
        let now = clock.now
        longestPause = max(longestPause, now - looked)
        looked = now
    }
}

/// Each step of reading a file, ended after it has started and before it is done.
@Suite(.serialized) struct KeePassCancelTests {
    /// Runs `work` once to count the looks, and again with the flag raised at several places between the first and last.
    private func check(_ name: String, atLeast: Int = 8, _ work: (CancellationFlag) throws -> Void) throws {
        let whole = CountingFlag()
        try work(whole)
        whole.notePause()
        #expect(whole.looks >= atLeast, "\(name)")
        #expect(whole.longestPause < .seconds(10), "\(name)")
        for part in 1..<8 {
            let last = max(whole.looks * part / 8, 1), flag = CountingFlag(raisedBy: last)
            #expect(throws: CancellationError.self, "\(name), \(part) of 8") { try work(flag) }
            // Two threads can look at once, and then the one that waits for them.
            #expect(flag.looks <= last + 4, "\(name), \(part) of 8")
        }
    }

    private func text(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }

    private var stream: StreamCipher { StreamCipher(.chaCha20, key: Array(0..<32), nonce: Array(0..<12)) }

    @Test func unpacking() throws {
        let packed = Array(try KeePassFileTests.gzip(megabytes: 40))
        try check("gzip") { _ = try GZip.unpack(packed, limit: 64 << 20, $0) }
    }

    @Test func derivingTheKey() throws {
        let key = [UInt8](repeating: 1, count: 32)
        let argon2 = KeePassKDF.argon2(isArgon2id: true, version: 0x13, salt: key, memoryKiB: 8192, passes: 4, lanes: 2)
        try check("Argon2") { _ = try argon2.derive(from: key, $0) }
        try check("AES") { _ = try KeePassKDF.aes(seed: key, rounds: 1_000_000).derive(from: key, $0) }
    }

    /// The checks of the key derivation are few, so nearly all looks are at the blocks, the decryption and the fields.
    @Test func openingTheEncryptedData() throws {
        let xml = KeePassFiles.xml(root: KeePassFiles.entry(1, [("Title", "One")]))
        func open(_ name: String, _ data: Data) throws {
            let file = try KeePassFile(data)
            try check(name, atLeast: 20) { _ = try file.contents(password: "pw", keyFile: nil, $0) }
        }
        try open("blocks", KeePassFiles.file(xml + text(" ", 20_000), blockSize: 100))
        try open("decryption", KeePassFiles.file(xml + text(" ", 30 << 20)))
        let fields = text("3", 2000).flatMap { _ in [3, 0, 0, 0, 0] as [UInt8] }
        try open("fields", KeePassFiles.file("", inner: fields + KeePassFiles.innerHeader + Array(xml.utf8)))
    }

    @Test func readingTheXML() throws {
        for (name, content) in [
            ("elements", text("<a/>", 50_000)), ("characters", "<a>\(text("&lt;", 50_000))</a>"),
            ("used characters", "<Notes>\(text("&lt;", 50_000))</Notes>"), ("CDATA", "<a>\(text("<![CDATA[a]]>", 50_000))</a>"),
            ("comments", text("<!---->", 50_000)), ("instructions", text("<?a b?>", 50_000)),
            ("protected", "<a Protected=\"True\">\(text("&#65;", 50_000))</a>"),
        ] {
            let xml = Data(KeePassFiles.xml(root: content).utf8)
            try check(name, atLeast: 40) { _ = try KeePassXML.read(xml, stream: stream, headerHash: nil, $0) }
        }
    }

    @Test func makingLoginsAndComparingThem() throws {
        func contents(_ root: String) throws -> KeePassContents {
            try KeePassXML.read(Data(KeePassFiles.xml(root: root).utf8), stream: stream, headerHash: nil, .init())
        }
        let entry = KeePassFiles.entry(1, [("Title", "One"), ("PIN", "1")])
        let groups = try contents(text("<Group><Name>a</Name></Group>", 5000) + entry)
        try check("groups", atLeast: 5000) { _ = try LoginImport(keePass: groups, $0) }
        let searches = (0..<100).map { "{REF:U@T:none\($0)}" }.joined()
        let references = try contents(KeePassFiles.entry(2, [("Title", "Two"), ("Notes", searches)]) + text(entry, 100))
        try check("references", atLeast: 10_000) { _ = try LoginImport(keePass: references, $0) }
        let old = text("<Entry><String><Key>Password</Key><Value>a</Value></String></Entry>", 5000)
        let history = try contents(KeePassFiles.entry(1, [("Title", "One")], more: "<History>\(old)</History>"))
        try check("history", atLeast: 5000) { _ = try LoginImport(keePass: history, $0) }

        let same = try LoginImport(keePass: contents((0..<200).map { KeePassFiles.entry(1, [("Title", "One"), ("PIN \($0)", "1")]) }.joined()), .init())
        try check("comparison", atLeast: 10_000) { _ = try same.preview(against: [], $0) }
    }

    /// Secure notes and cards take the same way, and are also looked for as the logins that version 0.1 made of them.
    @Test func comparingNotesAndCards() throws {
        let notes = (0..<150).map { number in
            var item = ImportItem(type: "secure note", title: "Same", notes: "Wi-Fi")
            item.fields = [.init(title: "PIN \(number)", value: "1")]
            return item
        }
        let cards = (0..<150).map { number in
            var item = ImportItem(type: "credit card", title: "Same")
            item.fields = [.init(id: "ccnum", title: "number", value: "4111 1111 1111 1111"), .init(title: "PIN \(number)", value: "1")]
            return item
        }
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        let vault = try UnlockedVault.create(password: "pw", kdf: kdf)
        vault.apply(LoginImport(onePassword: Array(notes[..<50] + cards[..<50])).preview(against: []).batch(choices: [:]))
        #expect(vault.items.count == 100)
        for (name, items) in [("notes", notes), ("cards", cards)] {
            try check(name, atLeast: 5000) {
                _ = try LoginImport(items: items, from: .onePassword, check: $0.check).preview(against: vault.items, $0)
            }
        }

        // Long values: each pair is compared in one pass.
        let long = (1...3).map { number in
            var card = ImportItem(type: "credit card", title: "Long \(number)", notes: text("a", 4 << 20) + "\(number)")
            card.fields = [.init(id: "ccnum", title: "number", value: text("4 ", 1 << 20)), .init(id: "expiry", title: "expiry", value: text("1", 1 << 20))]
            return card
        } + (1...3).map { ImportItem(type: "secure note", notes: text("a", 4 << 20) + "\($0)") }
        try check("long notes and cards") {
            let read = try LoginImport(items: long, from: .onePassword, check: $0.check)
            #expect(try read.preview(against: vault.items, $0).added.count == 6)
        }
    }

    /// The longest pause is the one within a single entry, so this has as much in one as there can be.
    @Test func theLargestEntriesLeaveNoLongPause() throws {
        func entry(_ number: Int) -> String {
            let name = text("a", 990), site = "http://" + text("a.", 120) + "example.com"
            let fields = (0..<1000).map { ("\(name)\($0 + number)", "1") } + (0..<999).map { ("KP2A_URL_\($0)", "\(site):\($0 + 1)") }
            return KeePassFiles.entry(number, [("Title", "One"), ("Notes", text("a", 12 << 20) + "\(number)")] + fields)
        }
        let xml = Data(KeePassFiles.xml(root: entry(1) + entry(2) + entry(3)).utf8)
        try check("largest entries") {
            let contents = try KeePassXML.read(xml, stream: stream, headerHash: nil, $0)
            _ = try LoginImport(keePass: contents, $0).preview(against: [], $0)
        }
    }
}
