import Foundation
import Testing
@testable import VaultCore

/// Files made to cost far more time or memory than they have bytes. Each ends within a limit that is long for a busy Mac
/// and short for work that has no end. One at a time: some take a few hundred megabytes.
@Suite(.serialized) struct KeePassLimitTests {
    private func logins(_ xml: String, _ cancellation: CancellationFlag = .init()) throws -> LoginImport {
        let stream = StreamCipher(.chaCha20, key: Array(0..<32), nonce: Array(0..<12))
        return try LoginImport(keePass: KeePassXML.read(Data(xml.utf8), stream: stream, headerHash: nil, cancellation), cancellation)
    }

    private func logins(root: String) throws -> LoginImport { try logins(KeePassFiles.xml(root: root)) }

    private func within<T>(seconds: Int = 60, _ body: () throws -> T) rethrows -> T {
        let clock = ContinuousClock(), start = clock.now
        defer { #expect(clock.now - start < .seconds(seconds)) }
        return try body()
    }

    private func isRefused(_ root: String) -> Bool {
        within {
            do { _ = try logins(root: root); return false } catch { return error as? KeePassFileError == .tooManyParts }
        }
    }

    private func text(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }

    @Test func textOfGroupsIsCountedForEachEntryThatGetsIt() throws {
        let entries = text("<Entry><String><Key>Title</Key><Value>a</Value></String></Entry>", 20_000)
        #expect(isRefused(KeePassFiles.group(1, text("a\n", 9 << 20), entries)))
        #expect(isRefused(KeePassFiles.group(1, text("a\n", 5000), entries)))
        #expect(isRefused(KeePassFiles.group(1, text("a", 17_000), "")))
        // The outermost group is no exception.
        #expect(isRefused("<Tags>\(text("a;", 5000))</Tags>\(entries)"))
        #expect(isRefused("<Tags>\(text("a;", 10_000))</Tags>"))
        #expect(isRefused(text("<Entry><Tags>\(text("a;", 5000))</Tags></Entry>", 8000)))

        let usual = try within { try logins(root: KeePassFiles.group(1, "Work", KeePassFiles.group(2, "Servers", entries))) }
        #expect(usual.rows.count == 20_000 && usual.rows.allSatisfy { $0.draft.tags == ["Work/Servers"] })
    }

    /// Searches that look through more than a limit find nothing, rather than a wrong entry.
    @Test func searchesOfReferencesEnd() throws {
        let notes = KeePassFiles.entry(2, [("Title", "Long"), ("UserName", "lan"), ("Notes", text("b ", 7 << 20))])
        func row(_ value: String) throws -> (String?, [Omission]) {
            let read = try within { try logins(root: KeePassFiles.entry(1, [("Title", "One"), ("Link", value)]) + notes) }
            return (read.rows[0].draft.customFields.first?.value, read.preview(against: []).notImported(choices: [:]))
        }
        #expect(try row("{REF:U@N:b}").0 == "lan")
        let many = "{REF:U@N:\(text("b ", 1_000_000))}"
        let (kept, omitted) = try row(many)
        #expect(kept == many && omitted == [.init(1, .reference("Link"))])
        // 14 MB for each of 900 searches.
        let searches = (0..<900).map { "{REF:U@N:none\($0)}" }.joined() + "{REF:U@N:b}"
        #expect(try row(searches).0 == searches)
    }

    /// The parser says nothing while it reads these, so they never reach it.
    @Test func markupThatTheParserReadsInOneGoIsRefused() throws {
        func isDamaged(_ xml: String) -> Bool {
            within { do { _ = try logins(xml); return false } catch { return error as? KeePassFileError == .damaged } }
        }
        let good = KeePassFiles.xml(root: KeePassFiles.entry(1, [("Title", "One")]))
        let attributes = (0..<300_000).map { " a\($0)=\"\"" }.joined()
        #expect(isDamaged(KeePassFiles.xml(root: "<a\(attributes)/>")))
        #expect(isDamaged(KeePassFiles.xml(root: "<a b=\"\(text(">", 5000))\"/>")))
        #expect(isDamaged(KeePassFiles.xml(root: "<!--\(text("a", 2 << 20))-->")))
        #expect(isDamaged(KeePassFiles.xml(root: "<a><![CDATA[\(text("a", 2 << 20))]]></a>")))
        #expect(isDamaged("<!DOCTYPE KeePassFile>" + good))
        #expect(isDamaged("<?xml version=\"1.0\" encoding=\"UTF-7\"?>" + good))
        #expect(isDamaged("\0" + good) && isDamaged("<") && isDamaged("\u{FEFF}"))
        for start in ["", "\u{FEFF}", "\n", "<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"yes\"?>\n", "<!-- > -->"] {
            #expect(try logins(start + good).rows.count == 1, "\(start)")
        }
    }

    /// It takes its part of the key stream all the same.
    @Test(arguments: [0, 1, 2, 3, 63, 64, 65, 1000, 6 << 20]) func aProtectedValueThatIsNotUsedIsPassed(_ count: Int) throws {
        var bytes = [UInt8](repeating: 0, count: count) + Array("secret".utf8)
        var stream = StreamCipher(.chaCha20, key: Array(0..<32), nonce: Array(0..<12))
        stream.apply(to: &bytes)
        func base64(_ bytes: ArraySlice<UInt8>) -> String { Data(bytes).base64EncodedString() }
        let xml = KeePassFiles.xml(
            root: "<Entry><String><Key>Password</Key><Value Protected=\"True\">\(base64(bytes[count...]))</Value></String></Entry>",
            meta: "<Binaries><Binary Protected=\"True\">\n\(base64(bytes[..<count]))\n</Binary></Binaries>")
        #expect(try within { try logins(xml).rows[0].draft.password } == "secret")
    }

    @Test func aContainerWithTooManyPartsIsRefused() throws {
        func error(_ body: () throws -> Void) -> KeePassFileError? {
            within { do { try body(); return nil } catch { return error as? KeePassFileError } }
        }
        let xml = KeePassFiles.xml(root: "")
        let blocks = try KeePassFiles.file(xml + text(" ", 70_000), blockSize: 1)
        #expect(error { _ = try KeePassFile(blocks) } == .tooManyParts)
        let fields = [[UInt8]](repeating: [3, 0, 0, 0, 0], count: 200_001).flatMap { $0 }
        let inner = try KeePassFiles.file(xml, inner: fields + KeePassFiles.innerHeader)
        #expect(error { _ = try KeePassFiles.open(inner, password: "pw") } == .tooManyParts)
        let longKey = try KeePassFiles.file(xml, inner: [2] + KeePassFiles.little(2000, 4) + [UInt8](repeating: 0, count: 2000) + KeePassFiles.innerHeader)
        #expect(error { _ = try KeePassFiles.open(longKey, password: "pw") } == .damaged)
        let longKDF = try KeePassFiles.file(xml, moreKDFBytes: 20_000)
        #expect(error { _ = try KeePassFile(longKDF) } == .damaged)
    }

    @Test func namesOfSitesWithoutEndCostNothing() throws {
        for host in [text("www.", 250_000) + "example.com", text("a.", 250_000) + "example.com", text("a", 300)] {
            #expect(within(seconds: 5) { URLMatcher.site("https://\(host)/") } == nil)
            #expect(within(seconds: 5) { URLMatcher.withoutWWW(host) } == host)
        }
        // As long as a name can be.
        let longest = text("a.", 121) + "example.com"
        #expect(longest.count == 253 && URLMatcher.match(saved: "http://example.com", requested: "http://\(longest)/") == .subdomain)
        #expect(URLMatcher.site("https://example.com/\(text("a", 20_000))")?.host == "example.com")

        let site = "http://" + text("a.", 120) + "example.com"
        let fields = (0..<1000).map { "<String><Key>KP2A_URL_\($0)</Key><Value>\(site):\($0 + 1)</Value></String>" }.joined()
        let read = try within { try logins(root: text("<Entry>\(fields)</Entry>", 20)) }
        _ = within { read.preview(against: []) }
        #expect(read.rows[0].draft.urls.count == 1000)
        #expect(isRefused("<Entry>\(fields)<String><Key>URL</Key><Value>a.example</Value></String></Entry>"))
    }

    @Test func aWebsiteLongerThanAnyIsKeptAsAField() throws {
        let long = "https://a.example/" + text("a", 10_000), short = "https://b.example/"
        let kept = [CustomField(name: "Website", value: long)]
        let keePass = try logins(root: KeePassFiles.entry(1, [("Title", "One"), ("URL", long), ("KP2A_URL", short)]))
        let onePassword = LoginImport(items: [ImportItem(title: "One", urls: [long, short])], from: .onePassword, check: {})
        let csv = try LoginImport(Data("name,url,username,password,note\nOne,\(long),mai,pw,\n".utf8))
        for row in [keePass.rows[0], onePassword.rows[0]] {
            #expect(row.draft.urls == [short] && row.draft.customFields == kept)
        }
        #expect(csv.rows[0].draft.urls.isEmpty && csv.rows[0].draft.customFields == kept)
    }

    @Test func notesAreLookedForInOnePass() {
        #expect(!within(seconds: 20) { text("a", 2_000_000).holdsNotes(text("a", 1_000_000) + "b") })
        #expect("one\n\ntwo\n\nthree".holdsNotes("two") && !"one\n\ntwo b".holdsNotes("two") && "\u{E9}\n\nb".holdsNotes("e\u{301}"))
        // All texts of up to six of two letters, in one another.
        let texts = (0...6).flatMap { count in (0..<1 << count).map { bits in (0..<count).map { UInt8(bits >> $0 & 1) } } }
        for whole in texts {
            for part in texts {
                let isIn = part.isEmpty || whole.indices.contains { whole[$0...].starts(with: part) }
                #expect(whole.holds(part) == isIn)
            }
        }
    }

    @Test func anEntryHasALimitOfText() throws {
        func value(_ key: String, _ count: Int) -> String { "<String><Key>\(key)</Key><Value>\(text("a", count))</Value></String>" }
        #expect(isRefused("<Entry>\(value("One", 9 << 20))\(value("Two", 9 << 20))</Entry>"))
        #expect(isRefused(text("<Entry>\(value("Notes", 15 << 20))</Entry>", 9)))
        for key in ["Title", "UserName", "Password"] { #expect(isRefused("<Entry>\(value(key, 17_000))</Entry>")) }
        #expect(isRefused("<Entry>\(value(text("a", 1001), 1))</Entry>"))
        // By way of a reference too.
        #expect(isRefused(KeePassFiles.entry(1, [("Title", "{REF:N@I:\(KeePassFiles.reference(2))}")]) + KeePassFiles.entry(2, [("Title", "two"), ("Notes", text("a", 17_000))])))
    }

    @Test func aReferenceInAFieldWithoutANameIsListed() throws {
        let read = try logins(root: KeePassFiles.entry(1, [("Title", "One"), ("", "{REF:P@T:none}")]))
        #expect(read.rows[0].draft.customFields == [.init(name: "Field", value: "{REF:P@T:none}")])
        #expect(read.preview(against: []).notImported(choices: [:]) == [.init(1, .reference("Field"))])
    }

    @Test func anIDIsReadOnce() throws {
        let long = Data(repeating: 1, count: 12 << 10).base64EncodedString()
        func fields(_ id: String) throws -> CredentialDraft {
            let other = "<Entry><UUID>\(id)</UUID><String><Key>Title</Key><Value>x</Value></String></Entry>"
            let root = KeePassFiles.entry(1, [("Title", "One"), ("Notes", text("{REF:I@T:x}", 100_000))]) + other
            return try within { try logins(root: root).rows[0].draft }
        }
        #expect(try fields(KeePassFiles.id(7)).notes == text(KeePassFiles.reference(7), 100_000))
        // No KeePass program writes such an ID, so nothing can refer to it.
        #expect(try fields(long).notes == text("{REF:I@T:x}", 100_000))
    }

    @Test func fieldsOfOneNameAreNumberedInOnePass() throws {
        let strings = (0..<1000).map { "<String><Key>PIN</Key><Value>\($0)</Value></String>" }.joined()
        let read = try within { try logins(root: text("<Entry>\(strings)</Entry>", 200)) }
        #expect(read.rows.count == 200)
        #expect(read.rows[0].draft.customFields.map(\.name) == ["PIN"] + (2...1000).map { "PIN \($0)" })

        var index = FieldIndex([.init(name: "PIN 3", value: "a")])
        let names = within { (0..<40_000).compactMap { index.insert(.init(name: "PIN", value: "\($0)"))?.name } }
        #expect(names.count == 40_000 && names.prefix(4) == ["PIN", "PIN 2", "PIN 4", "PIN 5"] && names.last == "PIN 40001")
    }

    @Test func countsOfAFileHaveALimit() throws {
        func entry(_ more: String) -> String { "<Entry><String><Key>Title</Key><Value>a</Value></String>\(more)</Entry>" }
        #expect(isRefused(entry("<History>\(text("<Entry/>", 400_001))</History>")))
        #expect(isRefused(entry(text("<Binary><Key>a</Key></Binary>", 200_001))))
        #expect(isRefused(entry(text("<String/>", 1_000_001))))
        #expect(isRefused(entry("<String><Key>URL</Key><Value>\(text("a\n", 200_001))</Value></String>")))
        #expect(isRefused(entry("<String><Key>Notes</Key><Value>\(text("a\n", 2_000_001))</Value></String>")))
        #expect(isRefused(entry("<String><Key>Notes</Key><Value>\(text("a", 16 << 20 + 1))</Value></String>")))
        #expect(isRefused(entry(text("<String><Key>PIN</Key><Value>{REF:P@T:no}</Value></String>", 200_001))))
        // What earlier versions have besides the password is not used, and does not count.
        let old = "<Entry>\(text("<String><Key>PIN</Key><Value>1</Value></String>", 1001))</Entry>"
        #expect(try within { try logins(root: entry("<History>\(text(old, 1000))</History>")) }.rows.count == 1)
    }

    @Test func oldPasswordsThatStartAlikeAreSortedOutInOnePass() throws {
        let start = text("a", 90)
        let versions = (0..<50_000).map { "<Entry><String><Key>Password</Key><Value>\(start)\($0)</Value></String></Entry>" }.joined()
        let read = try within { try logins(root: "<Entry><String><Key>Password</Key><Value>now</Value></String><History>\(versions)</History></Entry>") }
        #expect(read.rows[0].history.count == 50)
        #expect(read.preview(against: []).notImported(choices: [:]) == [.init(1, .oldPasswords(49_950))])
    }

    @Test func cancellingEndsTheWorkOnReferences() async throws {
        let notes = (2..<12).map { KeePassFiles.entry($0, [("Notes", text("b ", 3 << 20))]) }.joined()
        let root = KeePassFiles.entry(1, [("Title", "One"), ("UserName", (0..<900).map { "{REF:U@N:none\($0)}" }.joined())]) + notes
        let stream = StreamCipher(.chaCha20, key: Array(0..<32), nonce: Array(0..<12))
        let contents = try KeePassXML.read(Data(KeePassFiles.xml(root: root).utf8), stream: stream, headerHash: nil, .init())
        let flag = CancellationFlag()
        let work = Thread.detachedResult { try LoginImport(keePass: contents, flag) }
        try await Task.sleep(for: .milliseconds(50))
        flag.cancel()
        let clock = ContinuousClock(), start = clock.now
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(clock.now - start < .seconds(20))
    }

    /// Asked within one entry, and for each pair that the comparison looks at, not only between phases.
    @Test func makingLoginsAndComparingThemCanBeEndedAnywhere() throws {
        func ended(after limit: Int, _ body: (() throws -> Void) throws -> Void) -> Bool {
            var count = 0
            do {
                try body { count += 1; if count > limit { throw CancellationError() } }
                return false
            } catch { return error is CancellationError }
        }
        var item = ImportItem(title: "One")
        item.fields = (0..<500).map { .init(title: "PIN", value: "\($0)") }
        item.history = (0..<500).map { .init(password: "\($0)", time: 0) }
        #expect(ended(after: 900) { _ = try LoginImport(items: [item], from: .keePass, check: $0) })

        // All have the same values, under names of their own, so each is compared with all before it.
        let items = (0..<100).map { number in
            var item = ImportItem(title: "Same")
            item.fields = [.init(title: "Field \(number)", value: "1")]
            return item
        }
        let read = LoginImport(items: items, from: .keePass, check: {})
        #expect(ended(after: 4000) { _ = try read.preview(against: [], check: $0) })
        let flag = CancellationFlag()
        flag.cancel()
        #expect(throws: CancellationError.self) { try read.preview(against: [], flag) }
    }
}
