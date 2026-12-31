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
        try LoginImport(onePux: File.archive(items: items)).preview(against: vault.credentials)
    }

    /// The logins an import of `items` into an empty vault adds.
    private func imported(_ items: [String]) throws -> [Credential] {
        let vault = try vault()
        vault.apply(try preview(items, vault).batch(choices: [:]))
        return vault.credentials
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

    @Test(arguments: [("002", "credit card"), ("003", "secure note"), ("004", "identity"), ("110", "server"),
                      ("999", "1Password item")])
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

    @Test func archivedItemsAreTagged() throws {
        #expect(try login(File.item(state: "archived")).tags.value == ["archived"])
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
                                              .tooManyItems]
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
        if choice == .update {
            let again = try preview([second], vault)
            #expect(again.alreadySaved == [1] && again.fullHistories == [1])
        }
    }

    /// Both are cards without username and password, told apart by a custom field alone.
    @Test func twoCardsThatDifferOnlyInCustomFieldsAreBothKept() throws {
        func card(_ number: String) -> String {
            File.item(category: "002", title: "Visa", url: "",
                      details: #""sections":[\#(File.section("", [("number", #"{"creditCardNumber":"\#(number)"}"#)]))]"#)
        }
        let cards = [card("4111"), card("4222")]
        let vault = try vault()
        vault.apply(try preview(cards, vault).batch(choices: [:]))
        #expect(vault.credentials.count == 2)
        #expect(try preview(cards, vault).alreadySaved == [1, 2])

        // Also when the vault has only one of them.
        let other = try self.vault()
        other.apply(try preview([cards[0]], other).batch(choices: [:]))
        let second = try preview(cards, other)
        #expect(second.completions.isEmpty)
        other.apply(second.batch(choices: [:]))
        #expect(other.credentials.count == 2)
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

    @Test(arguments: [("http://example.com", true), ("http://login.example.com", true), ("http://example.com:8080", false)])
    func anHTTPAddressIsNeverAddedToALoginWithAnHTTPSOne(address: String, completes: Bool) throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob",
                                               password: completes ? "" : "pw")])
        let item = File.item(url: address, overview: #""urls":[{"url":"http://router.local"}]"#,
                             details: File.login(username: "bob", password: "pw"))
        let preview = try preview([item], vault)
        #expect(preview.insecureAddresses == [.init(number: 1, address: address),
                                              .init(number: 1, address: "http://router.local")])
        #expect(preview.completions.count == (completes ? 1 : 0))
        #expect(preview.alreadySaved == (completes ? [] : [1]))

        vault.apply(preview.batch(choices: [1: .update]))

        #expect(vault.credentials.map(\.urls.value) == [["https://example.com"]])
        #expect(try self.preview([item], vault).alreadySaved == [1])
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
}
