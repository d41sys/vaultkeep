import Foundation
import Testing
@testable import VaultCore

/// The files are written by hand with made-up data, in the shape the reader names its sources for.
@Suite struct OnePifTests {
    private static let separator = "***5642bee8-a5ff-11dc-8314-0800200c9a66***"

    private func file(_ lines: [String]) -> Data {
        Data(lines.flatMap { [$0, Self.separator] }.joined(separator: "\n").utf8)
    }

    /// `top` and `secure` are JSON without the braces.
    private func item(_ type: String = "webforms.WebForm", title: String = "Example", top: String = "",
                      secure: String = "") -> String {
        #"{"uuid":"A1","typeName":"\#(type)","title":"\#(title)","createdAt":1600000000,"updatedAt":1700000000,"#
            + #""securityLevel":"SL5","contentsHash":"00ff","txTimestamp":1700000000,"#
            + (top.isEmpty ? "" : top + ",") + #""secureContents":{\#(secure)}}"#
    }

    private let bob = #""fields":[{"designation":"username","name":"u","type":"T","value":"bob"},"#
        + #"{"designation":"password","name":"p","type":"P","value":"pw"}]"#

    private func read(_ lines: [String], attached: [String: [String]]? = nil) throws -> LoginImport {
        try LoginImport(onePif: file(lines), attached: attached)
    }

    private func preview(_ lines: [String], _ logins: [Credential] = []) throws -> ImportPreview {
        try read(lines).preview(against: logins)
    }

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func login(_ line: String) throws -> Credential {
        let vault = try vault()
        vault.apply(try preview([line]).batch(choices: [:]))
        #expect(vault.items.count == 1)
        return try #require(vault.items.first)
    }

    private func omitted(_ lines: [String]) throws -> [Omission] { try preview(lines).notImported(choices: [:]) }

    private func secret(_ name: String, _ value: String) -> CustomField {
        CustomField(name: name, value: value, isSecret: true)
    }

    private func plain(_ name: String, _ value: String) -> CustomField {
        CustomField(name: name, value: value, isSecret: false)
    }

    @Test func aLoginHasItsFieldsWhereTheyBelong() throws {
        let login = try login(item(
            title: "Mail",
            top: #""location":"https://mail.example/in","openContents":{"tags":["work","home"],"faveIndex":3,"scope":"Never"}"#,
            secure: bob + #","URLs":[{"label":"website","url":"https://mail.example/in"},{"url":"https://other.example"}],"#
                + #""notesPlain":"one\ntwo","htmlMethod":"post","htmlAction":"https://mail.example/post","#
                + #""passwordHistory":[{"value":"first","time":1610000000},{"value":"second","time":1620000000}]"#))

        #expect(login.title.value == "Mail")
        #expect(login.urls.value == ["https://mail.example/in", "https://other.example"])
        #expect(login.username.value == "bob" && login.password.value == "pw")
        #expect(login.notes.value == "one\ntwo")
        #expect(login.tags.value == ["work", "home"])
        #expect(login.favorite.value)
        // It is not one of the websites.
        #expect(login.customFields.value == [plain("Form address", "https://mail.example/post")])
        #expect(login.passwordHistory.map(\.password) == ["second", "first"])
        #expect(login.passwordHistory.map(\.stamp.millis) == [1_610_000_000_000, 1_600_000_000_000])
    }

    @Test func aPasswordItemIsALoginWithAPassword() throws {
        let login = try login(item("passwords.Password", secure: #""password":"pw""#))

        #expect(login.password.value == "pw")
        #expect(login.tags.value.isEmpty && login.customFields.value.isEmpty)
    }

    @Test func sectionFieldsAreCustomFieldsByTheirType() throws {
        let fields = [
            #"{"k":"string","n":"a","t":"name","v":"Bob"}"#,
            #"{"k":"concealed","n":"b","t":"key","v":"k3y","a":{"guarded":"yes"}}"#,
            #"{"k":"date","n":"c","t":"born","v":0}"#,
            #"{"k":"monthYear","n":"d","t":"until","v":202512}"#,
            #"{"k":"address","n":"e","t":"home","v":{"street":"1 Road","city":"Town","zip":"1234"}}"#,
            #"{"k":"URL","n":"f","t":"web","v":"https://x.example"}"#,
            #"{"k":"odd","n":"g","t":"new","v":{"x":1}}"#,
            #"{"k":"string","n":"h","t":"empty"}"#,
            #"{"k":"string","n":"plain","v":"no label"}"#,
        ].joined(separator: ",")
        let other = #"{"k":"string","n":"a","t":"name","v":"Ann"}"#
        let login = try login(item(secure: #""sections":[{"title":"One","name":"s1","fields":[\#(fields)]},"#
            + #"{"title":"Two","name":"s2","fields":[\#(other)]},{"title":"Related Items","name":"linked items"}]"#))

        #expect(login.customFields.value == [
            plain("One: name", "Bob"), secret("key", "k3y"), plain("born", "1970-01-01"), plain("until", "2025-12"),
            plain("home", "1 Road, Town, 1234"), plain("web", "https://x.example"), secret("new", #"{"x":1}"#),
            plain("plain", "no label"), plain("Two: name", "Ann"),
        ])
    }

    @Test func theFirstUsableOneTimePasswordIsTheCode() throws {
        let fields = [
            #"{"k":"concealed","n":"TOTP_1","t":"one","v":"otpauth://totp/x?secret=JBSWY3DPEHPK3PXP"}"#,
            #"{"k":"concealed","n":"TOTP_2","t":"two","v":"GEZDGNBVGY3TQOJQ"}"#,
        ].joined(separator: ",")
        let line = item(secure: bob + #","sections":[{"fields":[\#(fields)]}]"#)
        let login = try login(line)

        #expect(login.totpSecret.value == "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP")
        #expect(login.customFields.value == [secret("two", "GEZDGNBVGY3TQOJQ")])
        #expect(try preview([line]).unusableCodes == [1])
    }

    @Test(arguments: [
        ("wallet.financial.BankAccountUS", "bank account"),
        ("identities.Identity", "identity"), ("wallet.computer.Router", "wireless router"),
        ("wallet.government.SsnUS", "social security number"), ("something.New", "something.New"),
    ])
    func everyOtherTypeIsALoginTaggedWithIt(type: String, tag: String) throws {
        let login = try login(item(type, secure: #""notesPlain":"n""#))

        #expect(login.tags.value == [tag])
        #expect(login.username.value.isEmpty && login.password.value.isEmpty)
    }

    @Test func aSecureNoteIsASecureNote() throws {
        let note = try login(item("securenotes.SecureNote", title: "Nhà", secure: #""notesPlain":"n""#))

        #expect(note.kind == .note && note.title.value == "Nhà" && note.notes.value == "n" && note.tags.value.isEmpty)
    }

    /// A card holds its values in the sections and a second time beside them.
    @Test func whatATypeHoldsBesideTheSectionsIsKeptOnce() throws {
        let fields = [
            #"{"k":"string","n":"ccnum","t":"number","v":"4111111111111111"}"#,
            #"{"k":"concealed","n":"cvv","t":"verification number","v":"032"}"#,
            #"{"k":"monthYear","n":"expiry","t":"expiry date","v":201911}"#,
            #"{"k":"string","n":"bank","t":"issuing bank","v":""}"#,
        ].joined(separator: ",")
        let login = try login(item("wallet.financial.CreditCard", secure: #""sections":[{"fields":[\#(fields)]}],"#
            + #""ccnum":"4111111111111111","cvv":"999","expiry_mm":"11","expiry_yy":"2019","bank":"Northwind","#
            + #""reg_code":"R-1","count":3,"note":"""#))

        #expect(login.card?.details == CardDetails(number: "4111111111111111", expiry: "11/2019", code: "032"))
        #expect(login.customFields.value == [
            secret("bank", "Northwind"), secret("count", "3"), secret("cvv", "999"), secret("reg_code", "R-1"),
        ])
    }

    @Test func aCardIsReadFromTheValuesBesideTheSectionsAlone() throws {
        let card = try login(item("wallet.financial.CreditCard", secure: #""cardholder":"BOB","ccnum":"4111111111111111","#
            + #""cvv":"032","pin":"9","expiry_mm":"8","expiry_yy":"2027""#))

        #expect(card.card?.details == CardDetails(holder: "BOB", number: "4111111111111111", expiry: "08/2027", code: "032", pin: "9"))
        #expect(card.customFields.value.isEmpty)
    }

    @Test func aUsernameBesideTheSectionsIsNotLost() throws {
        let server = try login(item("wallet.computer.UnixServer", secure: #""username":"root","password":"pw","#
            + #""sections":[{"fields":[{"k":"string","n":"username","t":"username","v":"root"},"#
            + #"{"k":"concealed","n":"password","t":"password","v":"pw"}]}]"#))
        #expect(server.customFields.value == [plain("username", "root"), secret("password", "pw")])

        let form = try login(item(secure: #""username":"ann""#))
        #expect(form.username.value == "ann" && form.customFields.value.isEmpty)
    }

    @Test func itemsInTheTrashAreLeftOutAndCounted() throws {
        let preview = try preview([
            item(title: "Kept", secure: bob), item(title: "Gone", top: #""trashed":true"#, secure: bob),
            item("system.Tombstone", title: "Dead"),
        ])

        #expect(preview.added.map(\.number) == [1])
        #expect(preview.trashed == 2)
        #expect(preview.notImported(choices: [:]) == [.init(2, .trashed), .init(3, .trashed)])
    }

    @Test func foldersAreTagsAndAnEmptyOneIsListed() throws {
        func folder(_ id: String, _ title: String, _ more: String = "") -> String {
            #"{"uuid":"\#(id)","typeName":"system.folder.Regular","title":"\#(title)","secureContents":{}\#(more)}"#
        }
        let lines = [
            item(top: #""folderUuid":"SUB""#, secure: bob), folder("SUB", "Sub", #","folderUuid":"TOP""#),
            folder("TOP", "General", #","folderUuid":"SUB""#), folder("E", "Empty", #","colour":"red""#),
        ]

        #expect(try preview(lines).added.first?.draft.tags == ["Sub", "General"])
        #expect(try omitted(lines) == [.init(nil, .outsideItems("Folder “Empty”", key: "colour")), .init(nil, .folder("Empty", trashed: false))])
    }

    @Test func theFormAddressIsTheAddressOfAnItemThatHasNoOther() throws {
        let login = try login(item(secure: bob + #","htmlAction":"https://form.example/post""#))

        #expect(login.urls.value == ["https://form.example/post"])
        #expect(login.customFields.value.isEmpty)
    }

    /// Only an equal value is there already, and a login's own username and password stay where they belong.
    @Test func aSectionTakesNothingFromWhatStandsBesideIt() throws {
        let fields = [
            #"{"k":"monthYear","n":"expiry","t":"expiry","v":201911}"#,
            #"{"k":"string","n":"username","t":"username","v":"ann"}"#,
            #"{"k":"concealed","n":"password","t":"password","v":"pw"}"#,
        ].joined(separator: ",")
        let secure = #""username":"ann","password":"pw","sections":[{"fields":[\#(fields)]}],"expiry_mm":"12","expiry_yy":"2019""#
        let login = try login(item("passwords.Password", secure: secure))

        #expect(login.username.value == "ann" && login.password.value == "pw")
        #expect(login.customFields.value.filter { $0.name.hasPrefix("expiry_") } == [secret("expiry_mm", "12")])
    }

    @Test func aFolderInTheTrashCountsAsTrash() throws {
        let lines = [item(secure: bob),
                     #"{"uuid":"F","typeName":"system.folder.Regular","title":"Old","trashed":true}"#]
        let preview = try preview(lines)

        #expect(preview.trashed == 1)
        #expect(preview.notImported(choices: [:]) == [.init(nil, .folder("Old", trashed: true))])
    }

    @Test func aDamagedLineIsToldByItsNumberAndTheOthersAreImported() throws {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data([
            item(title: "One", secure: bob), Self.separator, #"{"uuid":"cut"#, Self.separator, "[1]", #"{"a":1}"#, "",
            item(title: "Two", secure: bob), Self.separator, "",
        ].joined(separator: "\r\n").utf8) + Data([0x7B, 0xFF, 0x7D])
        let preview = try LoginImport(onePif: data).preview(against: [])

        #expect(preview.added.map(\.draft.title) == ["One", "Two"])
        #expect(preview.unreadable.count == 4)
        #expect(preview.unreadable.compactMap { preview.names[$0] } == ["Line 3", "Line 5", "Line 6", "Line 10"])
    }

    @Test(arguments: [
        "", "not json\n***x***\n", #"{"encrypted":false,"items":[]}"#,
        #"{"uuid":"F","typeName":"system.folder.Regular","title":"Only"}"#,
    ])
    func aFileWithoutAReadableItemIsRefused(text: String) {
        #expect(throws: OnePasswordFileError.noItems) { try LoginImport(onePif: Data(text.utf8)) }
    }

    @Test func moreItemsThanTheLimitAreRefused() {
        let data = Data(String(repeating: "{\"secureContents\":{}}\n", count: LoginImport.rowLimit + 1).utf8)

        #expect(throws: OnePasswordFileError.tooManyItems) { try LoginImport(onePif: data) }
    }

    @Test func unknownKeysAreListedByNameAndAnOrdinaryItemListsNothing() throws {
        #expect(try omitted([item(top: #""folderUuid":"gone","locationKey":"a.example""#, secure: bob)]).isEmpty)
        #expect(try omitted([item(top: #""newKey":"hidden","openContents":{"other":"x","none":""}"#, secure: bob)])
            == [.init(1, .unknown("newKey")), .init(1, .unknown("other"))])
    }

    @Test func attachedFilesAreNamedAndOnlyNamed() throws {
        let lines = [item(secure: bob), #"{"uuid":"T","typeName":"webforms.WebForm","trashed":true}"#]
        let contents = try read(lines, attached: ["A1": ["scan.pdf", "key.txt"], "T": ["old.bin"], "zz": ["lost.doc"]])
        let preview = contents.preview(against: [])

        #expect(preview.onePif == .folder && preview.isFromOnePassword)
        #expect(preview.attachments == [.init(number: 1, file: "scan.pdf"), .init(number: 1, file: "key.txt")])
        #expect(preview.added.first?.draft.customFields == [plain("Attached files", "scan.pdf\nkey.txt")])
        #expect(preview.notImported(choices: [:]).filter { $0.number == nil } == [.init(nil, .attachment("lost.doc"))])
        #expect(try read(lines).preview(against: []).onePif == .file)
    }

    @Test func attachedFilesOfNoItemAreCountedToo() throws {
        let lines = [item(secure: bob)]

        #expect(try read(lines, attached: ["A1": ["scan.pdf"], "": ["loose.txt"]]).preview(against: []).attachedFiles == 2)
        #expect(try read(lines, attached: ["zz": ["lost.doc"]]).preview(against: []).attachedFiles == 1)
    }

    @Test func aWebFormFieldKeepsItsNameWhateverItsValue() throws {
        let login = try login(item(secure: #""fields":[{"name":"pin","value":1234},{"id":"f2","value":true},{"value":7}]"#))

        #expect(login.customFields.value.map(\.name) == ["pin", "f2", "Web form field"])
        #expect(login.customFields.value.first == secret("pin", "1234"))
    }

    /// Swift's `==` takes both spellings of an accented letter for the same text, and a server does not.
    @Test func aValueInAnotherSpellingIsNotTheSame() throws {
        let one = "\u{E9}", two = "e\u{301}"
        let server = try login(item("wallet.computer.UnixServer", secure: #""password":"\#(two)","sections":["#
            + #"{"fields":[{"k":"concealed","n":"password","t":"password","v":"\#(one)"}]}]"#))
        #expect(server.customFields.value.map { Array($0.value.utf8) } == [Array(one.utf8), Array(two.utf8)])

        let mail = try login(item(secure: #""username":"\#(two)","fields":["#
            + #"{"designation":"username","name":"u","value":"\#(one)"}]"#))
        #expect(mail.username.value.hasSameBytes(as: one))
        #expect(mail.customFields.value.map { Array($0.value.utf8) } == [Array(two.utf8)])

        let site = try login(item(secure: #""password":"\#(two)","fields":["#
            + #"{"designation":"password","name":"p","value":"\#(one)"}]"#))
        #expect(site.password.value.hasSameBytes(as: one))
        #expect(site.customFields.value.map { Array($0.value.utf8) } == [Array(two.utf8)])

        let (first, second) = ("https://a.example/caf\(one)", "https://a.example/caf\(two)")
        let both = item(top: #""location":"\#(first)""#, secure: bob + #","URLs":[{"url":"\#(first)"},{"url":"\#(second)"}]"#)
        #expect(try login(both).urls.value.hasSameBytes(as: [first, second]))
        let form = try login(item(top: #""location":"\#(first)""#, secure: bob + #","htmlAction":"\#(second)""#))
        #expect(form.urls.value.hasSameBytes(as: [first]))
        #expect(form.customFields.value.map(\.name) == ["Form address"])
        #expect(form.customFields.value.first?.value.hasSameBytes(as: second) == true)
    }

    @Test func anUnknownKeyIsListedOncePerItem() throws {
        let fields = (1...3).map { #"{"k":"string","n":"n\#($0)","t":"t\#($0)","v":"v\#($0)","odd":1}"# }.joined(separator: ",")
        let line = item(secure: #""sections":[{"fields":[\#(fields)]}]"#)

        #expect(try omitted([line, line.replacingOccurrences(of: "A1", with: "A2").replacingOccurrences(of: "v1", with: "w1")])
            == [.init(1, .unknown("odd")), .init(2, .unknown("odd"))])
    }

    @Test func theCSVFileAndThenThisOneDoubleNothingAndAThirdImportAddsNothing() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://a.example"], username: "bob",
                                               password: "pw")])
        let lines = [item(top: #""location":"https://a.example""#,
                          secure: bob + #","passwordHistory":[{"value":"old","time":1610000000}]"#)]

        let preview = try preview(lines, vault.credentials)
        #expect(preview.added.isEmpty && preview.completions.count == 1)
        vault.apply(preview.batch(choices: [:]))
        #expect(vault.credentials.map { $0.passwordHistory.map(\.password) } == [["old"]])

        let again = try self.preview(lines, vault.credentials)
        #expect(again.added.isEmpty && again.completions.isEmpty && again.alreadySaved == [1])
    }
}
