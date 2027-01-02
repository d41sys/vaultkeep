import Foundation
import Testing
@testable import VaultCore

/// The files are written by hand with made-up data, with the columns that others describe.
@Suite struct DashlaneTests {
    private static let loginColumns = "username,username2,username3,title,password,note,url,category,otpUrl"
    private static let paymentColumns = "type,account_name,account_holder,cc_number,code,expiration_month,expiration_year,"
        + "routing_number,account_number,country,issuing_bank,note,name"
    private static let idColumns = "type,number,name,issue_date,expiration_date,place_of_issue,state"
    private static let personalColumns = "type,title,first_name,middle_name,last_name,login,date_of_birth,place_of_birth,email,"
        + "email_type,item_name,phone_number,address,country,state,city,zip,address_recipient,address_building,"
        + "address_apartment,address_floor,address_door_code,job_title,url"

    private static let password = "a\"b,c\r\nd\n\u{65}\u{301} ,\"\""
    private static let quoted = "\"" + password.replacing("\"", with: "\"\"") + "\""

    private static let files: [(name: String, text: String)] = [
        ("credentials.csv", """
            \(loginColumns)
            bob,bob2,bob@mail.example,Mail,\(quoted),"one
            two",https://mail.example,"Work, Travel",otpauth://totp/Mail?secret=MADEUPSECRETWORD
            ann,,,,blue-Kettle-7,,https://shop.example,noCategory,
            """),
        ("securenotes.csv", "title,note,category\r\nDoor,the code,Home\r\n"),
        ("payments.csv", """
            \(paymentColumns)
            payment_card,Bob B,,4111111111111111,123,4,2031,,,VN,US-NO_TYPE,for trips,Blue card
            bank,Savings,Bob B,,,,,021,777,UNIVERSAL,Made-up Bank,,
            """),
        ("ids.csv", "\(idColumns)\npassport,X1,Bob B,2022-1-30,2032-1-30,Hue,\n"),
        ("personalInfo.csv", """
            \(personalColumns)
            name,MR,Bob,,B,bob,2000-01-30,Hue,,,,,,,,,,,,,,,,
            address,,,,,,,,,,Home,,1 Main St,VN,,Hue,530000,,,,,42,,
            """),
    ]

    private func archive(_ files: [(name: String, text: String)] = Self.files, folder: String = "") -> Data {
        Zip.archive(files.map { .init(folder + $0.name, Data($0.text.utf8), deflated: true) })
    }

    private func preview(_ data: Data, _ saved: [Credential] = []) throws -> ImportPreview {
        try LoginImport(archive: data).preview(against: saved)
    }

    private func imported(_ preview: ImportPreview) throws -> [Credential] {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.apply(preview.batch(choices: [:]))
        return vault.items
    }

    private func items(_ name: String, _ text: String) throws -> [Credential] { try imported(preview(archive([(name, text)]))) }

    private func refusal(_ data: Data) -> DashlaneFileError? {
        do { _ = try LoginImport(archive: data) } catch { return error as? DashlaneFileError }
        return nil
    }

    private func secret(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: true) }
    private func plain(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: false) }

    @Test func allFiveFilesGiveEachItemOnce() throws {
        let preview = try preview(archive())
        #expect(preview.itemSource == .dashlane && preview.sourceName == "Dashlane")
        #expect(preview.addedKinds == [.login: 2, .note: 5, .card: 1])
        #expect(preview.notImported(choices: [:]).isEmpty && preview.keptColumns.isEmpty && preview.unusableCodes.isEmpty)
        let items = try imported(preview)
        #expect(items.count == 8)
        func item(_ title: String) throws -> Credential {
            let found = items.filter { $0.title.value == title }
            #expect(found.count == 1, "\(title)")
            return try #require(found.first)
        }

        let mail = try item("Mail")
        #expect(mail.kind == .login && mail.username.value == "bob" && mail.notes.value == "one\ntwo")
        #expect(mail.password.value.hasSameBytes(as: Self.password))
        #expect(mail.urls.value == ["https://mail.example"] && mail.tags.value == ["Work", "Travel"])
        #expect(mail.totpSecret.value == "otpauth://totp/Mail?secret=MADEUPSECRETWORD")
        #expect(mail.customFields.value == [plain("Second username", "bob2"), plain("Third username", "bob@mail.example")])
        let shop = try item("shop.example")
        #expect(shop.password.value == "blue-Kettle-7" && shop.tags.value.isEmpty)

        let note = try item("Door")
        #expect(note.kind == .note && note.notes.value == "the code" && note.tags.value == ["Home"])

        let card = try item("Blue card"), values = try #require(card.card)
        #expect(card.kind == .card && card.notes.value == "for trips" && card.customFields.value == [plain("Country", "VN")])
        #expect(values.holder.value == "Bob B" && values.number.value == "4111111111111111")
        #expect(values.expiry.value == "04/2031" && values.code.value == "123")

        let bank = try item("Savings")
        #expect(bank.kind == .note && bank.tags.value == ["bank account"])
        #expect(bank.customFields.value == [secret("Account holder", "Bob B"), secret("Routing number", "021"),
                                            secret("Account number", "777"), secret("Bank", "Made-up Bank")])
        let passport = try item("Passport of Bob B")
        #expect(passport.kind == .note && passport.tags.value == ["passport"])
        #expect(passport.customFields.value == [secret("Number", "X1"), secret("Name", "Bob B"), secret("Issue date", "2022-1-30"),
                                                secret("Expiry date", "2032-1-30"), secret("Place of issue", "Hue")])
        let person = try item("Bob B"), home = try item("Home")
        #expect(person.tags.value == ["identity"] && home.tags.value == ["address"])
        #expect(home.customFields.value == [secret("Address", "1 Main St"), secret("Country", "VN"), secret("City", "Hue"),
                                            secret("Postal code", "530000"), secret("Door code", "42")])
        #expect(person.customFields.value == [
            secret("Form of address", "MR"), secret("First name", "Bob"), secret("Last name", "B"), secret("Username", "bob"),
            secret("Date of birth", "2000-01-30"), secret("Place of birth", "Hue"),
        ])
    }

    @Test func theSameFileTwiceMakesNoDoubles() throws {
        let saved = try imported(preview(archive()))
        let again = try preview(archive(), saved)
        #expect(again.importCount(choices: [:]) == 0 && again.alreadySaved.count == 8 && again.conflicts.isEmpty)
    }

    @Test func anUnknownColumnIsNamedAndItsValueKept() throws {
        let text = "username,username2,username3,title,password,note,url,category,otpUrl,colour,empty,Title\nbob,,,Mail,pw,,,,,red,,other\n"
        let preview = try preview(archive([("credentials.csv", text)]))
        #expect(preview.keptColumns == ["colour", "Title"])
        #expect(try imported(preview).map(\.customFields.value) == [[secret("colour", "red"), secret("Title", "other")]])
    }

    @Test func oneFileAloneIsKnownByItsColumns() throws {
        let counts = [2, 1, 2, 1, 2]
        for (file, count) in zip(Self.files, counts) {
            let contents = try #require(LoginImport(dashlane: CSVTable(Data(file.text.utf8))), "\(file.name)")
            #expect(contents.preview(against: []).added.count == count, "\(file.name)")
        }
        #expect(try LoginImport(dashlane: CSVTable(Data("title,note\nDoor,x\n".utf8))) != nil)
        for other in ["name,url,username,password,note\nA,https://a.example,ada,pw,\n", "title,note,price\nA,b,1\n", "type,number\na,1\n"] {
            #expect(try LoginImport(dashlane: CSVTable(Data(other.utf8))) == nil, "\(other)")
        }
    }

    @Test func theOlderColumnsAreRead() throws {
        let logins = try items("credentials.csv", "username,username2,username3,title,password,note,url,category,otpSecret\nbob,,,Mail,pw,,,,MADEUPSECRETWORD\n")
        #expect(logins.map(\.totpSecret.value) == ["MADEUPSECRETWORD"])
        let both = try items("credentials.csv", "username,username2,title,password,otpSecret,otpUrl\n"
            + "bob,,Mail,pw,MADEUPSECRETWORD,otpauth://totp/Mail?secret=MADEUPSECRETWORD\n")
        #expect(both.map(\.totpSecret.value) == ["otpauth://totp/Mail?secret=MADEUPSECRETWORD"])
        #expect(both.map(\.customFields.value) == [[]])
        let cards = try items("payments.csv", "type,account_name,account_holder,cc_number,code,expiration_month,expiration_year,routing_number,"
            + "account_number,country,issuing_bank\ncredit_card,Bob B,,4111111111111111,123,01,2031,,,US,\n")
        #expect(cards.map(\.kind) == [.card] && cards.first?.title.value == "Visa" && cards.first?.card?.holder.value == "Bob B")
    }

    @Test func aTypeThatIsNotKnownBecomesAField() throws {
        let made = try items("payments.csv", "\(Self.paymentColumns)\nbarter,Shells,,,,,,,,,,,\n")
        #expect(made.map(\.kind) == [.note] && made.map(\.title.value) == ["Shells"] && made.map(\.tags.value) == [["payment"]])
        #expect(made.map(\.customFields.value) == [[secret("Type", "barter")]])
    }

    @Test func whatIsNotImportedIsListed() throws {
        let files = [("credentials.csv", "\(Self.loginColumns)\nbob,,,Mail,pw,,,,\nbob,pw\n,,,,,,,Work,\n"), ("wifi.csv", "ssid\ncafe\n"),
                     ("other/ids.csv", "x")]
        let preview = try preview(archive(files))
        #expect(preview.notImported(choices: [:]) == [
            .init(2, .unreadable), .init(3, .empty),
            .init(nil, .outsideItems("ZIP file", key: "wifi.csv")), .init(nil, .outsideItems("ZIP file", key: "other/ids.csv")),
        ])
        #expect(preview.names[2] == "credentials.csv, row 3" && preview.added.count == 1)
    }

    @Test func aFolderInTheZIPFileIsNoMatter() throws {
        for folder in ["Dashlane CSV/", "../../", "C:\\export\\"] {
            #expect(try preview(archive(folder: folder)).added.count == 8, "\(folder)")
        }
        let packed = Zip.archive([.init("a/", Data()), .init("a/Credentials.csv", Data(Self.files[0].text.utf8)),
                                  .init("__MACOSX/a/._Credentials.csv", Data("x".utf8)), .init("a/.DS_Store", Data("x".utf8))])
        let read = try preview(packed)
        #expect(read.added.count == 2 && read.notImported(choices: [:]).isEmpty)
    }

    @Test func aFileThatCannotBeReadSaysWhy() {
        let name = "credentials.csv", columns = Self.loginColumns
        #expect(refusal(archive([(name, "\(columns)\nbob,,,Mail,\"pw,,,,\n")])) == .badQuotes(file: name, row: 2))
        #expect(refusal(archive([(name, "a,b\n1,2\n")])) == .unknownColumns(file: name))
        #expect(refusal(archive([(name, columns), ("ids.csv", "")])) == .noItems)
        #expect(refusal(Zip.archive([.init(name, Data("\(columns)\nbob,,,Mail,".utf8) + [0xFF, 0xFE] + Data(",,,,\n".utf8))])) == .notText(file: name))

        var entry = Zip.Entry(name, Data("\(columns)\nbob,,,Mail,pw,,,,\n".utf8))
        entry.crc = 1
        #expect(refusal(Zip.archive([entry])) == .damaged(file: name))
        entry.flags = 1
        #expect(refusal(Zip.archive([entry])) == .encrypted)
    }

    @Test func theLimitsHoldForAllFilesTogether() {
        let large = Data("title,note\n".utf8) + Data(repeating: UInt8(ascii: "x"), count: LoginImport.byteLimit)
        #expect(refusal(Zip.archive([.init("securenotes.csv", large, deflated: true)])) == .tooLarge(file: "securenotes.csv"))

        let notes = "title,note\n" + String(repeating: "a,b\n", count: LoginImport.rowLimit)
        #expect(refusal(archive([("securenotes.csv", notes), Self.files[3]])) == .tooManyItems)
        #expect(refusal(archive([("securenotes.csv", notes + "a,b\n")])) == .tooManyItems)
    }

    @Test func anotherZIPFileIsNotTakenForOne() {
        #expect(throws: OnePasswordFileError.notAnExport) { try LoginImport(archive: archive([("holiday.csv", "a,b\n1,2\n")])) }
    }

    @Test func theEncryptedFileIsKnownByItsFirstLine() {
        #expect(LoginImport.isDashlaneSecuredExport(Data("---------- Dashlane Secured Export ----------\n---------- Data BEGIN".utf8)))
        #expect(!LoginImport.isDashlaneSecuredExport(Data("title,note\nDashlane Secured Export,x\n".utf8)))
    }
}
