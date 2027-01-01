import Foundation
import Testing
@testable import VaultCore

/// All data is made up. The files are written by hand from the documented formats, except for `chromeExport`.
@Suite struct CSVImportTests {
    private static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
    private static let header = "name,url,username,password,note\n"

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: Self.kdf)
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func preview(_ csv: String, _ vault: UnlockedVault) throws -> ImportPreview {
        try LoginImport(Data(csv.utf8)).preview(against: vault.credentials)
    }

    /// Imports with the given choices, and returns the preview that was shown.
    @discardableResult
    private func importing(_ csv: String, into vault: UnlockedVault,
                           choices: [Int: ConflictChoice] = [:]) throws -> ImportPreview {
        let preview = try preview(csv, vault)
        try vault.apply(preview.batch(choices: choices))
        return preview
    }

    private func github(password: String = "old") -> CredentialDraft {
        CredentialDraft(title: "GitHub", urls: ["https://github.com/login"], username: "alice", password: password)
    }

    /// The other login comes first by title, and with the first website also has the row's very address.
    @Test(arguments: ["https://mail.com", "https://www.mail.com/login", "https://mail.com/other"], ["bob", "bob "])
    func anUpdateGoesToTheLoginWithThisVeryUsername(website: String, username: String) throws {
        let vault = try vault(["bob", "bob "].map {
            $0 == username
                ? CredentialDraft(title: "Z", urls: ["https://mail.com/login"], username: $0, password: "old")
                : CredentialDraft(title: "A", urls: ["https://mail.com"], username: $0, password: "old")
        })

        try importing("name,url,username,password,note\nZ,\(website),\(username),new,\n", into: vault, choices: [2: .update])

        let other = username == "bob" ? "bob " : "bob"
        #expect(Set(vault.credentials.map { [$0.username.value, $0.password.value] }) == [[username, "new"], [other, "old"]])
    }

    @Test func amongLoginsWithThisVeryUsernameAnUpdateGoesToTheOneWithTheVeryWebsite() throws {
        let vault = try vault(["https://a.mail.com", "https://mail.com"].map {
            CredentialDraft(title: $0, urls: [$0], username: "bob", password: "old")
        })

        try importing("name,url,username,password,note\nMail,https://mail.com,bob,new,\n", into: vault, choices: [2: .update])

        #expect(Set(vault.credentials.map { [$0.title.value, $0.password.value] })
                == [["https://a.mail.com", "old"], ["https://mail.com", "new"]])
    }

    // MARK: Reading

    /// The very bytes that Google Chrome 159.0.8154.108 wrote on macOS 27, with Download file in its password manager.
    private static let chromeExport = #"""
        name,url,username,password,note
        cloudkitchen.example,https://cloudkitchen.example/,linh.vo,"a,b""c' d;e","first line
        second line, with a comma
        ""quoted"" fourth"
        cloudkitchen.example,https://cloudkitchen.example/,second.account, spaces around ,
        http://192.168.1.1:8080,http://192.168.1.1:8080/,,=1+1,
        mail.northwind.example,https://mail.northwind.example/login,mai.tran@example.com,made-up-1,
        nganhang.example,https://nganhang.example/dang-nhap,0900000000,Mật khẩu giả ✓,Ghi chú tiếng Việt

        """#

    @Test func anExportThatChromeWroteIsReadWhole() throws {
        let vault = try vault()
        let preview = try importing(Self.chromeExport, into: vault)

        #expect(preview.sourceName == "Chrome")
        #expect(preview.unreadable.isEmpty)
        #expect(preview.added.map(\.draft) == [
            CredentialDraft(title: "cloudkitchen.example", urls: ["https://cloudkitchen.example/"], username: "linh.vo",
                            password: "a,b\"c' d;e", notes: "first line\nsecond line, with a comma\n\"quoted\" fourth"),
            CredentialDraft(title: "cloudkitchen.example", urls: ["https://cloudkitchen.example/"],
                            username: "second.account", password: " spaces around "),
            CredentialDraft(title: "http://192.168.1.1:8080", urls: ["http://192.168.1.1:8080/"], password: "=1+1"),
            CredentialDraft(title: "mail.northwind.example", urls: ["https://mail.northwind.example/login"],
                            username: "mai.tran@example.com", password: "made-up-1"),
            CredentialDraft(title: "nganhang.example", urls: ["https://nganhang.example/dang-nhap"],
                            username: "0900000000", password: "Mật khẩu giả ✓", notes: "Ghi chú tiếng Việt"),
        ])
        #expect(vault.credentials.count == 5)
        // Two spellings of an accented letter are equal as strings.
        let accented = try #require(vault.credentials.first { $0.username.value == "0900000000" })
        #expect(Array(accented.password.value.utf8) == Array("Mật khẩu giả ✓".utf8))
        #expect(Array(accented.notes.value.utf8) == Array("Ghi chú tiếng Việt".utf8))
    }

    @Test func valuesSurviveUnchanged() throws {
        let password = "  =SUM(1),\"two\"\nlines  "
        let csv = Self.header + "Example,https://example.com/a?b=1,bob ,\"  =SUM(1),\"\"two\"\"\nlines  \",\"first\r\nsecond\"\n"
        let vault = try vault()
        try importing(csv, into: vault)

        let login = try #require(vault.credentials.first)
        #expect(login.password.value == password)
        #expect(login.username.value == "bob ")
        #expect(login.notes.value == "first\r\nsecond")
        #expect(login.urls.value == ["https://example.com/a?b=1"])
    }

    @Test(arguments: ["\n", "\r\n", "\r\r\n"])
    func everyLineEndingIsRead(end: String) throws {
        let csv = ["name,url,username,password", "A,https://a.example,a,1", "", "B,https://b.example,b,\"2\""]
            .joined(separator: end) + end
        let preview = try preview("\u{FEFF}" + csv, vault())

        #expect(preview.added.map(\.draft.password) == ["1", "2"])
        #expect(preview.unreadable.isEmpty)
    }

    @Test func rowsOfTheWrongLengthAreReportedByNumberAndNotShifted() throws {
        let csv = Self.header
            + "A,https://a.example,a,\"1\nstill row two\",\n"
            + "B,https://b.example,b,2,x,extra\n"
            + ",,,,\n"
            + "C,https://c.example,c\n"
            + "D,https://d.example,d,4,\n"
        let preview = try preview(csv, vault())

        #expect(preview.added.map(\.draft.title) == ["A", "D"])
        #expect(preview.unreadable == [3, 5])
    }

    @Test func aFileWithoutNotesAndInAnotherColumnOrderIsRead() throws {
        let preview = try preview("Password,Name,URL,Username\npw,Example,https://example.com,bob\n", vault())

        #expect(preview.added.map(\.draft) == [
            CredentialDraft(title: "Example", urls: ["https://example.com"], username: "bob", password: "pw"),
        ])
        #expect(preview.sourceName == "Chrome")
    }

    @Test func aLoginWithoutANameIsNamedAfterItsWebsite() throws {
        let preview = try preview(Self.header + ",https://www.example.com/x,bob,pw,\n", vault())

        #expect(preview.added.map(\.draft.title) == ["example.com"])
    }

    @Test(arguments: [
        ("", ImportError.empty),
        ("\u{FEFF}\r\n\n", ImportError.empty),
        ("name,url,username,password\n", ImportError.noLogins),
        ("name,url,username,password,note\nA,b,c,\"open\n", ImportError.badQuotes(row: 2)),
        ("name,url,username,password\nA,b,c,\"d\"e\n", ImportError.badQuotes(row: 2)),
        ("title,username,password\nA,b,c\n", ImportError.unknownColumns),
        ("title,username,password\nA,b,\"c\"d\n", ImportError.badQuotes(row: 2)),
        ("name,url,username,password,totp\nA,b,c,d,e\n", ImportError.unknownColumns),
        ("name,url,username,password,password\nA,b,c,d,e\n", ImportError.unknownColumns),
        ("A,https://a.example,bob,pw\n", ImportError.noHeader),
        ("name,url,username,password\nA,b,c,d\u{0}\n", ImportError.notText),
    ])
    func aFileThatCannotBeImportedIsRefused(csv: String, error: ImportError) {
        #expect(throws: error) { try LoginImport(Data(csv.utf8)) }
    }

    @Test func textThatIsNotUTF8IsRefused() {
        var latin1 = Data((Self.header + "A,https://a.example,bob,p").utf8)
        latin1.append(0xE9)
        #expect(throws: ImportError.notText) { try LoginImport(latin1) }
        #expect(throws: ImportError.notText) { try LoginImport(Data((Self.header).data(using: .utf16)!)) }
    }

    @Test func filesOverTheLimitsAreRefused() throws {
        #expect(throws: ImportError.tooLarge) { try LoginImport(Data(count: LoginImport.byteLimit + 1)) }
        let rows = String(repeating: "A,https://a.example,bob,pw,\n", count: LoginImport.rowLimit)
        #expect(try LoginImport(Data((Self.header + rows).utf8)).rowCount == LoginImport.rowLimit)
        #expect(throws: ImportError.tooManyRows) { try LoginImport(Data((Self.header + rows + "a,b,c,d,\n").utf8)) }
    }

    // MARK: Already saved

    @Test func importingTheSameFileTwiceAddsNothingTheSecondTime() throws {
        let csv = Self.header
            + "GitHub,https://github.com/login,alice,pw,work\n"
            + "Router,http://192.168.0.1,,pw2,\n"
            + ",android://abc@com.example.app/,alice,pw3,\n"
            + ",,,only a password,\n"
        let vault = try vault()
        let first = try importing(csv, into: vault)
        let second = try preview(csv, vault)

        #expect(first.added.count == 4)
        #expect(second.added.isEmpty)
        #expect(second.conflicts.isEmpty)
        #expect(second.alreadySaved == [2, 3, 4, 5])
    }

    @Test func aRowTheFileRepeatsIsAddedOnceButAnotherTitleIsKept() throws {
        let csv = Self.header
            + "Mail,https://example.com,bob,pw,n\n"
            + "Mail,https://example.com,bob,pw,n\n"
            + "Mail,https://example.com,bob,pw,\n"
            + "Other name,https://example.com,bob,pw,n\n"
        let preview = try preview(csv, vault())

        #expect(preview.added.map(\.number) == [2, 5])
        #expect(preview.alreadySaved == [3, 4])
    }

    @Test func aRenamedLoginIsNotAddedAgain() throws {
        let vault = try vault([CredentialDraft(title: "My GitHub", urls: ["https://github.com/login"],
                                               username: "alice", password: "old", notes: "kept")])

        #expect(try preview(Self.header + "github.com,https://github.com/login,alice,old,\n", vault).alreadySaved == [2])
    }

    /// A row with neither a username nor a password, e.g. a note, is told apart by its title.
    @Test func anotherTitleCountsWithoutUsernameAndPassword() throws {
        let vault = try vault([CredentialDraft(title: "Alarm", notes: "1234")])
        let preview = try preview(Self.header + "Safe,,,,1234\nAlarm,,,,1234\n", vault)

        #expect(preview.added.map(\.number) == [2])
        #expect(preview.alreadySaved == [3])
    }

    // MARK: Conflicts

    @Test(arguments: [
        ("GitHub,https://github.com/login,alice,new,", [ImportField.password]),
        ("GitHub,https://github.com/login,Alice,old,", [ImportField.username]),
    ])
    func aRowThatDiffersFromASavedLoginIsAConflict(row: String, differences: [ImportField]) throws {
        let vault = try vault([github()])
        let preview = try preview(Self.header + row + "\n", vault)

        #expect(preview.added.isEmpty)
        #expect(preview.alreadySaved.isEmpty)
        #expect(preview.conflicts.map(\.differences) == [differences])
        #expect(preview.conflicts.first?.existing.title.value == "GitHub")
    }

    @Test(arguments: [
        ("GitHub,https://github.com/login,alice,old,a note", [ImportField.notes]),
        ("GitHub,https://github.com/other,alice,old,", [ImportField.url]),
    ])
    func aRowThatOnlyAddsToASavedLoginCompletesItByDefault(row: String, differences: [ImportField]) throws {
        let vault = try vault([github()])
        let preview = try importing(Self.header + row + "\n", into: vault)

        #expect(preview.added.isEmpty && preview.conflicts.isEmpty && preview.alreadySaved.isEmpty)
        #expect(preview.completions.map(\.differences) == [differences])
        #expect(vault.credentials.count == 1)
        #expect(vault.credentials.first?.password.value == "old")
        #expect(vault.credentials.first?.passwordHistory.isEmpty == true)
        #expect(try self.preview(Self.header + row + "\n", vault).alreadySaved == [2])
    }

    /// Also when another row of the file is that login as it is.
    @Test(arguments: [["login", "signup"], ["signup", "login"], ["signup", "settings"]])
    func everyRowOfOneAccountCompletesItsLogin(pages: [String]) throws {
        let vault = try vault([github()])
        let csv = Self.header + pages.map { "GitHub,https://github.com/\($0),alice,old,\n" }.joined()
        let preview = try importing(csv, into: vault)

        #expect(preview.added.isEmpty && preview.conflicts.isEmpty)
        #expect(preview.completions.count == 1 && preview.importCount(choices: [:]) == 1)
        #expect(vault.credentials.count == 1)
        #expect(Set(vault.credentials[0].urls.value) == Set((pages + ["login"]).map { "https://github.com/\($0)" }))
        #expect(try self.preview(csv, vault).alreadySaved == [2, 3])
    }

    /// What the first row adds counts when the second is compared.
    @Test func aRowThatDiffersFromWhatAnotherAddsIsAConflict() throws {
        let vault = try vault([github()])
        let preview = try importing(Self.header + "GitHub,https://github.com/login,alice,old,one\n"
            + "GitHub,https://github.com/login,alice,old,two\n", into: vault)

        #expect(preview.completions.map(\.number) == [2] && preview.conflicts.map(\.number) == [3])
        #expect(vault.credentials.map(\.notes.value).sorted() == ["one", "two"])
    }

    @Test func aConflictIsAddedAsANewLoginByDefault() throws {
        let vault = try vault([github()])
        try importing(Self.header + "GitHub,https://github.com/login,alice,new,\n", into: vault)

        #expect(vault.credentials.map(\.password.value).sorted() == ["new", "old"])
    }

    @Test func updatingKeepsTheOldPasswordAndSkippingChangesNothing() throws {
        let vault = try vault([github(), CredentialDraft(title: "Mail", urls: ["https://mail.example"],
                                                         username: "bob", password: "kept")])
        let csv = Self.header + "GitHub,https://github.com/login,alice,new,a note\n"
            + "Mail,https://mail.example,bob,other,\n"
        try importing(csv, into: vault, choices: [2: .update, 3: .skip])

        #expect(vault.credentials.map(\.password.value) == ["new", "kept"])
        #expect(vault.credentials[0].passwordHistory.map(\.password) == ["old"])
        #expect(vault.credentials[0].notes.value == "a note")
        #expect(vault.credentials[1].passwordHistory.isEmpty)
        #expect(try preview(csv, vault).alreadySaved == [2])
    }

    @Test func anUpdatedLoginWithNotesIsNotFoundInConflictAgain() throws {
        var saved = github()
        saved.notes = "mine"
        let vault = try vault([saved])
        let csv = Self.header + "GitHub,https://github.com/login,alice,new,theirs\n"
        try importing(csv, into: vault, choices: [2: .update])

        #expect(vault.credentials[0].notes.value == "theirs")
        #expect(vault.credentials[0].customFields.value
                == [CustomField(name: "Previous notes", value: "mine", isSecret: true)])
        #expect(try preview(csv, vault).alreadySaved == [2])
    }

    /// The second row must not push the first one's password into the history.
    @Test func twoRowsDoNotUpdateTheSameLogin() throws {
        let vault = try vault([github()])
        let csv = Self.header + "GitHub,https://github.com/login,alice,one,\nGitHub,https://github.com/login,alice,two,\n"
        try importing(csv, into: vault, choices: [2: .update, 3: .update])

        #expect(vault.credentials.map(\.password.value).sorted() == ["one", "two"])
        #expect(try preview(csv, vault).added.isEmpty)
        #expect(try preview(csv, vault).conflicts.isEmpty)
    }

    /// Updating would push the old password into the history, and the file's other row would then count as new.
    @Test func aLoginTheFileAlsoHasAsItIsIsNotUpdated() throws {
        let vault = try vault([github()])
        let csv = Self.header + "GitHub,https://github.com/login,alice,new,\nGitHub,https://github.com/login,alice,old,\n"
        let preview = try importing(csv, into: vault, choices: [2: .update])

        #expect(preview.conflicts.map(\.canUpdate) == [false])
        #expect(vault.credentials.map(\.password.value).sorted() == ["new", "old"])
        #expect(try self.preview(csv, vault).alreadySaved == [2, 3])
    }

    /// Swift takes both spellings of the accented letter for the same, a website does not.
    @Test func anUpdateStoresAPasswordAndUsernameInAnotherSpelling() throws {
        let composed = "caf\u{E9}", combined = "cafe\u{301}"
        let vault = try vault([CredentialDraft(title: "Cafe", urls: ["https://cafe.example"], username: composed,
                                               password: composed)])
        let csv = Self.header + "Cafe,https://cafe.example,\(composed),\(combined),\n"
        try importing(csv, into: vault, choices: [2: .update])

        #expect(vault.credentials.map { Array($0.password.value.utf8) } == [Array(combined.utf8)])
        #expect(vault.credentials.first?.passwordHistory.map { Array($0.password.utf8) } == [Array(composed.utf8)])
        #expect(try preview(csv, vault).alreadySaved == [2])
    }

    /// A server can have another page at each, so both are kept, and a third import adds nothing.
    @Test(arguments: [nil, ConflictChoice.update])
    func anAddressInAnotherSpellingIsAddedToTheLogin(choice: ConflictChoice?) throws {
        let composed = "https://a.example/caf\u{E9}", combined = "https://a.example/cafe\u{301}"
        let vault = try vault([CredentialDraft(title: "Cafe", urls: [composed], username: "bob", password: "pw")])
        let csv = Self.header + "Cafe,\(combined),bob,pw,\n"
        try importing(csv, into: vault, choices: choice.map { [2: $0] } ?? [:])

        #expect(vault.credentials.count == 1)
        #expect(vault.credentials.first?.urls.value.hasSameBytes(as: [composed, combined]) == true)
        #expect(try preview(csv, vault).alreadySaved == [2])
    }

    @Test func twoRowsWithOneAddressInTwoSpellingsKeepBoth() throws {
        let composed = "https://a.example/caf\u{E9}", combined = "https://a.example/cafe\u{301}"
        let vault = try vault()
        let csv = Self.header + "Cafe,\(composed),bob,pw,\nCafe,\(combined),bob,pw,\n"
        try importing(csv, into: vault)

        #expect(Set(vault.credentials.flatMap(\.urls.value).map { Array($0.utf8) }) == [Array(composed.utf8), Array(combined.utf8)])
        #expect(try preview(csv, vault).alreadySaved == [2, 3])
    }

    @Test func aRowWithOnlyAnotherTitleCannotUpdate() throws {
        let vault = try vault([CredentialDraft(title: "Gate", urls: ["https://x.example"])])
        let csv = Self.header + "Door,https://x.example,,,\n"
        let preview = try importing(csv, into: vault, choices: [2: .update])

        #expect(preview.conflicts.map(\.canUpdate) == [false])
        #expect(vault.credentials.map(\.title.value).sorted() == ["Door", "Gate"])
    }

    @Test func aRowThatRepeatsOneInConflictIsKnownAsItsRepeat() throws {
        let csv = Self.header + "GitHub,https://github.com/login,alice,new,\nGitHub,https://github.com/login,alice,new,\n"
        let preview = try preview(csv, vault([github()]))

        #expect(preview.alreadySaved == [3])
        #expect(preview.repeats == [2: [3]])
    }

    @Test(arguments: ["\"name\";\"url\";\"username\"\n\"a\";\"b\";\"c\"\n", "{\"a\":\"b\",\"c\":\"d\"}",
                      "{\n  \"a\": \"b\"\n}\n", "name\turl\n\"a\"\t\"b\"\n"])
    func aFileOfAnotherFormatIsNotCalledBroken(text: String) {
        #expect(throws: ImportError.noHeader) { try LoginImport(Data(text.utf8)) }
    }

    @Test func aWebsiteMatchesAcrossSubdomains() throws {
        let vault = try vault([CredentialDraft(title: "Example", urls: ["example.com"], username: "bob", password: "a")])
        let csv = Self.header + "x,https://login.example.com,bob,b,\ny,https://example.org,bob,b,\n"
        let preview = try preview(csv, vault)

        #expect(preview.conflicts.map(\.number) == [2])
        #expect(preview.added.map(\.number) == [3])
    }

    /// The import narrows what the duplicate check looks at, and must not leave out anything it would match.
    @Test func aRowIsInConflictWheneverTheDuplicateCheckMatchesIt() throws {
        struct Random: RandomNumberGenerator {
            var state: UInt64 = 18
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state >> 32 | state << 32
            }
        }
        var random = Random()
        func pick(_ values: [String]) -> String { values.randomElement(using: &random)! }
        let titles = ["", "GitHub", "github", "github.com", "www.github.com", "WWW.GitHub.com", "Git", "login",
                      "example", "com", "localhost", "a.example.com", " GitHub "]
        let users = ["", "bob", "Bob", " bob ", "alice"]
        let urls = ["", "https://github.com/x", "https://www.github.com", "gist.github.com", "https://login.example.com",
                    "https://a.example.com", "example.com", "https://b.a.example.com", "http://localhost:8080",
                    "http://app.localhost", "https://com", "android://key@com.github.app/", "not a website"]
        func draft() -> CredentialDraft {
            let url = pick(urls)
            return CredentialDraft(title: pick(titles), urls: url.isEmpty ? [] : [url], username: pick(users),
                                   password: pick(["", "pw", "other"]))
        }
        var matched = 0
        for _ in 0..<300 {
            let vault = try vault((0..<4).map { _ in draft() })
            let rows = (0..<8).map { _ in draft() }
            let csv = Self.header + rows.map {
                "\($0.title),\($0.urls.first ?? ""),\($0.username),\($0.password),note\n"
            }.joined()
            let preview = try preview(csv, vault)

            for addition in preview.added {
                #expect(vault.duplicates(of: addition.draft).isEmpty, "\(addition.draft)")
            }
            for conflict in preview.completions + preview.conflicts {
                #expect(vault.duplicates(of: conflict.draft).contains { $0.id == conflict.existing.id })
            }
            matched += preview.completions.count + preview.conflicts.count
        }
        #expect(matched > 300)
    }

    // MARK: Speed

    @Test func readingAndComparingFiveThousandAgainstFiveThousandIsQuick() throws {
        // Much to match: one username and one password everywhere, and every row a conflict or new.
        let vault = try vault((0..<5000).map {
            CredentialDraft(title: "Site \($0)", urls: ["https://site\($0).example.com/login"],
                            username: "me@example.com", password: "password")
        })
        let rows = (0..<5000).map {
            "Site \($0),https://site\($0 * 2).example.com/login,me@example.com,password,note \($0)\n"
        }
        let data = Data((Self.header + rows.joined()).utf8)
        let logins = vault.credentials

        let start = ContinuousClock.now
        let preview = try LoginImport(data).preview(against: logins)
        let elapsed = ContinuousClock.now - start

        #expect(preview.completions.count == 2500)
        #expect(preview.added.count == 2500)
        print("5,000 rows against 5,000 logins: \(elapsed)")
        #expect(elapsed < .seconds(10))
    }
}
