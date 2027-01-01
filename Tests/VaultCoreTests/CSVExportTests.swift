import Foundation
import Testing
@testable import VaultCore

/// All data is made up.
@Suite struct CSVExportTests {
    private static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
    private static let header = "Title,URL,Username,Password,Notes,OTPAuth,Tags,Favorite,Other URLs,Custom Fields\r\n"

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: Self.kdf)
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func preview(_ data: Data, _ vault: UnlockedVault) throws -> ImportPreview {
        try LoginImport(data).preview(against: vault.items)
    }

    private func drafts(_ vault: UnlockedVault) -> [CredentialDraft] { vault.items.map(CredentialDraft.init) }

    /// Every field, and values a careless reader or writer changes.
    private static let odd: [CredentialDraft] = [
        CredentialDraft(title: "Quotes \"and\", commas", urls: ["https://a.example/?q=1,2", "https://b.example"],
                        username: " spaced ", password: "=1+1,\"x\"", notes: "first\r\nsecond\n\"third\"\n",
                        totpSecret: "otpauth://totp/A:b?secret=GEZDGNBVGY3TQOJQ&algorithm=SHA256&digits=8&period=60",
                        customFields: [.init(name: "PIN, \"new\"", value: "=2\n3", isSecret: true),
                                       .init(name: "Note", value: "", isSecret: false),
                                       .init(name: "Note", value: "https://x.example/a", isSecret: false)],
                        tags: ["work, home", "🔑"], favorite: true),
        CredentialDraft(title: "Emoji 🔐 Tiếng Việt", password: "  "),
        CredentialDraft(title: "", username: "only a name"),
        CredentialDraft(host: "club.example", origin: "https://club.example", signsInWith: "Google", account: "ada"),
        // The same twice: both are logins of the vault.
        CredentialDraft(title: "Twin", urls: ["https://twin.example"], username: "t", password: "p"),
        CredentialDraft(title: "Twin", urls: ["https://twin.example"], username: "t", password: "p"),
        CredentialDraft(title: "Unusable code", password: "p", totpSecret: "not a code!"),
        CredentialDraft(title: "Steam", password: "p", totpSecret: "steam://GEZDGNBVGY3TQOJQ"),
        // A quote and the mark after it are one character to Swift, and two in the file.
        CredentialDraft(title: "Marks", password: "p", notes: "\"\u{301} \"\u{FE0F}\"\u{200D}\"\u{200C}",
                        customFields: [.init(name: "\u{301}name", value: "\u{FE0F}value", isSecret: true)]),
        // Line breaks of other kinds, which do not end a tag or an address.
        CredentialDraft(title: "Breaks", urls: ["https://a.example", "https://b.example/\u{2028}x"], password: "p",
                        tags: ["a\u{2028}b\r", "c\u{85}d"]),
    ]

    @Test func intoAnEmptyVaultTheFileGivesTheSameLogins() throws {
        let source = try vault(Self.odd)
        let empty = try vault()

        let preview = try preview(CSVExport.data(source.items), empty)
        #expect(preview.sourceName == "VaultKeep")
        #expect(preview.conflicts.isEmpty && preview.alreadySaved.isEmpty)
        #expect(preview.unreadable.isEmpty && preview.unusableCodes.isEmpty)
        empty.apply(preview.batch(choices: [:]))

        #expect(drafts(empty) == drafts(source))
        for (mine, theirs) in zip(drafts(empty), drafts(source)) { #expect(!mine.differs(from: theirs)) }
    }

    private static let items: [CredentialDraft] = [
        CredentialDraft(title: "Nhà \"cũ\", 12", notes: "Khoá cửa:\r\n\"số 9\", tầng 2\n\n=1+1\n", customFields: [.init(name: "Mã", value: "7,\"8\"", isSecret: true)],
                        tags: ["gia đình"], favorite: true, kind: .note),
        CredentialDraft(title: "Nhà \"cũ\", 12", notes: "another of that name", kind: .note, archived: true),
        CredentialDraft(title: "Thẻ", notes: "xanh\nđỏ", customFields: [.init(name: "Limit", value: "100", isSecret: false)], kind: .card,
                        card: CardDetails(holder: "NGUYỄN \"A\", B", number: "4111 1111 1111 1111", expiry: "08/27", code: "032", pin: "0077")),
        CredentialDraft(title: "Empty card", kind: .card),
        CredentialDraft(title: "Old", urls: ["https://old.example"], username: "ann", password: "p", archived: true),
    ]

    @Test func everyKindAndTheArchiveComeBackAsTheyWere() throws {
        let source = try vault(Self.odd + Self.items), other = try vault()
        let data = try CSVExport.data(source.items)

        let preview = try preview(data, other)
        #expect(preview.conflicts.isEmpty && preview.alreadySaved.isEmpty && preview.unreadable.isEmpty)
        other.apply(preview.batch(choices: [:]))

        #expect(drafts(other).count == Self.odd.count + Self.items.count)
        for draft in drafts(source) { #expect(drafts(other).contains { !$0.differs(from: draft) }, "\(draft)") }
        #expect(try self.preview(data, source).alreadySaved.count == Self.odd.count + Self.items.count)
        #expect(try CSVExport.data(other.items).count == data.count)
    }

    /// Without one, the file is what version 0.1 writes and reads.
    @Test func onlyColumnsWithSomethingInThemAreAdded() throws {
        func header(_ drafts: [CredentialDraft]) throws -> String {
            let text = String(decoding: try CSVExport.data(vault(drafts).items), as: UTF8.self)
            return String(text.prefix(while: { !$0.isNewline }))
        }
        let old = String(Self.header.dropLast())
        #expect(try header([CredentialDraft(title: "A", password: "p")]) == old)
        #expect(try header([CredentialDraft(title: "A", password: "p", archived: true)]) == old + ",Archived")
        #expect(try header([CredentialDraft(title: "N", notes: "n", kind: .note)]) == old + ",Kind")
        #expect(try header([CredentialDraft(title: "C", kind: .card, card: CardDetails(number: "4111", pin: "1"))])
            == old + ",Kind,Card Number,PIN")
    }

    @Test func aKindThatIsNotKnownIsListedAndNotGuessed() throws {
        let header = String(Self.header.dropLast()) + ",Kind\r\n"

        let preview = try preview(Data((header + "A,,a,p,,,,,,,passport\r\nB,,b,p,,,,,,,login\r\n").utf8), vault())

        #expect(preview.unreadable == [2])
        #expect(preview.notImported(choices: [:]) == [.init(2, .wrongKind)])
        #expect(preview.added.map(\.draft.title) == ["B"])
    }

    @Test func intoItsOwnVaultTheFileAddsNothing() throws {
        let vault = try vault(Self.odd + [CredentialDraft(title: "Bare", password: "p", totpSecret: "gezd gnbv-gy3t qojq")])

        let preview = try preview(CSVExport.data(vault.credentials), vault)

        #expect(preview.added.isEmpty && preview.conflicts.isEmpty)
        #expect(preview.alreadySaved.count == Self.odd.count + 1)
    }

    @Test(arguments: ["GEZDGNBVGY3TQOJQ", "gezd gnbv gy3t qojq", "otpauth://totp/x?secret=GEZDGNBVGY3TQOJQ",
                      "otpauth://totp/y?secret=gezdgnbvgy3tqojq&algorithm=SHA-1&digits=6&period=30&issuer=Z"])
    func oneCodeWrittenAnotherWayIsTheSameCode(secret: String) throws {
        let vault = try vault([CredentialDraft(title: "A", username: "a", password: "p", totpSecret: secret)])
        let row = "A,,a,p,,otpauth://totp/A?secret=GEZDGNBVGY3TQOJQ,,,,\r\n"

        let preview = try preview(Data((Self.header + row).utf8), vault)

        #expect(preview.alreadySaved == [2])
    }

    @Test(arguments: ["digits=8", "period=60", "algorithm=SHA512"])
    func aCodeThatGivesOtherNumbersIsAnotherCode(parameter: String) throws {
        let vault = try vault([CredentialDraft(title: "A", username: "a", password: "p", totpSecret: "GEZDGNBVGY3TQOJQ")])
        let row = "A,,a,p,,otpauth://totp/A?secret=GEZDGNBVGY3TQOJQ&\(parameter),,,,\r\n"

        let preview = try preview(Data((Self.header + row).utf8), vault)

        #expect(preview.conflicts.map(\.differences) == [[.totp]])
    }

    /// Other programs read the first six columns, so their names, order and quoting are fixed.
    @Test func theColumnsAreWrittenAsOtherProgramsReadThem() throws {
        let vault = try vault([CredentialDraft(
            title: "Steam: a/b", urls: ["https://a.example", "https://b.example", "https://c.example"], username: "u",
            password: "=x,y", notes: "say \"hi\"", totpSecret: "gezd gnbv gy3t qojq",
            customFields: [.init(name: "pin", value: "1/2", isSecret: true)], tags: ["x", "y"], favorite: true)])

        #expect(String(decoding: try CSVExport.data(vault.credentials), as: UTF8.self) == Self.header
            // Without the colon: a label that starts "Steam:" makes another kind of code.
            + #"Steam: a/b,https://a.example,u,"=x,y","say ""hi""",otpauth://totp/Steam%20a/b?secret=GEZDGNBVGY3TQOJQ,"#
            + "\"x\ny\",1,\"https://b.example\nhttps://c.example\","
            + #""[{""isSecret"":true,""name"":""pin"",""value"":""1/2""}]""# + "\r\n")
    }

    @Test func intoAnotherVaultTagsAndTheFavoriteMarkAreNotLost() throws {
        let vault = try vault([CredentialDraft(title: "A", urls: ["https://a.example"], username: "a", password: "p",
                                               tags: ["old"])])
        let row = "A,https://a.example,a,p,,,new,1,,\r\n"
        let preview = try preview(Data((Self.header + row).utf8), vault)
        #expect(preview.completions.map(\.differences) == [[.tags, .favorite]])

        vault.apply(preview.batch(choices: [:]))

        #expect(vault.credentials.map(\.tags.value) == [["old", "new"]])
        #expect(vault.credentials.map(\.favorite.value) == [true])
    }

    /// A file of another program can have several addresses in one cell, which the export writes one to a line.
    @Test func aWebsiteCellOfSeveralLinesIsSavedAsSeveralAddresses() throws {
        let vault = try vault([CredentialDraft(title: "A", urls: ["https://a.example"], username: "a", password: "old")])
        let table = try CSVTable(Data("title,url,username,password\nA,\"https://a.example\r\nhttps://b.example\n\",a,new\n".utf8))
        let assignment = ColumnAssignment(uses: [.field(.title), .field(.url), .field(.username), .field(.password)])
        vault.apply(try LoginImport(table, assignment: assignment).preview(against: vault.items)
            .batch(choices: [2: .update]))
        #expect(vault.credentials.map(\.urls.value) == [["https://a.example", "https://b.example"]])

        let again = try preview(CSVExport.data(vault.credentials), vault)

        #expect(again.added.isEmpty && again.conflicts.isEmpty)
        #expect(again.alreadySaved == [2])
    }

    /// An earlier version saved a website cell of several lines as one address.
    @Test(arguments: ["\n", "\r\n"])
    func addressesSavedAsOneAreTheSameAsTheirLines(lineBreak: String) throws {
        let vault = try vault([CredentialDraft(title: "A", urls: ["https://a.example\(lineBreak)https://b.example"],
                                               username: "a", password: "p")])

        let same = try preview(CSVExport.data(vault.credentials), vault)

        #expect(same.added.isEmpty && same.conflicts.isEmpty)
        #expect(same.alreadySaved == [2])

        // With another password it is the same login changed, not a new one.
        let row = "A,https://b.example,a,new,,,,,https://a.example,\r\n"
        let changed = try preview(Data((Self.header + row).utf8), vault)
        #expect(changed.conflicts.map(\.differences) == [[.password]])
        vault.apply(changed.batch(choices: [2: .update]))
        let empty = try self.vault()
        empty.apply(try preview(CSVExport.data(vault.credentials), empty).batch(choices: [:]))
        #expect(empty.credentials.map(\.urls.value) == [["https://a.example", "https://b.example"]])
    }

    @Test func aLineOfSpacesIsNoAddress() throws {
        let table = try CSVTable(Data("title,url,password\nA,\"https://a.example\n   \n\t\",p\nB,  ,p\n".utf8))
        let assignment = ColumnAssignment(uses: [.field(.title), .field(.url), .field(.password)])

        let preview = try LoginImport(table, assignment: assignment).preview(against: [])

        #expect(preview.added.map(\.draft.urls) == [["https://a.example"], []])
    }

    @Test func customFieldsThatAreNoLongerAsWrittenAreKeptAsTheyStand() throws {
        let row = "A,,a,p,,,,,,pin=1234\r\n"

        let preview = try preview(Data((Self.header + row).utf8), try vault())

        #expect(preview.added.map(\.draft.customFields) == [[.init(name: "Custom Fields", value: "pin=1234", isSecret: true)]])
        #expect(preview.keptColumns == ["Custom Fields"])
    }
}
