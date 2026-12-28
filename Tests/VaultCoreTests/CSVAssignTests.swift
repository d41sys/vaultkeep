import Foundation
import Testing
@testable import VaultCore

/// A CSV file of a program VaultKeep does not know, whose columns are assigned by hand. All data is made up.
@Suite struct CSVAssignTests {
    private static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
    private static let secret = "JBSWY3DPEHPK3PXP"

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: Self.kdf)
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func table(_ csv: String) throws -> CSVTable { try CSVTable(Data(csv.utf8)) }

    /// As after the user has said that the first row names the columns.
    private func confirmed(_ uses: [ColumnUse]) -> ColumnAssignment {
        var assignment = ColumnAssignment(uses: uses)
        assignment.firstRowIsNames = true
        return assignment
    }

    private func preview(_ csv: String, _ uses: [ColumnUse], _ vault: UnlockedVault) throws -> ImportPreview {
        try CSVImport(table(csv), assignment: confirmed(uses)).preview(against: vault.credentials)
    }

    private func github(totp: String = "") -> CredentialDraft {
        CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "alice", password: "pw",
                        totpSecret: totp)
    }

    // MARK: Which files open the screen

    @Test(arguments: [
        "title,username,password", "Web Site,Login Name,Password", "Benutzername,Kennwort",
        "name,url,username,password,pin",
    ])
    func aRowOfKnownNamesIsTakenForColumnNames(header: String) throws {
        let table = try table(header + "\n" + String(repeating: "x,", count: header.split(separator: ",").count - 1) + "x\n")
        #expect(table.source == nil)
        #expect(table.namesAreKnown)
    }

    /// Names VaultKeep does not know, or a first login: only the user can tell.
    @Test(arguments: [
        "Service,User ID,Passphrase", "Namn,Webbplats,Användarnamn,Lösenord", "GitHub,alice,password",
        "My bank,login,hunter2", "Router,user,password", "account,pin,password",
    ])
    func anUnclearFirstRowIsImportedOnlyOnceTheUserSaysItNamesTheColumns(first: String) throws {
        let table = try table(first + "\nA,b,c" + (first.hasPrefix("Namn") ? ",d" : "") + "\n")
        #expect(!table.namesAreKnown)

        var assignment = ColumnAssignment(uses: [.field(.title), .field(.password), .secretField])
        if table.columns.count == 4 { assignment.uses.append(.secretField) }
        #expect(throws: ColumnAssignment.Problem.unconfirmedNames) { try CSVImport(table, assignment: assignment) }

        assignment.firstRowIsNames = true
        #expect(try CSVImport(table, assignment: assignment).rowCount == 1)
    }

    @Test(arguments: [
        "A,https://a.example,bob,hunter2\n",
        "GitHub,alice@example.com,hunter2\n",
        "title,www.example.com,password\nA,b,c\n",
        "title;username;password\nA;b;c\n",
        "password\nhunter2\n",
    ])
    func aFileWithoutARowOfColumnNamesIsRefused(csv: String) {
        #expect(throws: ImportError.noHeader) { try CSVTable(Data(csv.utf8)) }
    }

    @Test func onlyTitlesWebsitesAndUsernamesShowTheirValuesUnasked() {
        let shown: [ColumnUse] = [.field(.title), .field(.url), .field(.username)]
        let never: [ColumnUse] = [.field(.password), .field(.totp)]
        let onRequest: [ColumnUse] = [.secretField, .leftOut, .field(.notes)]
        #expect(shown.allSatisfy { $0.samples == .shown })
        #expect(never.allSatisfy { $0.samples == .hidden })
        #expect(onRequest.allSatisfy { $0.samples == .onRequest })
    }

    // MARK: Preselection and what is required

    @Test func commonNamesArePreselectedEachFieldOnce() {
        let columns = ["Account Name", "Web Site", "URL", "User", "E-mail", "PASSWORD", "password 2", "TOTP",
                       "Comments", "pin"]
        #expect(ColumnAssignment(suggestedFor: columns).uses == [
            .field(.title), .secretField, .field(.url), .field(.username), .secretField, .field(.password), .secretField,
            .field(.totp), .field(.notes), .secretField,
        ])
    }

    @Test(arguments: [
        ([ColumnUse.field(.title), .field(.username), .secretField], ColumnAssignment.Problem.noPassword),
        ([.secretField, .field(.username), .field(.password)], .noTitleOrWebsite),
        ([.field(.title), .field(.password), .field(.password)], .twice(.password)),
        ([.field(.url), .field(.url), .field(.password)], .twice(.url)),
    ])
    func anAssignmentThatCannotBeImportedSaysWhy(uses: [ColumnUse], problem: ColumnAssignment.Problem) throws {
        #expect(ColumnAssignment(uses: uses).problem == problem)
        #expect(throws: problem) {
            try CSVImport(table("title,user,password\nA,b,c\n"), assignment: ColumnAssignment(uses: uses))
        }
    }

    // MARK: Nothing disappears silently

    @Test func otherColumnsBecomeSecretFieldsAndLeftOutOnesAreNamed() throws {
        let csv = "title,password,pin,pin,,empty,junk\nBank,pw, 0007 ,8,extra,,x\n"
        let preview = try preview(csv, [.field(.title), .field(.password), .secretField, .secretField, .secretField,
                                        .secretField, .leftOut], vault())

        #expect(preview.added.map(\.draft.customFields) == [[
            CustomField(name: "pin", value: " 0007 ", isSecret: true),
            CustomField(name: "pin 2", value: "8", isSecret: true),
            CustomField(name: "Column 5", value: "extra", isSecret: true),
        ]])
        #expect(preview.keptColumns == ["pin", "pin 2", "Column 5"])
        #expect(preview.leftOut == ["junk"])
        #expect(preview.source == nil)
    }

    @Test func aCodeThatCannotBeUsedBecomesASecretFieldWithAWarning() throws {
        let csv = "title,password,code\nA,pw,\(Self.secret)\nB,pw,not a key!\nC,pw,\n"
        let preview = try preview(csv, [.field(.title), .field(.password), .field(.totp)], vault())

        #expect(preview.added.map(\.draft.totpSecret) == [Self.secret, "", ""])
        #expect(preview.added.map(\.draft.customFields) == [
            [], [CustomField(name: "code", value: "not a key!", isSecret: true)], [],
        ])
        #expect(preview.unusableCodes == [3])
    }

    @Test func rowsOfAnotherLengthAreNotReadAndNotSampled() throws {
        let csv = "title,password,pin\nshort,1\nA,pw,1\nlong,1,2,3\n"
        #expect(try table(csv).samples(of: 0) == ["A"])
        let preview = try preview(csv, [.field(.title), .field(.password), .secretField], vault())
        #expect(preview.added.map(\.number) == [3])
        #expect(preview.unreadable == [2, 4])
    }

    @Test func samplesAreTheFirstThreeRowsOnOneShortLine() throws {
        let long = String(repeating: "a", count: 200)
        let table = try table("title,password\n\"one\ntwo\",1\n\(long),2\nC,3\nD,4\n")
        let samples = table.samples(of: 0)
        #expect(samples.count == 3)
        #expect(samples[0] == "one two")
        #expect(samples[1].count < 80)
    }

    @Test func aFileWithAHundredColumnsKeepsThemAll() throws {
        let names = (1...98).map { "extra\($0)" }
        let csv = (["title", "password"] + names).joined(separator: ",") + "\nA,pw," + names.joined(separator: ",") + "\n"
        let table = try table(csv)
        let preview = try CSVImport(table, assignment: confirmed(ColumnAssignment(suggestedFor: table.columns).uses))
            .preview(against: [])
        #expect(preview.added.first?.draft.customFields.map(\.value) == names)
    }

    // MARK: Already saved, and updating

    /// Without a website the title is all that says which account a row is.
    @Test func aRowWithoutAWebsiteIsNotTakenForAnotherAccountWithTheSamePassword() throws {
        let csv = "title,user,password\nSpotify,alice,pw\nGitHub,alice,pw\n"
        let preview = try preview(csv, [.field(.title), .field(.username), .field(.password)], vault([github()]))
        #expect(preview.added.map(\.draft.title) == ["Spotify"])
        #expect(preview.alreadySaved == [3])
    }

    @Test func aRowWithValuesOnlyInLeftOutColumnsIsNoLogin() throws {
        let csv = "title,password,junk\n,,x\nGitHub,new,y\n"
        let vault = try vault([github()])
        let preview = try preview(csv, [.field(.title), .field(.password), .leftOut], vault)
        #expect(preview.empty == [2])
        #expect(preview.alreadySaved.isEmpty)
        #expect(preview.added.map(\.number) + preview.conflicts.map(\.number) == [3])
    }

    @Test func theSameCodeWrittenAnotherWayIsAlreadySaved() throws {
        let csv = "title,website,user,password,code\nGitHub,https://github.com,alice,pw,jbsw y3dp ehpk 3pxp\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        #expect(try preview(csv, uses, vault([github(totp: Self.secret)])).alreadySaved == [2])
    }

    @Test func aRowWithAnExtraValueIsNotTakenForAlreadySaved() throws {
        let csv = "title,website,user,password,pin\nGitHub,https://github.com,alice,pw,1234\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .secretField]
        let vault = try vault([github()])
        let first = try preview(csv, uses, vault)
        #expect(first.alreadySaved.isEmpty)
        #expect(first.conflicts.map(\.differences) == [[.customFields]])

        try vault.apply(first.batch(choices: [2: .update]))
        #expect(vault.credentials.first?.customFields.value == [CustomField(name: "pin", value: "1234", isSecret: true)])
        #expect(try preview(csv, uses, vault).alreadySaved == [2])
    }

    /// The saved code stays, and the file's is added as a secret field, for one conflict or for all of them.
    @Test func anUpdateKeepsTheSavedOneTimeCodeAndAddsTheFilesAsASecretField() throws {
        let other = "GEZDGNBVGY3TQOJQ"
        let csv = "title,website,user,password,code\nGitHub,https://github.com,alice,new,\(other)\n"
            + "Mail,https://mail.example,bob,new,\(other)\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        var mail = github(totp: Self.secret)
        (mail.title, mail.urls, mail.username) = ("Mail", ["https://mail.example"], "bob")
        let vault = try vault([github(totp: Self.secret), mail])
        let first = try preview(csv, uses, vault)
        #expect(first.conflicts.map(\.canUpdate) == [true, true])
        #expect(first.conflicts.map(\.setsCodeAside) == [true, true])

        try vault.apply(first.batch(choices: [2: .update, 3: .update]))

        let field = CustomField(name: "Unused one-time code secret", value: other, isSecret: true)
        #expect(vault.credentials.map(\.totpSecret.value) == [Self.secret, Self.secret])
        #expect(vault.credentials.map(\.customFields.value) == [[field], [field]])
        #expect(vault.credentials.map { $0.passwordHistory.map(\.password) } == [["pw"], ["pw"]])
        let second = try preview(csv, uses, vault)
        #expect(second.alreadySaved == [2, 3])
        #expect(second.added.isEmpty && second.conflicts.isEmpty)
    }

    /// Written another way it is still the code the login holds.
    @Test func aCodeHeldAsASecretFieldIsNotAddedAgain() throws {
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        let vault = try vault([github(totp: Self.secret)])
        let header = "title,website,user,password,code\nGitHub,https://github.com,alice,"
        try vault.apply(preview(header + "pw,GEZDGNBVGY3TQOJQ\n", uses, vault).batch(choices: [2: .update]))

        #expect(try preview(header + "pw,gezd gnbv gy3t qojq\n", uses, vault).alreadySaved == [2])
        let changed = try preview(header + "new,gezd gnbv gy3t qojq\n", uses, vault)
        #expect(changed.conflicts.map(\.differences) == [[.password]])
        #expect(changed.conflicts.map(\.setsCodeAside) == [false])
        try vault.apply(changed.batch(choices: [2: .update]))
        #expect(vault.credentials.first?.customFields.value.map(\.value) == ["GEZDGNBVGY3TQOJQ"])
    }

    /// The user agreed to what the preview said, so a code that would now be set aside needs a new one.
    @Test func aPreviewSaysSomethingElseOnceACodeWouldBeSetAside() throws {
        let csv = "title,website,user,password,code\nGitHub,https://github.com,alice,pw,GEZDGNBVGY3TQOJQ\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        let vault = try vault([github()])
        let shown = try preview(csv, uses, vault)
        let login = try #require(vault.credentials.first)

        try vault.update(login.id, to: github(totp: Self.secret))

        #expect(try !shown.saysTheSame(as: preview(csv, uses, vault)))
    }

    /// A code that is only set aside, e.g. from a paste, still goes into the empty field it belongs in.
    @Test func aLoginWhoseCodeFieldIsEmptyCanStillTakeACodeItHoldsAsAField() throws {
        let csv = "title,website,user,password,code\nGitHub,https://github.com,alice,pw,GEZDGNBVGY3TQOJQ\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        var saved = github()
        saved.customFields = [CustomField(name: "Unused one-time code secret", value: "GEZDGNBVGY3TQOJQ", isSecret: true)]
        let vault = try vault([saved])

        let first = try preview(csv, uses, vault)
        #expect(first.conflicts.map(\.differences) == [[.totp]])
        try vault.apply(first.batch(choices: [2: .update]))

        #expect(vault.credentials.first?.totpSecret.value == "GEZDGNBVGY3TQOJQ")
        #expect(try preview(csv, uses, vault).alreadySaved == [2])
    }

    @Test func aLoginWithoutACodeSetsNoneAside() throws {
        let csv = "title,website,user,password,code\nGitHub,https://github.com,alice,pw,GEZDGNBVGY3TQOJQ\n"
        let uses: [ColumnUse] = [.field(.title), .field(.url), .field(.username), .field(.password), .field(.totp)]
        let conflict = try #require(preview(csv, uses, vault([github()])).conflicts.first)
        #expect(conflict.canUpdate && !conflict.setsCodeAside)
    }
}
