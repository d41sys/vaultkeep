import Foundation
import Testing
@testable import VaultCore

@Suite struct OnePuxTests {
    private typealias File = OnePuxFile

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func preview(_ items: [String], _ vault: UnlockedVault) throws -> ImportPreview {
        try LoginImport(onePux: File.archive(items: items)).preview(against: vault.items)
    }

    /// The logins an import of `items` into an empty vault adds.
    private func imported(_ items: [String]) throws -> [Credential] {
        let vault = try vault()
        vault.apply(try preview(items, vault).batch(choices: [:]))
        return vault.items
    }

    private func login(_ items: String...) throws -> Credential {
        let logins = try imported(items)
        #expect(logins.count == 1)
        return try #require(logins.first)
    }

    private func secret(_ name: String, _ value: String) -> CustomField {
        CustomField(name: name, value: value, isSecret: true)
    }

    // MARK: The mapping table, row by row

    @Test(arguments: ["001", "005"])
    func loginAndPasswordItemsAreLogins(category: String) throws {
        let details = category == "005" ? #""password":"pw""# : File.login(username: "bob", password: "pw")
        let login = try login(File.item(category: category, details: details))

        #expect(login.password.value == "pw")
        #expect(login.username.value == (category == "005" ? "" : "bob"))
        #expect(login.tags.value.isEmpty && login.customFields.value.isEmpty)
    }

    @Test func titleAddressesNotesFavoriteAndTagsAreTheSameFields() throws {
        let login = try login(File.item(
            title: "Mail", url: "https://mail.example/", favorite: 1,
            overview: #""urls":[{"label":"","url":"https://mail.example/"},{"label":"two","url":"https://other.example"}],"tags":["work","home"]"#,
            details: #""notesPlain":"line one\nline two""#))

        #expect(login.title.value == "Mail")
        #expect(login.urls.value == ["https://mail.example/", "https://other.example"])
        #expect(login.notes.value == "line one\nline two")
        #expect(login.favorite.value)
        #expect(login.tags.value == ["work", "home"])
    }

    @Test func usernameAndPasswordAreTakenByDesignation() throws {
        let details = """
        "loginFields":[
        {"value":"pw","id":"","name":"username","fieldType":"T","designation":"password"},
        {"value":"bob","id":"","name":"password","fieldType":"P","designation":"username"}]
        """
        let login = try login(File.item(details: details))

        #expect(login.username.value == "bob" && login.password.value == "pw")
    }

    @Test func theFirstUsableOneTimePasswordIsTheCodeAndTheOthersAreSecretFields() throws {
        let section = File.section("Codes", [
            ("broken", #"{"totp":"not a secret!"}"#),
            ("first", #"{"totp":"otpauth://totp/x?secret=JBSWY3DPEHPK3PXP"}"#),
            ("second", #"{"totp":"GEZDGNBVGY3TQOJQ"}"#),
        ])
        let items = [File.item(details: #""sections":[\#(section)]"#)]
        let preview = try preview(items, vault())
        let login = try login(items[0])

        #expect(login.totpSecret.value == "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP")
        #expect(login.customFields.value == [secret("broken", "not a secret!"), secret("second", "GEZDGNBVGY3TQOJQ")])
        #expect(preview.unusableCodes == [1])
        #expect(preview.names[1] == "Example")
    }

    @Test func oldPasswordsArriveWithTheirDatesAndOnlyTheNewestFifty() throws {
        let history = (1...55).map { #"{"value":"old \#($0)","time":\#(1_400_000_000 + $0)}"# }.joined(separator: ",")
        let login = try login(File.item(details: File.login(username: "bob", password: "new")
            + #","passwordHistory":[\#(history)]"#))

        #expect(login.passwordHistory.map(\.password) == (6...55).reversed().map { "old \($0)" })
        #expect(login.passwordHistory.first?.stamp.date == Date(timeIntervalSince1970: 1_400_000_054))
    }

    @Test func concealedFieldsCardNumbersAndOtherWebFormFieldsAreSecret() throws {
        let section = File.section("More", [("PIN", #"{"concealed":"1234"}"#),
                                            ("card", #"{"creditCardNumber":"4111111111111111"}"#),
                                            ("empty", #"{"concealed":""}"#)])
        let details = """
        "loginFields":[{"value":"acme","id":"","name":"company","fieldType":"T"},
        {"value":"","id":"","name":"nothing","fieldType":"T"}],"sections":[\(section)]
        """
        let login = try login(File.item(details: details))

        #expect(login.customFields.value == [secret("company", "acme"), secret("PIN", "1234"),
                                             secret("card", "4111111111111111")])
    }

    @Test func otherFieldsAreCustomFieldsNamedAfterSectionAndFieldIfNamesRepeat() throws {
        let first = File.section("Home", [("phone", #"{"phone":"555"}"#), ("since", #"{"date":1614298956}"#),
                                          ("until", #"{"monthYear":202512}"#), ("kind", #"{"menu":"a"}"#)])
        let second = File.section("Work", [
            ("phone", #"{"phone":"777"}"#), ("mail", #"{"email":{"email_address":"a@b.example","provider":null}}"#),
            ("site", #"{"url":"https://s.example"}"#), ("name", #"{"string":"Bob"}"#),
            ("where", #"{"address":{"street":"1 Road","city":"Town","state":"","zip":"99","country":"gb"}}"#),
        ])
        let login = try login(File.item(details: #""sections":[\#(first),\#(second)]"#))

        #expect(login.customFields.value.map { [$0.name, $0.value] } == [
            ["Home: phone", "555"], ["since", "2021-02-26"], ["until", "2025-12"], ["kind", "a"],
            ["Work: phone", "777"], ["mail", "a@b.example"], ["site", "https://s.example"], ["name", "Bob"],
            ["where", "1 Road, Town, 99, gb"],
        ])
        #expect(!login.customFields.value.contains { $0.isSecret })
    }

    @Test(arguments: [("004", "identity"), ("101", "bank account"), ("110", "server"), ("999", "1Password item")])
    func everyOtherItemTypeIsALoginWithoutUsernameOrPasswordTaggedWithItsType(category: String, tag: String) throws {
        let section = File.section("", [("username", #"{"string":"root"}"#), ("password", #"{"concealed":"pw"}"#)])
        let details = File.login(username: "bob", password: "web") + #","sections":[\#(section)],"password":"other""#
        let login = try login(File.item(category: category, title: "Thing", url: "", details: details))

        #expect(login.username.value.isEmpty && login.password.value.isEmpty)
        #expect(login.tags.value == [tag])
        #expect(Set(login.customFields.value.map(\.value)) == ["bob", "web", "root", "pw", "other"])
        #expect(login.customFields.value.filter { $0.isSecret }.count == 4)
    }

    @Test func theVaultNameIsATagOnlyIfTheFileHasMoreThanOneVault() throws {
        let one = try LoginImport(onePux: File.archive(items: [File.item()])).preview(against: [])
        #expect(one.added.map(\.draft.tags) == [[]])

        let two = File.data([("Personal", [File.item(title: "A")]), ("Work", [File.item(title: "B")])])
        let preview = try LoginImport(onePux: File.archive(two)).preview(against: [])
        #expect(preview.added.map(\.draft.tags) == [["Personal"], ["Work"]])
    }

    @Test(arguments: ["001", "002", "003", "110"])
    func archivedItemsGoToTheArchive(category: String) throws {
        let item = try login(File.item(category: category, state: "archived"))

        #expect(item.archived.value)
        #expect(!item.tags.value.contains("archived"))
        #expect(try !login(File.item(category: category)).archived.value)
    }

    @Test func aSecureNoteIsASecureNote() throws {
        let section = File.section("", [("room", #"{"string":"12"}"#)])
        let note = try login(File.item(category: "003", title: "Nhà", url: "", overview: #""tags":["home"]"#,
                                       details: #""notesPlain":"Khoá cửa\nsố 12","sections":[\#(section)]"#))

        #expect(note.kind == .note)
        #expect(note.title.value == "Nhà" && note.notes.value == "Khoá cửa\nsố 12")
        #expect(note.tags.value == ["home"])
        #expect(note.customFields.value.map(\.value) == ["12"])
    }

    /// Titles are in every list, and the first line can be the secret.
    @Test func anUntitledNoteIsNotNamedByItsTextAndFoundAgain() throws {
        func note(_ text: String, favorite: Int = 0) -> String {
            File.item(category: "003", title: "", url: "", favorite: favorite, details: #""notesPlain":"\#(text)""#)
        }
        let vault = try vault()
        vault.apply(try preview([note("1111-2222"), note("3333")], vault).batch(choices: [:]))

        #expect(vault.items.map(\.title.value) == ["Secure Note", "Secure Note"])
        #expect(try preview([note("1111-2222"), note("3333")], vault).alreadySaved == [1, 2])
        // Having no title makes no two notes the same one; having the same text does.
        #expect(try preview([note("4444")], vault).added.count == 1)
        #expect(try preview([note("3333", favorite: 1)], vault).completions.map(\.differences) == [[.favorite]])
    }

    /// The card is saved as the login version 0.1 made of it. A password that joins it has no place in a card.
    @Test(arguments: [false, true])
    func aCardMadeOfSeveralRowsKeepsAPasswordAsAField(passwordFirst: Bool) throws {
        func card(_ more: String) -> String {
            File.item(category: "002", title: "Visa", url: "", details: #"""
                "sections":[{"title":"","name":"","fields":[
                {"title":"number","id":"ccnum","value":{"creditCardNumber":"4111111111111111"}}\#(more)]}]
                """#)
        }
        let old = try vault([CredentialDraft(title: "Visa", customFields: [secret("number", "4111111111111111")], tags: ["credit card"])])
        let rows = [card(#",{"title":"limit","id":"limit","value":{"string":"100"}}"#),
                    File.item(category: "005", title: "Visa", url: "", details: #""password":"hunter2""#)]
        let preview = try preview(passwordFirst ? rows.reversed() : rows, old)

        let choices = Dictionary(uniqueKeysWithValues: (preview.completions + preview.conflicts).map { ($0.number, ConflictChoice.add) })
        let made = (preview.batch(choices: choices).added).map(\.draft)
        #expect(made.filter { $0.kind == .card }.map(\.card.number) == ["4111111111111111"])
        #expect(made.allSatisfy { $0.kind == .login || $0.password.isEmpty })
        #expect(made.contains { $0.password == "hunter2" || $0.customFields.contains { $0.value == "hunter2" && $0.isSecret } })
    }

    private static let card = File.item(category: "002", title: "Visa", url: "", details: #"""
        "notesPlain":"blue","sections":[{"title":"","name":"","fields":[
        {"title":"tên","id":"cardholder","value":{"string":"NGUYỄN A"}},
        {"title":"type","id":"type","value":{"creditCardType":"visa"}},
        {"title":"number","id":"ccnum","value":{"creditCardNumber":"4111111111111111"}},
        {"title":"verification number","id":"cvv","value":{"concealed":"032"}},
        {"title":"expiry date","id":"expiry","value":{"monthYear":202708}},
        {"title":"valid from","id":"validFrom","value":{"monthYear":202008}}]},
        {"title":"Details","name":"details","fields":[{"title":"PIN","id":"pin","value":{"concealed":"0077"}},
        {"title":"limit","id":"creditLimit","value":{"string":"100"}}]}]
        """#)

    @Test func aCreditCardIsACardAndWhatHasNoPlaceIsAField() throws {
        let card = try login(Self.card)

        #expect(card.kind == .card)
        #expect(card.card?.details == CardDetails(holder: "NGUYỄN A", number: "4111111111111111", expiry: "08/2027",
                                                  code: "032", pin: "0077"))
        #expect(card.customFields.value.map { "\($0.name)=\($0.value)" } == ["type=visa", "valid from=2020-08", "limit=100"])
        #expect(card.notes.value == "blue" && card.tags.value.isEmpty)
    }

    /// The vault as version 0.1 left it after this file: everything a login, with a tag for what it was.
    @Test func whatVersionOneImportedAsLoginsIsNotAddedAgain() throws {
        let items = [Self.card, File.item(category: "003", title: "Nhà", url: "", state: "archived", details: #""notesPlain":"one""#),
                     File.item(state: "archived", details: File.login(username: "bob", password: "pw"))]
        func field(_ name: String, _ value: String, _ isSecret: Bool) -> CustomField { .init(name: name, value: value, isSecret: isSecret) }
        let old = try vault([
            CredentialDraft(title: "Visa", notes: "blue", customFields: [
                field("tên", "NGUYỄN A", false), field("type", "visa", false), field("number", "4111111111111111", true),
                field("verification number", "032", true), field("expiry date", "2027-08", false),
                field("valid from", "2020-08", false), field("PIN", "0077", true), field("limit", "100", false),
            ], tags: ["credit card"]),
            CredentialDraft(title: "Nhà", notes: "one", tags: ["secure note", "archived"]),
            CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", password: "pw", tags: ["archived"]),
        ])

        let again = try preview(items, old)
        #expect(again.alreadySaved == [1, 2, 3])
        #expect(again.added.isEmpty && again.conflicts.isEmpty && again.completions.isEmpty)
        #expect(again.notImported(choices: [:]).isEmpty)

        // One that 1Password changed since is an update of the old login, and a secure note if the user wants both.
        let changed = File.item(category: "003", title: "Nhà", url: "", details: #""notesPlain":"two""#)
        let conflict = try preview([changed], old)
        #expect(conflict.added.isEmpty && conflict.conflicts.map(\.canUpdate) == [true])
        #expect(conflict.batch(choices: [1: .add]).added.map(\.draft.kind) == [.note])
        old.apply(conflict.batch(choices: [1: .update]))
        #expect(old.items.count == 3)
        #expect(old.items.contains { $0.title.value == "Nhà" && $0.kind == .login && $0.notes.value == "two" })
        #expect(try preview([changed], old).alreadySaved == [1])
    }

    @Test func aSecureNoteIsNotTakenForALoginOfThatName() throws {
        let vault = try vault([CredentialDraft(title: "GitHub", urls: ["https://github.com"], password: "pw")])

        let preview = try preview([File.item(category: "003", title: "GitHub", url: "", details: #""notesPlain":"codes""#)], vault)

        #expect(preview.added.map(\.draft.kind) == [.note])
    }

    /// Without the tag that version 0.1 gave, or with a code of its own, a login of that name is not the note.
    @Test(arguments: [CredentialDraft(title: "Home", notes: "mine"), CredentialDraft(title: "Home", totpSecret: "JBSWY3DPEHPK3PXP"),
                      CredentialDraft(title: "Home", tags: ["wireless router"]),
                      CredentialDraft(title: "Home", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["secure note"])])
    func aSecureNoteIsNotPutIntoALoginWithoutAPassword(login: CredentialDraft) throws {
        let preview = try preview([File.item(category: "003", title: "Home", url: "", details: #""notesPlain":"codes""#)], vault([login]))

        #expect(preview.added.map(\.draft.kind) == [.note])
        #expect(preview.completions.isEmpty && preview.conflicts.isEmpty)
    }

    /// The archive is not a tag, and the user keeps the item where it is.
    @Test func archivingANoteInTheFileDoesNotTagItsOldLogin() throws {
        let vault = try vault([CredentialDraft(title: "Home", notes: "codes", tags: ["secure note"])])
        let item = File.item(category: "003", title: "Home", url: "", state: "archived", details: #""notesPlain":"codes""#)

        #expect(try preview([item], vault).alreadySaved == [1])
    }

    @Test func twoNotesOfOneTitleAreBothKeptAndAChangedOneIsAConflict() throws {
        func note(_ text: String) -> String { File.item(category: "003", title: "Code", url: "", details: #""notesPlain":"\#(text)""#) }
        let vault = try vault()
        vault.apply(try preview([note("one"), note("two")], vault).batch(choices: [:]))
        #expect(vault.items.map(\.notes.value).sorted() == ["one", "two"])
        #expect(try preview([note("one"), note("two")], vault).alreadySaved == [1, 2])

        let changed = try preview([note("three")], vault)
        #expect(changed.added.isEmpty)
        #expect(changed.conflicts.map(\.differences) == [[.notes]])
    }

    @Test(arguments: ["08/27", "8/2027", "08 / 27"])
    func anExpiryDateIsTheSameHoweverItIsWritten(saved: String) throws {
        let vault = try vault()
        vault.apply(try preview([Self.card], vault).batch(choices: [:]))
        let card = try #require(vault.items.first)
        var draft = CredentialDraft(card)
        draft.card.expiry = saved
        try vault.update(card.id, to: draft)
        #expect(try preview([Self.card], vault).alreadySaved == [1])

        draft.card.expiry = "09/27"
        try vault.update(card.id, to: draft)
        let other = try preview([Self.card], vault)
        #expect(other.conflicts.map(\.replaced) == [[.cardExpiry]])
    }

    @Test func cardsAreComparedByTheirValues() throws {
        func row(_ title: String, _ card: CardDetails) throws -> ImportPreview {
            let source = try vault([CredentialDraft(title: title, kind: .card, card: card)])
            return try LoginImport(CSVExport.data(source.items)).preview(against: saved.items)
        }
        let saved = try vault([CredentialDraft(title: "Visa", kind: .card, card: CardDetails(number: "4111 1111 1111 1111", code: "1"))])

        #expect(try row("Visa", CardDetails(number: "4111111111111111", code: "1")).alreadySaved == [2])
        #expect(try row("Visa", CardDetails(number: "5555555555554444", code: "1")).added.count == 1)
        #expect(try row("Visa", CardDetails(number: "4111111111111111", pin: "9")).completions.map(\.differences) == [[.cardPIN]])
        let other = try row("Visa", CardDetails(number: "4111111111111111", code: "2"))
        #expect(other.conflicts.map(\.differences) == [[.cardCode]])
        #expect(other.conflicts.map(\.replaced) == [[.cardCode]])

        saved.apply(other.batch(choices: [2: .update]))
        #expect(saved.items.map(\.card?.code.value) == ["2"])
        #expect(saved.items[0].customFields.value == [secret("Previous security code", "1")])
    }

    @Test(arguments: [(#""trashed":true"#, "active"), ("", "trashed")])
    func itemsInTheTrashAreLeftOutAndCounted(extra: String, state: String) throws {
        let preview = try preview([File.item(state: state, extra: extra), File.item(title: "Kept")], vault())

        #expect(preview.trashed == 1)
        #expect(preview.added.map(\.draft.title) == ["Kept"])
    }

    @Test func attachedFilesAreNamedInThePreviewAndInACustomField() throws {
        let section = File.section("", [("scan", #"{"file":{"fileName":"scan.pdf","documentId":"d1","decryptedSize":9}}"#)])
        let items = [
            File.item(details: #""sections":[\#(section)]"#),
            File.item(category: "006", title: "Passport", url: "",
                      details: #""documentAttributes":{"fileName":"passport.png","documentId":"d2","decryptedSize":1}"#),
            #"{"file":{"attrs":{},"path":"files/d3___photo.jpg"}}"#,
        ]
        let preview = try preview(items, vault())

        #expect(preview.attachments.map(\.file) == ["scan.pdf", "passport.png", "photo.jpg"])
        #expect(preview.attachments.map { preview.names[$0.number] } == ["Example", "Passport", "photo.jpg"])
        #expect(preview.added.map { $0.draft.customFields.map(\.value) } == [["scan.pdf"], ["passport.png"], ["photo.jpg"]])
        #expect(preview.added.allSatisfy { $0.draft.customFields.allSatisfy { $0.name == "Attached files" } })
    }

    // MARK: Damage and the unknown

    @Test func unknownAndDamagedFieldsAreKeptAsSecretFields() throws {
        let section = File.section("S", [("key", #"{"sshKey":{"privateKey":"made up"}}"#),
                                         ("new", #"{"hologram":"x"}"#), ("bad", #"{"date":"soon"}"#),
                                         ("two", #"{"string":"a","concealed":"b"}"#), ("bare", #""plain""#),
                                         ("far", #"{"date":100000000000}"#)])
        let details = """
        "loginFields":[{"value":5,"name":"n","designation":"username"},"loose",
        {"value":"pw","name":"p","designation":"password"}],
        "sections":[\(section),7],"passwordHistory":[{"value":9}],"notesPlain":["a"]
        """
        let login = try login(File.item(details: details))

        #expect(login.password.value == "pw")
        #expect(login.customFields.value.allSatisfy { $0.isSecret })
        #expect(login.customFields.value.map(\.value) == [
            #"["a"]"#, "5", "loose", #"{"sshKey":{"privateKey":"made up"}}"#, #"{"hologram":"x"}"#, "soon",
            #"{"concealed":"b","string":"a"}"#, "plain", "100000000000", "7", #"{"value":9}"#,
        ])
    }

    /// The format may grow. What is new is named, and its value, which may be a secret, is not shown.
    @Test func anUnknownKeyIsListedByName() throws {
        let item = File.item(overview: #""subtitle":"bob","ps":100,"new":"hidden","none":null"#,
                             details: #""other":{"secret":"hidden"},"empty":[]"#, extra: #""comments":["hidden"]"#)
        let preview = try preview([item], vault())

        #expect(preview.added.count == 1)
        #expect(preview.notImported(choices: [:]) == ["comments", "new", "other"].map { .init(1, .unknown($0)) })
    }

    /// The export as the format page shows it, with what is given added at that level above the items.
    private func export(file: String = "", account: String = "", accountAttributes: String = "", vault: String = "",
                        description: String = "") -> Data {
        File.archive(Data("""
        {\(file)"accounts":[{\(account)"attrs":{\(accountAttributes)"accountName":"Wendy","name":"Wendy","avatar":"a.png",
        "email":"wendy@example.com","uuid":"D4RI","domain":"https://my.1password.com/"},
        "vaults":[{\(vault)"attrs":{"uuid":"rr3l","desc":"\(description)","avatar":"pic.png","name":"Home","type":"P"},
        "items":[\(File.item())]}]}]}
        """.utf8))
    }

    private func omissions(_ archive: Data) throws -> [Omission] {
        try LoginImport(onePux: archive).preview(against: []).notImported(choices: [:])
    }

    @Test func anOrdinaryExportListsNothingOfItsAccountAndVault() throws {
        #expect(try omissions(export()).isEmpty)
    }

    @Test func aVaultsDescriptionIsListedUnderItsName() throws {
        #expect(try omissions(export(description: "Alarm code 1234"))
            == [.init(nil, .outsideItems("Vault “Home”", key: nil))])
    }

    @Test(arguments: [
        ("File", #""new":"hidden","#, "", "", ""),
        ("Account", "", #""new":"hidden","#, "", ""),
        ("Account", "", "", #""new":"hidden","#, ""),
        ("Vault “Home”", "", "", "", #""new":"hidden","#),
    ])
    func anUnknownKeyAboveTheItemsIsListedByName(place: String, file: String, account: String, attributes: String,
                                                 vault: String) throws {
        #expect(try omissions(export(file: file, account: account, accountAttributes: attributes, vault: vault))
            == [.init(nil, .outsideItems(place, key: "new"))])
    }

    @Test func anEmailAddressWithMoreToItStaysWhole() throws {
        func field(_ email: String) -> String {
            File.item(details: #""sections":[\#(File.section("", [("mail", #"{"email":\#(email)}"#)]))]"#)
        }
        let plain = try login(field(#"{"email_address":"a@b.example","provider":null}"#))
        #expect(plain.customFields.value.map(\.value) == ["a@b.example"])
        let more = try login(field(#"{"email_address":"a@b.example","provider":"x"}"#))
        #expect(more.customFields.value == [secret("mail", #"{"email_address":"a@b.example","provider":"x"}"#)])
    }

    /// Those over the limit are one field of the item, and as many are missing where that is refused.
    @Test func fieldsOverTheLimitAreCountedOneByOne() throws {
        let fields = (0..<1500).map { ("Field \($0)x", #"{"concealed":"\#($0)"}"#) }
        let item = File.item(details: File.login(username: "bob", password: "pw") + #","sections":[\#(File.section("", fields))]"#)

        #expect(try preview([item], vault([bob])).notImported(choices: [:]) == [.init(1, .fields(500))])
    }

    @Test func anItemThatIsNoObjectIsCountedAndTheOthersArrive() throws {
        let preview = try preview(["17", "{}", File.item()], vault())

        #expect(preview.unreadable == [1, 2])
        #expect(preview.added.count == 1)
    }

    @Test(arguments: ["", "not json", "[]", #"{"accounts":{}}"#, #"{"accounts":[{}]}"#,
                      #"{"accounts":[{"vaults":[{"attrs":{}}]}]}"#, #"{"accounts":[{"vaults":[{"items":[]}]}]"#])
    func damagedDataRefusesTheFile(json: String) {
        #expect(throws: OnePasswordFileError.damagedData) { try LoginImport(onePux: File.archive(Data(json.utf8))) }
    }

    @Test func moreThanTwentyThousandItemsAreRefused() throws {
        let items = Array(repeating: "{}", count: LoginImport.rowLimit + 1)
        #expect(throws: OnePasswordFileError.tooManyItems) { try LoginImport(onePux: File.archive(items: items)) }
    }

    @Test func noMessageAboutAFileCarriesAValue() {
        // The errors have no room for one.
        let errors: [OnePasswordFileError] = [.damagedArchive, .encrypted, .notAnExport, .damagedData, .tooLarge,
                                              .fileTooLarge, .tooManyItems]
        for error in errors { #expect(Mirror(reflecting: error).children.isEmpty) }
    }

    // MARK: Duplicates and completing

    private static let passwords = """
    "passwordHistory":[{"value":"before","time":1500000000}],
    "sections":[{"title":"More","name":"s","fields":[{"title":"PIN","id":"p","value":{"concealed":"1234"}}]}]
    """

    /// 1Password's CSV file has no custom fields and no old passwords.
    @Test func theOnePuxAfterTheCSVCompletesTheLoginsAndAThirdImportAddsNothing() throws {
        let csv = """
        Title,Url,Username,Password,OTPAuth,Favorite,Archived,Tags,Notes
        Example,https://example.com,bob,pw,,false,false,,hello

        """
        let vault = try vault()
        let table = try CSVTable(Data(csv.utf8))
        var assignment = ColumnAssignment(suggestedFor: table.columns)
        assignment.firstRowIsNames = true
        vault.apply(try LoginImport(table, assignment: assignment).preview(against: []).batch(choices: [:]))
        #expect(vault.credentials.count == 1)
        let item = File.item(favorite: 1, overview: #""tags":["work"]"#,
                             details: File.login(username: "bob", password: "pw") + #","notesPlain":"hello","# + Self.passwords)

        let second = try preview([item], vault)
        #expect(second.added.isEmpty && second.conflicts.isEmpty && second.alreadySaved.isEmpty)
        #expect(second.completions.map(\.differences) == [[.customFields, .tags, .favorite]])
        #expect(second.completions.map(\.addsOldPasswords) == [true])
        vault.apply(second.batch(choices: [:]))

        let login = try #require(vault.credentials.first)
        #expect(vault.credentials.count == 1)
        #expect(login.password.value == "pw" && login.passwordHistory.map(\.password) == ["before"])
        #expect(login.customFields.value.contains(secret("PIN", "1234")))
        #expect(login.tags.value == ["work"] && login.favorite.value)

        let third = try preview([item], vault)
        #expect(third.alreadySaved == [1])
        #expect(third.added.isEmpty && third.completions.isEmpty && third.conflicts.isEmpty)
    }

    @Test func aLoginIsNotAlreadySavedWithoutItsOldPasswords() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let preview = try preview([File.item(details: File.login(username: "bob", password: "pw")
            + #","passwordHistory":[{"value":"before","time":1500000000}]"#)], vault)

        #expect(preview.alreadySaved.isEmpty)
        #expect(preview.completions.map(\.differences) == [[]])
        #expect(preview.completions.map(\.addsOldPasswords) == [true])
    }

    /// 1Password says when a password stopped being used; VaultKeep shows when it was set.
    @Test func anOldPasswordIsDatedWhenTheOneBeforeItStopped() throws {
        let history = #","passwordHistory":[{"value":"first","time":1650000000},{"value":"third","time":1750000000},"#
            + #"{"value":"second","time":1700000000}]"#
        let login = try login(File.item(details: File.login(username: "bob", password: "pw") + history))

        #expect(login.passwordHistory.map(\.password) == ["third", "second", "first"])
        // The item of the file was made in 2021, after the first change: the oldest one has that date.
        #expect(login.passwordHistory.map { $0.stamp.millis / 1000 } == [1_700_000_000, 1_650_000_000, 1_614_298_956])
    }

    @Test func anOldPasswordWithoutAKnownDateHasNone() throws {
        let item = #"{"categoryUuid":"001","overview":{"title":"Example"},"details":{"passwordHistory":[{"value":"a"}]}}"#
        let login = try login(item)

        #expect(login.passwordHistory.map(\.stamp.millis) == [0])
    }

    @Test func anItemWithOnlyOldPasswordsIsImportedOnce() throws {
        let item = File.item(title: "", url: "", details: #""passwordHistory":[{"value":"before","time":1500000000}]"#)
        let vault = try vault()
        vault.apply(try preview([item], vault).batch(choices: [:]))

        #expect(vault.credentials.map(\.title.value) == ["Old passwords"])
        #expect(vault.credentials.first?.passwordHistory.map(\.password) == ["before"])
        #expect(try preview([item], vault).added.isEmpty)
    }

    /// Imported old passwords take only the free places: none saved here is pushed out.
    @Test(arguments: [ConflictChoice.update, .skip])
    func oldPasswordsFillOnlyTheFreePlacesOfTheHistory(choice: ConflictChoice) throws {
        func item(_ names: [String], password: String) -> String {
            let history = names.enumerated().map { #"{"value":"\#($1)","time":\#(1_700_000_000 + $0)}"# }
                .joined(separator: ",")
            return File.item(details: File.login(username: "bob", password: password) + #","passwordHistory":[\#(history)]"#)
        }
        let vault = try vault()
        vault.apply(try preview([item((1...49).map { "saved \($0)" }, password: "pw")], vault).batch(choices: [:]))
        let second = item((1...5).map { "file \($0)" }, password: "pw")

        let completion = try preview([second], vault)
        #expect(completion.completions.map(\.oldPasswordsLeftOut) == [4])
        vault.apply(completion.batch(choices: [1: choice]))

        let history = try #require(vault.credentials.first).passwordHistory.map(\.password)
        #expect(history.filter { $0.hasPrefix("saved") }.count == 49)
        #expect(history.filter { $0.hasPrefix("file") } == (choice == .skip ? [] : ["file 5"]))
        #expect(completion.notImported(choices: [1: choice])
            == [.init(1, choice == .update ? .oldPasswords(4) : .skipped)])
        if choice == .update {
            // With the history full the login cannot take the rest: a second import does nothing unless asked.
            let again = try preview([second], vault)
            #expect(again.completions.isEmpty)
            #expect(again.conflicts.map(\.choices) == [[.add, .skip]])
            #expect(again.conflicts.map(\.defaultChoice) == [.skip])
            #expect(again.batch(choices: [:]).added.isEmpty)
            #expect(again.notImported(choices: [:]) == [.init(1, .oldPasswords(4))])
        }
    }

    /// Both are cards without username and password, told apart by a custom field alone.
    @Test(arguments: ["number", "verification"])
    func twoCardsThatDifferOnlyInCustomFieldsAreBothKept(secondField: String) throws {
        func card(_ field: String, _ number: String) -> String {
            File.item(category: "002", title: "Visa", url: "",
                      details: #""sections":[\#(File.section("", [(field, #"{"creditCardNumber":"\#(number)"}"#)]))]"#)
        }
        let cards = [card("number", "4111"), card(secondField, "4222")]
        let vault = try vault()
        vault.apply(try preview(cards, vault).batch(choices: [:]))
        #expect(vault.items.count == 2)
        #expect(try preview(cards, vault).alreadySaved == [1, 2])

        // Also when the vault has only one of them.
        let other = try self.vault()
        other.apply(try preview([cards[0]], other).batch(choices: [:]))
        let second = try preview(cards, other)
        #expect(second.completions.isEmpty)
        other.apply(second.batch(choices: [:]))
        #expect(other.items.count == 2)

        // Whichever of the two the file gives first.
        let reversed = try self.vault()
        reversed.apply(try preview([cards[0]], reversed).batch(choices: [:]))
        reversed.apply(try preview([cards[1], cards[0]], reversed).batch(choices: [:]))
        #expect(reversed.items.count == 2)

        // Also when both could complete a card that has no number yet.
        let bare = try self.vault([CredentialDraft(title: "Visa", tags: ["credit card"])])
        bare.apply(try preview(cards, bare).batch(choices: [:]))
        #expect(bare.items.count == 2)
    }

    /// Items that are one login: the vault gets what each of them has, in one login, whichever comes first.
    @Test(arguments: [false, true])
    func everyItemOfOneAccountCompletesItsLogin(reversed: Bool) throws {
        let login = File.login(username: "bob", password: "pw")
        let files = [
            // One of the two is the saved login as it is.
            [File.item(details: login + "," + Self.passwords), File.item(details: login)],
            // A password item of the same website, without a username.
            [File.item(details: login + "," + Self.passwords),
             File.item(category: "005", title: "Saved password", details: #""password":"pw""#)],
            // The same item in two vaults.
            [File.item(overview: #""tags":["Home"]"#, details: login + "," + Self.passwords),
             File.item(overview: #""tags":["Work"]"#, details: login)],
        ]
        for file in files {
            let items = reversed ? file.reversed() : file
            let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                                   password: "pw")])
            let first = try preview(items, vault)
            #expect(first.completions.count == 1 && first.conflicts.isEmpty)
            vault.apply(first.batch(choices: [:]))

            let saved = try #require(vault.credentials.first { $0.username.value == "bob" })
            #expect(vault.credentials.count == 1 + first.added.count)
            #expect(saved.passwordHistory.map(\.password) == ["before"])
            #expect(saved.customFields.value == [secret("PIN", "1234")])
            #expect(Set(saved.tags.value) == Set(file == files[2] ? ["Home", "Work"] : []))
            #expect(try preview(items, vault).alreadySaved == [1, 2])
        }
    }

    private static func item(pin: String) -> String {
        File.item(details: File.login(username: "bob", password: "pw")
            + #","sections":[\#(File.section("", [("PIN", #"{"concealed":"\#(pin)"}"#)]))]"#)
    }

    /// Imports `items`, which complete the saved login, and then again: that finds everything saved.
    private func completing(_ saved: CredentialDraft, with items: [String]) throws -> Credential {
        let vault = try vault([saved])
        let first = try preview(items, vault)
        #expect(first.completions.map(\.rowCount) == [items.count])
        vault.apply(first.batch(choices: [:]))
        #expect(vault.credentials.count == 1)
        #expect(try preview(items, vault).alreadySaved == Array(1...items.count))
        return try #require(vault.credentials.first)
    }

    private let bob = CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", password: "pw")

    /// What is saved is what each item was compared with, so that the next import finds it.
    @Test func fieldsOfSeveralItemsAreNumberedOnce() throws {
        var saved = bob
        saved.customFields = [secret("PIN", "1")]
        let login = try completing(saved, with: ["2", "3"].map { Self.item(pin: $0) })

        #expect(login.customFields.value == [secret("PIN", "1"), secret("PIN 2", "2"), secret("PIN 3", "3")])
    }

    /// "PIN 2" of an item is a "PIN" that got a number, also once it has another.
    @Test func aFieldNumberedTwiceIsStillTheSame() throws {
        var saved = bob
        saved.customFields = [secret("PIN", "1")]
        let both = File.section("", [("PIN", #"{"concealed":"4"}"#), ("PIN 2", #"{"concealed":"3"}"#)])
        let vault = try vault([saved])
        let items = [File.item(details: File.login(username: "bob", password: "pw") + #","sections":[\#(both)]"#), Self.item(pin: "3")]
        let preview = try preview(items, vault)
        vault.apply(preview.batch(choices: [:]))

        #expect(preview.notImported(choices: [:]).isEmpty)
        #expect(vault.credentials.map(\.customFields.value.count) == [3])
        #expect(try self.preview(items, vault).alreadySaved == [1, 2])
    }

    @Test func aCodeThatWasSetAsideStaysSo() throws {
        let codes = ["JBSWY3DPEHPK3PXP", "GEZDGNBVGY3TQOJQ"]
        var saved = bob
        saved.customFields = [secret("Unused one-time code secret", codes[1])]
        let login = try completing(saved, with: codes.map {
            File.item(details: File.login(username: "bob", password: "pw")
                + #","sections":[\#(File.section("", [("code", #"{"totp":"\#($0)"}"#)]))]"#)
        })

        #expect(login.totpSecret.value == codes[0] && login.customFields.value == saved.customFields)
    }

    /// Each item is told what the login lacks of it, and no other.
    @Test func oldPasswordsAreListedForTheItemThatHasThem() throws {
        func item(_ old: [String]) -> String {
            let history = old.enumerated().map { #"{"value":"\#($1)","time":\#(1_700_000_000 - $0)}"# }.joined(separator: ",")
            return File.item(details: File.login(username: "bob", password: "pw") + #","passwordHistory":[\#(history)]"#)
        }
        let vault = try vault()
        vault.apply(try preview([item((1...49).map { "saved \($0)" })], vault).batch(choices: [:]))
        let preview = try preview([item(["first"]), item(["second"])], vault)
        vault.apply(preview.batch(choices: [:]))

        #expect(preview.notImported(choices: [:]) == [.init(2, .oldPasswords(1))])
        #expect(vault.credentials.count == 1 && vault.credentials[0].passwordHistory.map(\.password).contains("first"))
    }

    /// The https address that one item adds keeps out the http one of the next.
    @Test func anHTTPAddressIsBarredByWhatAnotherItemAdds() throws {
        var saved = bob
        saved.urls = ["http://example.com"]
        let vault = try vault([saved])
        let login = File.login(username: "bob", password: "pw")
        let items = [File.item(url: "http://nas.example", overview: #""urls":[{"url":"http://example.com"}]"#, details: login),
                     File.item(details: login),
                     File.item(url: "http://example.com", overview: #""urls":[{"url":"http://router.local"}]"#, details: login)]
        let preview = try preview(items, vault)
        vault.apply(preview.batch(choices: [:]))

        #expect(vault.credentials.map(\.urls.value) == [["http://example.com", "http://nas.example", "https://example.com"]])
        #expect(preview.notImported(choices: [:]) == [.init(3, .address("http://router.local"))])
    }

    @Test func aLoginTakesAThousandFieldsFromAFile() throws {
        func item(_ numbers: Range<Int>) -> String {
            let fields = numbers.map { ("Field \($0)x", #"{"concealed":"\#($0)"}"#) }
            return File.item(details: File.login(username: "bob", password: "pw") + #","sections":[\#(File.section("", fields))]"#)
        }
        let items = [item(0..<600), item(600..<1200)], vault = try vault([bob])
        let first = try preview(items, vault)
        #expect(first.notImported(choices: [:]) == [.init(2, .fields(200))])
        vault.apply(first.batch(choices: [:]))
        let saved = vault.credentials
        #expect(saved.map(\.customFields.value.count) == [1000])

        // The next import says so again, and does nothing.
        let second = try preview(items, vault)
        #expect(second.importCount(choices: [:]) == 0 && second.conflicts.map(\.isBlocked) == [true])
        #expect(second.notImported(choices: [:]) == [.init(2, .fields(200))])
        vault.apply(second.batch(choices: [:]))
        #expect(vault.credentials == saved)
    }

    @Test(arguments: [1, LoginImport.rowLimit])
    func comparingTwentyThousandItemsIsQuick(logins: Int) throws {
        let vault = try vault((0..<logins).map {
            CredentialDraft(title: "Example", urls: ["https://site\($0).example"], username: "bob", password: "pw")
        })
        let items: [ImportItem?] = (0..<LoginImport.rowLimit).map { number in
            var item = ImportItem(title: "Example", username: "bob", password: "pw")
            item.urls = ["https://site\(number % logins).example", "https://other\(number).example"]
            item.fields = [.init(title: "PIN", value: "\(number)", isSecret: true)]
            item.history = [.init(password: "old \(number)", time: Double(1_600_000_000 + number))]
            return item
        }
        let file = LoginImport(onePassword: items)
        // Into the vault, and once more.
        for _ in 1...2 {
            let saved = vault.credentials, start = ContinuousClock.now
            let preview = file.preview(against: saved)
            let compared = ContinuousClock.now - start
            vault.apply(preview.batch(choices: [:]))
            print("20,000 items for \(logins) logins: compared in \(compared), saved in \(ContinuousClock.now - start - compared)")
            // Comparing each row with every other takes minutes; this much is for a machine busy with the other tests.
            #expect(compared < .seconds(60))
        }
        #expect(vault.credentials.count == logins)
        #expect(vault.credentials[0].customFields.value.count == (logins == 1 ? LoginImport.fieldLimit : 1))
    }

    /// Two items that complete one login are one choice: declined, they are one new login or both left out.
    @Test func itemsThatCompleteOneLoginAreTreatedAsOne() throws {
        func item(_ title: String, _ tag: String, _ old: String) -> String {
            File.item(title: title, overview: #""tags":["\#(tag)"]"#, details: File.login(username: "bob", password: "pw")
                + #","passwordHistory":[{"value":"\#(old)","time":1500000000}]"#)
        }
        let items = [item("Example", "Home", "first"), item("Other", "Work", "second")]
        for choice in ConflictChoice.allCases {
            let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                                   password: "pw")])
            let preview = try preview(items, vault)
            #expect(preview.completions.map(\.rowCount) == [2])
            #expect(preview.importCount(choices: [1: choice]) == (choice == .skip ? 0 : 1))
            #expect(preview.notImported(choices: [1: choice])
                == (choice == .skip ? [.init(1, .skipped), .init(2, .skipped)] : [.init(2, .title("Other"))]))
            vault.apply(preview.batch(choices: [1: choice]))

            #expect(vault.credentials.count == (choice == .add ? 2 : 1))
            if choice != .skip {
                #expect(vault.credentials.contains {
                    Set($0.tags.value) == ["Home", "Work"] && Set($0.passwordHistory.map(\.password)) == ["first", "second"]
                })
            }
        }
    }

    @Test func aRowThatMatchesSeveralLoginsIsAConflict() throws {
        let saved = CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", password: "pw")
        var other = saved
        other.notes = "mine"
        let preview = try preview([File.item(details: File.login(username: "bob", password: "pw") + ","
            + Self.passwords)], vault([saved, other]))

        #expect(preview.completions.isEmpty)
        #expect(preview.conflicts.count == 1)
    }

    @Test(arguments: [ConflictChoice.add, .skip])
    func completingIsTheDefaultAndCanBeDeclined(choice: ConflictChoice) throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob")])
        let preview = try preview([File.item(details: File.login(username: "bob", password: "pw"))], vault)
        #expect(preview.completions.map(\.defaultChoice) == [.update])

        vault.apply(preview.batch(choices: [1: choice]))

        #expect(vault.credentials.count == (choice == .add ? 2 : 1))
        #expect(vault.credentials.filter { $0.password.value.isEmpty }.count == 1)
    }

    /// One import that fills every kind of field a completion can.
    @Test func completingFillsWhatIsEmptyAndClearsNothing() throws {
        var saved = CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", notes: "kept",
                                    customFields: [secret("PIN", "0000")], tags: ["mine"], favorite: true)
        let vault = try vault([saved])
        let section = File.section("", [("PIN", #"{"concealed":"1234"}"#), ("code", #"{"totp":"JBSWY3DPEHPK3PXP"}"#)])
        let item = File.item(overview: #""urls":[{"url":"https://two.example"}]"#,
                             details: File.login(username: "bob", password: "pw") + #","sections":[\#(section)]"#)
        vault.apply(try preview([item], vault).batch(choices: [:]))

        let login = try #require(vault.credentials.first)
        saved.password = "pw"
        saved.totpSecret = "JBSWY3DPEHPK3PXP"
        saved.urls.append("https://two.example")
        saved.customFields.append(secret("PIN 2", "1234"))
        #expect(CredentialDraft(login) == saved)
        #expect(try preview([item], vault).alreadySaved == [1])
    }

    @Test func completingKeepsTheSavedCodeWhenTheFilesIsAlreadyASecretField() throws {
        let kept = CustomField(name: "Unused one-time code secret", value: "JBSWY3DPEHPK3PXP", isSecret: true)
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "pw", totpSecret: "GEZDGNBVGY3TQOJQ", customFields: [kept])])
        let section = File.section("", [("code", #"{"totp":"JBSWY3DPEHPK3PXP"}"#)])
        let item = File.item(overview: #""tags":["t"]"#, details: File.login(username: "bob", password: "pw")
            + #","sections":[\#(section)]"#)
        let preview = try preview([item], vault)
        #expect(preview.completions.count == 1)

        vault.apply(preview.batch(choices: [:]))

        #expect(vault.credentials.map(\.totpSecret.value) == ["GEZDGNBVGY3TQOJQ"])
        #expect(vault.credentials.map(\.customFields.value) == [[kept]])
        #expect(vault.credentials.map(\.tags.value) == [["t"]])
    }

    @Test func updatingTakesTheFilesValuesAndKeepsEveryReplacedOne() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "Bob",
                                               password: "mine", notes: "my notes", totpSecret: "GEZDGNBVGY3TQOJQ")])
        let section = File.section("", [("code", #"{"totp":"JBSWY3DPEHPK3PXP"}"#)])
        let item = File.item(details: File.login(username: "bob", password: "theirs")
            + #","notesPlain":"their notes","sections":[\#(section)]"#)
        let preview = try preview([item], vault)
        #expect(preview.conflicts.map(\.replaced) == [[.username, .totp, .notes]])

        vault.apply(preview.batch(choices: [1: .update]))

        let login = try #require(vault.credentials.first)
        #expect(login.username.value == "bob" && login.password.value == "theirs")
        #expect(login.notes.value == "their notes" && login.totpSecret.value == "JBSWY3DPEHPK3PXP")
        #expect(login.passwordHistory.map(\.password) == ["mine"])
        #expect(login.customFields.value == [secret("Previous username", "Bob"),
                                             secret("Previous one-time code secret", "GEZDGNBVGY3TQOJQ"),
                                             secret("Previous notes", "my notes")])
        #expect(try self.preview([item], vault).alreadySaved == [1])
    }

    @Test func anEmptyValueInTheFileNeverClearsAnything() throws {
        let saved = CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", password: "mine",
                                    notes: "kept", totpSecret: "GEZDGNBVGY3TQOJQ")
        let vault = try vault([saved])
        let preview = try preview([File.item(title: "", url: "https://example.com",
                                             overview: #""tags":["t"]"#,
                                             details: File.login(username: "bob", password: ""))], vault)
        vault.apply(preview.batch(choices: [1: .update]))

        var expected = saved
        expected.tags = ["t"]
        #expect(vault.credentials.map { CredentialDraft($0) } == [expected])
    }

    @Test(arguments: [("http://example.com", ""), ("http://login.example.com", ""), ("http://example.com:8080", "pw")])
    func anHTTPAddressIsNeverAddedToALoginWithAnHTTPSOne(address: String, savedPassword: String) throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: savedPassword)])
        let item = File.item(url: address, overview: #""urls":[{"url":"http://router.local"}]"#,
                             details: File.login(username: "bob", password: "pw"))
        let preview = try preview([item], vault)
        // With a password to add the row completes the login; with nothing to add, the user says what becomes of it.
        #expect(preview.alreadySaved.isEmpty && preview.added.isEmpty)
        #expect(preview.completions.count == (savedPassword.isEmpty ? 1 : 0))
        #expect(preview.notImported(choices: [1: .update])
            == [.init(1, .address(address)), .init(1, .address("http://router.local"))])

        vault.apply(preview.batch(choices: [:]))
        // Again, and again: the defaults never make a second login, and what stays out is said each time.
        for _ in 1...2 {
            let again = try self.preview([item], vault)
            #expect(again.notImported(choices: [:])
                == [.init(1, .address(address)), .init(1, .address("http://router.local"))])
            vault.apply(again.batch(choices: [:]))
        }

        #expect(vault.credentials.map(\.urls.value) == [["https://example.com"]])
    }

    /// Kept as a new login, when the user says so, the address is there and a third import adds nothing.
    @Test func anItemWithAnHTTPAddressOfALoginWithHTTPSCanBeKeptAsNew() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let item = File.item(title: "NAS", url: "http://nas.example.com",
                             details: File.login(username: "bob", password: "pw"))
        vault.apply(try preview([item], vault).batch(choices: [1: .add]))

        let addresses: [String] = vault.credentials.flatMap(\.urls.value)
        #expect(addresses.sorted() == ["http://nas.example.com", "https://example.com"])
        #expect(vault.credentials.count == 2)
        #expect(try preview([item], vault).alreadySaved == [1])
    }

    /// The same username and password as a login with https, on another site, is another login.
    @Test func anHTTPItemOfAnotherSiteIsStillAdded() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let preview = try preview([File.item(title: "Router", url: "http://router.local",
                                             details: File.login(username: "bob", password: "pw"))], vault)

        #expect(preview.added.map(\.draft.urls) == [["http://router.local"]])
    }

    @Test func severalMatchingLoginsAreAConflictEvenIfOneUsernameIsCloser() throws {
        func saved(_ username: String) -> CredentialDraft {
            CredentialDraft(title: "Example", urls: ["https://example.com"], username: username, password: "pw")
        }
        let vault = try vault([saved("bob"), saved("Bob")])
        let preview = try preview([File.item(details: File.login(username: "bob", password: "pw")
            + #","notesPlain":"more""#)], vault)

        #expect(preview.completions.isEmpty)
        #expect(preview.conflicts.map(\.existing.username.value) == ["bob"])
    }

    @Test func aFileBesideAWrappedItemIsNamedAndADocumentOnce() throws {
        let item = File.item(category: "006", details: #""documentAttributes":{"fileName":"passport.png"}"#,
                             extra: #""file":{"path":"files/abc___passport.png"}"#)
        let wrapped = #"{"item":\#(File.item(title: "Two", url: "https://two.example")),"file":{"fileName":"scan.pdf"}}"#
        let preview = try preview([item, wrapped], try vault())

        #expect(preview.attachments == [.init(number: 1, file: "passport.png"), .init(number: 2, file: "scan.pdf")])
    }

    @Test func fieldsPastTheLimitAreJoinedIntoOneSecretField() throws {
        let section = File.section("", (1...1003).map { ("f\($0)", #"{"string":"v\#($0)"}"#) })
        let login = try login(File.item(details: #""sections":[\#(section)]"#))

        #expect(login.customFields.value.count == 1001)
        #expect(login.customFields.value.last == secret("More fields", "f1001: v1001\nf1002: v1002\nf1003: v1003"))
    }

    // MARK: Nothing disappears without a word

    /// Left out for what its login cannot take, a row still has its password in that login and nowhere else.
    @Test func noRowUpdatesALoginThatAnotherRowIsLeftOutFor() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "one")])
        let preview = try preview([File.item(url: "http://example.com",
                                             details: File.login(username: "bob", password: "one")),
                                   File.item(details: File.login(username: "bob", password: "two"))], vault)

        #expect(preview.conflicts.map(\.choices) == [[.add, .skip], [.add, .skip]])
    }

    @Test func theLoginWithTheRowsOwnAddressAndAnOutdatedPasswordIsTheOneToUpdate() throws {
        let vault = try vault([
            CredentialDraft(title: "A", urls: ["https://nas.example"], username: "bob", password: "new"),
            CredentialDraft(title: "B", urls: ["http://nas.example"], username: "bob", password: "old"),
        ])
        let preview = try preview([File.item(title: "B", url: "http://nas.example",
                                             details: File.login(username: "bob", password: "new"))], vault)

        #expect(preview.conflicts.map(\.existing.title.value) == ["B"])
        #expect(preview.conflicts.map(\.canUpdate) == [true])
    }

    @Test func theTitleOfARowLeftOutIsListedAlsoWhenTheSavedLoginHasNone() throws {
        let vault = try vault([CredentialDraft(urls: ["https://example.com"], username: "bob", password: "pw")])
        let preview = try preview([File.item(title: "NAS", url: "http://example.com",
                                             details: File.login(username: "bob", password: "pw"))], vault)

        #expect(preview.notImported(choices: [:]).map(\.what)
            == [.address("http://example.com"), .title("NAS")])
    }

    @Test func aLoginWithoutATitleTakesTheOneOfTheRowThatCompletesIt() throws {
        let vault = try vault([CredentialDraft(urls: ["https://example.com"], username: "bob", password: "pw")])
        let preview = try preview([File.item(title: "Mail", overview: #""tags":["t"]"#,
                                             details: File.login(username: "bob", password: "pw"))], vault)
        #expect(preview.completions.map(\.lostTitle) == [nil])
        vault.apply(preview.batch(choices: [:]))

        #expect(vault.credentials.map(\.title.value) == ["Mail"])
    }

    @Test func aRowTheVaultHasIsNotSkippedWithARowOfTheSameTitle() throws {
        let vault = try vault([CredentialDraft(title: "My name", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let login = File.login(username: "bob", password: "pw")
        let preview = try preview([File.item(title: "Mail", details: login + #","notesPlain":"note""#),
                                   File.item(title: "Mail", details: login)], vault)

        #expect(preview.alreadySaved == [2])
        #expect(preview.notImported(choices: [1: .skip]).filter { $0.number == 2 }.map(\.what) == [.title("Mail")])
    }

    @Test func aRepeatOfARowThatIsLeftOutLosesTheSame() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let item = File.item(url: "http://example.com", details: File.login(username: "bob", password: "pw"))
        let preview = try preview([item, item], vault)

        #expect(preview.notImported(choices: [:])
            == [.init(1, .address("http://example.com")), .init(2, .address("http://example.com"))])
    }

    /// A row that says no more than a saved one of the same file is not new on the next import either.
    @Test func importingAgainAddsNothingForARowThatOnlyRepeatsATitle() throws {
        let vault = try vault([CredentialDraft(title: "Saved", urls: ["https://example.com"], username: "bob")])
        let items = [File.item(title: "Mail", details: File.login(username: "bob", password: "")),
                     File.item(title: "Mail", url: "", details: File.login(username: "", password: ""))]
        let preview = try preview(items, vault)

        #expect(preview.alreadySaved == [1, 2])
        #expect(preview.importCount(choices: [:]) == 0)
    }

    /// Replacing the password of a login with a full history pushes its oldest out, also one the file has.
    @Test func anOldPasswordThatAnUpdatePushesOutIsListed() throws {
        func item(_ password: String, old: [Int]) -> String {
            let history = old.map { #"{"value":"old \#($0)","time":\#(1_700_000_000 - $0)}"# }.joined(separator: ",")
            return File.item(details: File.login(username: "bob", password: password)
                + #","passwordHistory":[\#(history)]"#)
        }
        let vault = try vault()
        vault.apply(try preview([item("pw", old: Array(1...50))], vault).batch(choices: [:]))
        let preview = try preview([item("new", old: [50])], vault)

        #expect(preview.conflicts.map(\.oldPasswordsLeftOut) == [1])
        #expect(preview.notImported(choices: [1: .update]) == [.init(1, .oldPasswords(1))])
    }

    @Test(arguments: ["https://example.com", "http://example.com"])
    func aTitleTheFileDoesNotGiveMakesNoSecondLogin(address: String) throws {
        let vault = try vault([CredentialDraft(title: "Mail", urls: ["https://example.com"])])
        let preview = try preview([File.item(title: "", url: address, overview: #""tags":["t"]"#,
                                             details: File.login(username: "", password: ""))], vault)
        vault.apply(preview.batch(choices: [:]))

        #expect(vault.credentials.map(\.title.value) == ["Mail"])
        #expect(preview.notImported(choices: [:]).map(\.what)
            == (address.hasPrefix("https") ? [] : [.address(address)]))
    }

    /// The row without a title is named after its host, which the next row gives as its title.
    @Test(arguments: ["", "note"])
    func aTitleThatOnlyRepeatsAMadeUpOneIsListed(note: String) throws {
        let vault = try vault([CredentialDraft(title: "Mail", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let preview = try preview([
            File.item(title: "", details: File.login(username: "bob", password: "pw") + #","notesPlain":"\#(note)""#),
            File.item(title: "example.com", details: File.login(username: "", password: "")),
        ], vault)

        #expect(preview.notImported(choices: [:]) == [.init(2, .title("example.com"))])
    }

    @Test func aRowIsMatchedToTheLoginThatHasItsTitle() throws {
        let items = ["Mail", "Other name"].map {
            File.item(title: $0, details: File.login(username: "bob", password: "pw"))
        }
        let vault = try vault()
        vault.apply(try preview(items, vault).batch(choices: [:]))
        let again = try preview(items, vault)

        #expect(again.alreadySaved == [1, 2])
        #expect(again.notImported(choices: [:]).isEmpty)
    }

    @Test func aTitleTheFileDoesNotGiveIsNeverMissed() throws {
        let vault = try vault([CredentialDraft(title: "My own name", urls: ["https://example.com"], username: "bob",
                                               password: "pw")])
        let preview = try preview([File.item(title: "", details: File.login(username: "bob", password: "pw"))], vault)

        #expect(preview.alreadySaved == [1])
        #expect(preview.notImported(choices: [:]).isEmpty)
    }

    @Test func aCompletionSaysOldPasswordsOnlyIfSomeFit() throws {
        func item(_ old: [Int], tag: String) -> String {
            let history = old.map { #"{"value":"old \#($0)","time":\#(1_700_000_000 - $0)}"# }.joined(separator: ",")
            return File.item(overview: #""tags":[\#(tag)]"#, details: File.login(username: "bob", password: "pw")
                + #","passwordHistory":[\#(history)]"#)
        }
        let vault = try vault()
        vault.apply(try preview([item(Array(1...50), tag: "")], vault).batch(choices: [:]))
        let preview = try preview([item([51, 52], tag: #""new""#)], vault)

        #expect(preview.completions.map(\.differences) == [[.tags]])
        #expect(preview.completions.map(\.addsOldPasswords) == [false])
        #expect(preview.completions.map(\.oldPasswordsLeftOut) == [2])
    }

    @Test(arguments: [
        ("http://admin:secret@router.local/a?b=c@d", "http://…@router.local/a?b=c@d"),
        ("admin:s@cret@router.local", "…@router.local"),
        ("https://example.com/me@example.com", "https://example.com/me@example.com"),
    ])
    func aPasswordInAnAddressIsNotShown(address: String, shown: String) {
        #expect(address.hidingUserInfo == shown)
    }

    /// Whatever the user chooses, each value of the file is then in the vault or in the list of what is not.
    @Test(arguments: [ConflictChoice.add, .update, .skip])
    func everyValueOfTheFileIsSavedOrListed(choice: ConflictChoice) throws {
        let full = (1...50).map { PasswordHistoryEntry(password: "kept \($0)", stamp: .init(millis: UInt64($0), counter: 0, node: UUID())) }
        let vault = try vault()
        var batch = LoginBatch()
        batch.added = [
            .init(draft: CredentialDraft(title: "Secure", urls: ["https://secure.example"], username: "a", password: "1"),
                  oldPasswords: full),
            .init(draft: CredentialDraft(title: "Partial", urls: ["https://partial.example"], username: "b")),
            .init(draft: CredentialDraft(title: "Same", urls: ["https://same.example"], username: "c", password: "3")),
        ]
        vault.apply(batch)

        struct Item { var title, url, username, password: String; var old: [String] = [], file = "", trashed = false }
        let items = [
            // Barred address and a history without room, with nothing else to add.
            Item(title: "Secure", url: "http://secure.example", username: "a", password: "1", old: ["lost 1", "lost 2"]),
            Item(title: "Other title", url: "http://partial.example", username: "b", password: "2"),
            Item(title: "Renamed", url: "https://same.example", username: "c", password: "3"),
            Item(title: "Fresh", url: "https://fresh.example", username: "d", password: "4",
                 old: (1...52).map { "older \($0)" }, file: "scan.pdf"),
            Item(title: "Deleted", url: "https://gone.example", username: "e", password: "5", trashed: true),
        ]
        let files = items.map { item in
            let old = item.old.enumerated().map { #"{"value":"\#($1)","time":\#(1_700_000_000 - $0)}"# }
                .joined(separator: ",")
            return File.item(title: item.title, url: item.url,
                             details: File.login(username: item.username, password: item.password)
                                 + #","passwordHistory":[\#(old)]"#,
                             extra: (item.trashed ? #""trashed":true"# : #""trashed":false"#)
                                 + (item.file.isEmpty ? "" : #","file":{"fileName":"\#(item.file)"}"#))
        }
        let preview = try preview(files, vault)
        let choices = Dictionary(uniqueKeysWithValues: (1...items.count).map { ($0, choice) })
        let omitted = preview.notImported(choices: choices)
        vault.apply(preview.batch(choices: choices))
        let saved = vault.credentials
        let passwords = Set(saved.flatMap { [$0.password.value] + $0.passwordHistory.map(\.password) })

        for (index, item) in items.enumerated() {
            let listed = omitted.filter { $0.number == index + 1 }.map(\.what)
            if listed.contains(.trashed) || listed.contains(.skipped) { continue }
            #expect(saved.contains { $0.title.value == item.title } || listed.contains(.title(item.title)), "\(item.title)")
            #expect(saved.contains { $0.urls.value.contains(item.url) } || listed.contains(.address(item.url)), "\(item.url)")
            #expect(passwords.contains(item.password), "\(item.title)")
            let missing = item.old.count { !passwords.contains($0) }
            let counted = listed.reduce(0) { if case .oldPasswords(let count) = $1 { $0 + count } else { $0 } }
            #expect(missing == counted, "old passwords of \(item.title)")
            if !item.file.isEmpty { #expect(listed.contains(.attachment(item.file))) }
        }
    }

    @Test func anOldPasswordWithoutATimeNeitherDatesAnotherNorIsDated() throws {
        let history = #","passwordHistory":[{"value":"no time"},{"value":"timed","time":1650000000}]"#
        let login = try login(File.item(details: File.login(username: "bob", password: "pw") + history))

        #expect(login.passwordHistory.map(\.password) == ["timed", "no time"])
        #expect(login.passwordHistory.map(\.stamp.millis) == [0, 0])
    }

    /// Two files can date different passwords alike, and each entry of a history is told apart by its date.
    @Test func oldPasswordsOfTwoImportsNeverShareAStamp() throws {
        func item(_ old: [String]) -> String {
            let history = old.map { #"{"value":"\#($0)"}"# }.joined(separator: ",")
            return File.item(details: File.login(username: "bob", password: "pw") + #","passwordHistory":[\#(history)]"#)
        }
        let vault = try vault()
        for old in [["a", "b"], ["c", "d"], ["a", "b"]] {
            vault.apply(try preview([item(old)], vault).batch(choices: [:]))
        }

        let history = try #require(vault.credentials.first).passwordHistory
        // Those of one import stay in the order the file gives them.
        #expect(history.map(\.password) == ["c", "d", "a", "b"])
        #expect(Set(history.map(\.stamp)).count == 4)
    }

    // MARK: Speed

    /// http rows have to be found by their website too: all share one username and password.
    @Test(arguments: ["https", "http"])
    func twentyThousandItemsAreReadAndComparedInGoodTime(scheme: String) throws {
        let items = (0..<LoginImport.rowLimit).map {
            File.item(title: "Site \($0)", url: "\(scheme)://site\($0).example.com",
                      details: File.login(username: "me@example.com", password: "password")
                          + #","passwordHistory":[{"value":"before","time":1500000000}]"#)
        }
        let archive = File.archive(items: items)
        let vault = try vault()
        vault.apply(try LoginImport(onePux: archive).preview(against: []).batch(choices: [:]))
        let logins = vault.credentials

        let start = ContinuousClock.now
        let preview = try LoginImport(onePux: archive).preview(against: logins)
        let elapsed = ContinuousClock.now - start

        #expect(preview.alreadySaved.count == LoginImport.rowLimit)
        print("20,000 \(scheme) items against 20,000 logins: \(elapsed)")
        #expect(elapsed < .seconds(60))
    }

    /// Untitled notes that all start alike: each is told apart only by a later line of its text.
    @Test func twentyThousandUntitledNotesAreComparedInGoodTime() throws {
        func notes(_ version: String) -> LoginImport {
            LoginImport(onePassword: (0..<LoginImport.rowLimit).map { number in
                ImportItem(type: "secure note", notes: "Wi-Fi\nnetwork \(number)\npassword \(version)")
            })
        }
        let vault = try vault()
        var start = ContinuousClock.now
        let first = notes("one").preview(against: [])
        print("20,000 untitled notes into an empty vault: \(ContinuousClock.now - start)")
        #expect(first.added.count == LoginImport.rowLimit)
        vault.apply(first.batch(choices: [:]))

        start = ContinuousClock.now
        let again = notes("one").preview(against: vault.items)
        print("the same 20,000 notes again: \(ContinuousClock.now - start)")
        #expect(again.alreadySaved.count == LoginImport.rowLimit)

        start = ContinuousClock.now
        let changed = notes("two").preview(against: vault.items)
        let elapsed = ContinuousClock.now - start
        print("20,000 changed notes: \(elapsed)")
        #expect(changed.alreadySaved.isEmpty)
        #expect(elapsed < .seconds(60))
    }
}
