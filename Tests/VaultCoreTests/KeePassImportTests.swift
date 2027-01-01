import Foundation
import Testing
@testable import VaultCore

@Suite struct KeePassImportTests {
    private static let fullFiles = ["full-31", "full-41", "full-aes-argon2d", "full-chacha-argon2id", "full-aes-aeskdf"]

    private func full(_ name: String = "full-41") throws -> LoginImport {
        try KeePassFiles.open(KeePassFiles.data("\(name).kdbx"), password: KeePassFiles.fullPassword)
    }

    private func millis(_ time: String) throws -> UInt64 { UInt64(try Date(time, strategy: .iso8601).timeIntervalSince1970 * 1000) }

    @Test(arguments: fullFiles) func everyValueArrivesAsTheFileHasIt(_ name: String) throws {
        let preview = try full(name).preview(against: [])
        #expect(preview.sourceName == "KeePass" && preview.itemSource == .keePass)
        #expect(preview.conflicts.isEmpty && preview.completions.isEmpty && preview.alreadySaved.isEmpty)
        let drafts = Dictionary(uniqueKeysWithValues: preview.added.map { ($0.draft.title, $0.draft) })
        func secret(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: true) }
        let expected = [
            CredentialDraft(title: "Northwind Mail",
                            urls: ["https://mail.northwind.example", "https://northwind.example/login", "https://webmail.northwind.example"],
                            username: "mai.tran@example.com", password: "blue-Kettle-7", notes: "Line one\nLine <two> & more",
                            totpSecret: "otpauth://totp/Northwind:mai.tran@example.com?secret=JBSWY3DPEHPK3PXP&period=60&digits=8&issuer=Northwind&algorithm=SHA256",
                            customFields: [.init(name: "Customer number", value: "C-1009"), secret("PIN", "4821"),
                                           .init(name: "Attached files", value: "giấy tờ.txt")],
                            tags: ["mail", "work stuff"]),
            CredentialDraft(title: "Ngân hàng Phương Đông", urls: ["https://phuongdong.example"], username: "nguyễn.văn.ánh",
                            password: "mật-khẩu-Đặc-biệt-9", notes: "Hỏi chị Hằng ở quầy số 3"),
            CredentialDraft(title: "Office VPN", username: "mai", password: "gate-Orchid-5",
                            customFields: [.init(name: "Expires", value: "2027-09-30 10:30:00 UTC")]),
            CredentialDraft(title: "Time code", username: "mai", password: "pw-time-1",
                            totpSecret: "otpauth://totp/?secret=JBSWY3DPEHPK3PXQ&algorithm=SHA512&digits=8&period=60"),
            CredentialDraft(title: "Seed code", username: "mai", password: "pw-seed-1", totpSecret: "JBSWY3DPEHPK3PXR"),
            CredentialDraft(title: "Steam code", username: "mai", password: "pw-steam-1", totpSecret: "steam://JBSWY3DPEHPK3PXS"),
            CredentialDraft(title: "Counter code", username: "mai", password: "pw-hotp-1",
                            customFields: [secret("HmacOtp-Counter", "7"), secret("HmacOtp-Secret-Base32", "JBSWY3DPEHPK3PXT")]),
            CredentialDraft(title: "Broken link", username: "mai", password: "{REF:P@I:00112233445566778899AABBCCDDEEFF}"),
            CredentialDraft(title: "Loop A", username: "a", password: "{REF:P@I:A0000000000000000000000000000013}"),
            CredentialDraft(title: "Loop B", username: "b", password: "{REF:P@I:A0000000000000000000000000000012}"),
            CredentialDraft(title: "Passkey shop", urls: ["https://shop.example"], username: "mai", password: "shop-Pw-3", tags: ["Passkey"]),
            CredentialDraft(title: "Bastion", urls: ["https://bastion.example/?u=mai"], username: "mai.tran@example.com",
                            password: "blue-Kettle-7", tags: ["Work/Servers"]),
        ]
        #expect(drafts.count == expected.count && preview.added.count == expected.count)
        for var draft in expected {
            var found = try #require(drafts[draft.title], "\(draft.title)")
            // KeePassXC writes the fields of its own in an order of its own.
            for path in [\CredentialDraft.customFields] { found[keyPath: path].sort { $0.name < $1.name }; draft[keyPath: path].sort { $0.name < $1.name } }
            #expect(found == draft)
            #expect(found.password.hasSameBytes(as: draft.password) && found.username.hasSameBytes(as: draft.username))
        }
        let mail = try #require(preview.added.first { $0.draft.title == "Northwind Mail" })
        #expect(mail.history.map(\.password) == ["second-Lamp-2", "first-Lamp-1"])
        #expect(try mail.history.map(\.stamp.millis) == [millis("2025-02-01T00:00:00Z"), millis("2024-02-01T00:00:00Z")])
        #expect(preview.added.allSatisfy { $0.draft.title == "Northwind Mail" || $0.history.isEmpty })
    }

    @Test(arguments: fullFiles) func whatIsNotImportedIsListed(_ name: String) throws {
        let preview = try full(name).preview(against: [])
        func list(_ what: Omission.What) -> [String?] {
            preview.notImported(choices: [:]).filter { $0.what == what }.map { $0.number.flatMap { preview.names[$0] } }
        }
        #expect(list(.passkey) == ["Passkey shop"])
        #expect(list(.reference("Password")) == ["Broken link", "Loop A", "Loop B"])
        #expect(list(.attachment("giấy tờ.txt")) == ["Northwind Mail"])
        #expect(list(.trashed) == ["Deleted login"])
        #expect(list(.folder("Empty group", trashed: false)) == [nil])
        #expect(list(.outsideItems("Group “Work”", key: nil)) == [nil])
        #expect(preview.notImported(choices: [:]).count == 8)
        #expect(preview.trashed == 1 && preview.attachedFiles == 1)
        #expect(preview.unusableCodes.map { preview.names[$0] } == ["Counter code"])
        // Of a passkey and of a deleted login, nothing else goes any further.
        let all = String(reflecting: preview)
        for secret in ["INVENTED-passkey", "Y3JlZC1pZA", "dXNlcg", "deleted-Pw-0"] { #expect(!all.contains(secret)) }
    }

    @Test(arguments: fullFiles) func importingAFileTwiceAddsNothing(_ name: String) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        vault.apply(try full(name).preview(against: vault.items).batch(choices: [:]))
        #expect(vault.items.count == 12)
        // Saved another way, it still is the same file.
        for other in Set([name, "full-31"]) {
            let again = try full(other).preview(against: vault.items)
            #expect(again.added.isEmpty && again.conflicts.isEmpty && again.completions.isEmpty)
            #expect(again.alreadySaved.count == 12)
        }
    }

    // MARK: References

    private func drafts(_ root: String, meta: String = "") throws -> [CredentialDraft] {
        try KeePassFiles.logins(root: root, meta: meta).rows.map(\.draft)
    }

    private func omissions(_ root: String, meta: String = "") throws -> [Omission] {
        try KeePassFiles.logins(root: root, meta: meta).preview(against: []).notImported(choices: [:])
    }

    /// What "x" becomes in the password of a login, next to another login.
    private func password(_ text: String, beside others: String? = nil) throws -> String {
        let other = KeePassFiles.entry(2, [("Title", "Other one"), ("UserName", "lan"), ("Password", "secret-2"),
                                           ("URL", "https://b.example"), ("Notes", "a note"), ("Shelf", "top")])
        return try #require(try drafts(KeePassFiles.entry(1, [("Title", "First"), ("Password", text)]) + (others ?? other)).first).password
    }

    @Test(arguments: [
        ("{REF:P@T:Other one}", "secret-2"), ("{ref:p@t:one oth}", "secret-2"), ("{REF:P@U:LAN}", "secret-2"),
        ("{REF:P@A:b.example}", "secret-2"), ("{REF:P@N:note}", "secret-2"), ("{REF:P@O:top}", "secret-2"),
        ("{REF:T@U:lan}", "Other one"), ("{REF:U@T:Other}", "lan"),
        ("{REF:A@T:Other}", "https://b.example"), ("{REF:N@T:Other}", "a note"), ("a{REF:U@T:Other}b{REF:P@T:Other}c", "alanbsecret-2c"),
        // One that leads nowhere, or is none.
        ("{REF:P@T:nobody}", "{REF:P@T:nobody}"), ("{REF:X@T:Other}", "{REF:X@T:Other}"), ("{REF:P@X:Other}", "{REF:P@X:Other}"),
        // The text of the reference is then in two passwords.
        ("{REF:P@P:secret-2}", "{REF:P@P:secret-2}"),
        ("{REF:P@T:}", "{REF:P@T:}"), ("{REF:", "{REF:"), ("{REF:}", "{REF:}"), ("{REF:P@T:Other", "{REF:P@T:Other"),
        ("{REF:P@T:-First}", "{REF:P@T:-First}"), ("{REF:P@T:\"Other\"}", "{REF:P@T:\"Other\"}"), ("{NOREF}", "{NOREF}"),
    ])
    func aReferenceStandsForTheFieldOfOneLogin(_ text: String, _ result: String) throws {
        #expect(try password(text) == result)
    }

    @Test func aReferenceByIDIsFollowedFromLoginToLogin() throws {
        func link(_ number: Int, to other: Int) -> String {
            KeePassFiles.entry(number, [("Title", "Login \(number)"), ("Password", "{REF:P@I:\(KeePassFiles.reference(other))}")])
        }
        let end = KeePassFiles.entry(5, [("Title", "End"), ("Password", "end-Pw")])
        #expect(try drafts(link(1, to: 2) + link(2, to: 3) + link(3, to: 5) + end).map(\.password) == [String](repeating: "end-Pw", count: 4))
        // To itself, and in a circle that another login leads into.
        for root in [link(1, to: 1), link(1, to: 2) + link(2, to: 3) + link(3, to: 2)] {
            let passwords = try drafts(root).map(\.password)
            #expect(passwords.allSatisfy { $0.hasPrefix("{REF:P@I:") })
            #expect(try omissions(root).count { $0.what == .reference("Password") } == passwords.count)
        }
    }

    @Test func aReferenceThatSeveralLoginsMatchIsLeftAndListed() throws {
        let twins = (2...3).map { KeePassFiles.entry($0, [("Title", "Twin"), ("Password", "pw-\($0)")]) }.joined()
        let root = KeePassFiles.entry(1, [("Title", "First"), ("Password", "{REF:P@T:Twin}")]) + twins
        #expect(try drafts(root)[0].password == "{REF:P@T:Twin}")
        #expect(try omissions(root) == [.init(1, .reference("Password"))])
    }

    /// Titles, usernames and websites are shown to anyone who looks at the list.
    @Test func aPasswordIsPutOnlyWhereItStaysSecret() throws {
        let other = KeePassFiles.entry(2, [("Title", "Other"), ("UserName", "{REF:P@I:\(KeePassFiles.reference(2))}"), ("Password", "secret-2")])
        let fields = ["Title", "UserName", "URL", "Notes", "Door"].map { ($0, "{REF:P@I:\(KeePassFiles.reference(2))}") }
        let root = KeePassFiles.entry(1, fields) + other
        let draft = try #require(try drafts(root).first)
        #expect([draft.title, draft.username, draft.urls[0], draft.notes].allSatisfy { $0.hasPrefix("{REF:P@I:") })
        #expect(draft.customFields == [.init(name: "Door", value: "secret-2", isSecret: true)])
        #expect(Set(try omissions(root).filter { $0.number == 1 }.map(\.what))
            == [.reference("Title"), .reference("UserName"), .reference("URL"), .reference("Notes")])
    }

    /// Each login stands for the next one twice: followed to the end, the texts would fill any memory.
    @Test(.timeLimit(.minutes(5))) func referencesThatGrowWithoutEndStop() throws {
        let many = (1...200).map { number in
            KeePassFiles.entry(number, [("Title", "Login \(number)"), ("Notes", String(repeating: "{REF:N@I:\(KeePassFiles.reference(number + 1))}", count: 50))])
        }.joined() + KeePassFiles.entry(201, [("Title", "End"), ("Notes", String(repeating: "x", count: 1000))])
        #expect(try drafts(many).count == 201)
        // A password that grows like this is none.
        #expect(throws: KeePassFileError.tooManyParts) { try drafts(many.replacing("Notes", with: "Password").replacing("REF:N", with: "REF:P")) }
    }

    // MARK: One-time codes

    private func code(_ fields: [(String, String)]) throws -> (secret: String, fields: [CustomField], isListed: Bool) {
        let file = try KeePassFiles.logins(root: KeePassFiles.entry(1, [("Title", "Code")] + fields))
        let draft = try #require(file.rows.first).draft
        return (draft.totpSecret, draft.customFields, file.unusableCodes == [1])
    }

    @Test func codesOfEveryProgramAreRead() throws {
        let key = Data("12345678901234567890".utf8), base32 = Base32.encode(key)
        #expect(base32 == "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        for fields in [
            [("otp", base32)], [("otp", "key=\(base32)&amp;step=30&amp;size=6")],
            [("TimeOtp-Secret", "12345678901234567890")], [("TimeOtp-Secret-Base64", key.base64EncodedString())],
            [("TimeOtp-Secret-Hex", key.map { String(format: "%02x", $0) }.joined())],
            [("TimeOtp-Secret-Base32", base32), ("TimeOtp-Algorithm", "HMAC-SHA-1"), ("TimeOtp-Length", "6"), ("TimeOtp-Period", "30")],
            [("TOTP Seed", base32)], [("TOTP Seed", base32), ("TOTP Settings", "30;6")],
            // The same code twice is one code.
            [("otp", "otpauth://totp/a?secret=\(base32)"), ("TOTP Seed", base32)],
        ] {
            let read = try code(fields)
            #expect(read.secret.isSameCode(as: base32), "\(fields)")
            #expect(read.fields.isEmpty && !read.isListed, "\(fields)")
        }
        let keeOtp = try code([("otp", "key=\(base32)&amp;size=8&amp;otpHashMode=Sha512")])
        #expect(TOTP(keeOtp.secret) == TOTP(secret: key, algorithm: .sha512, digits: 8))
    }

    @Test func aCodeThatCannotBeComputedStaysAsASecretField() throws {
        for fields in [
            [("otp", "no code!")], [("otp", "key=ABCD&amp;type=hotp&amp;counter=3")], [("TimeOtp-Secret-Hex", "xyz")],
            [("TimeOtp-Secret-Base32", "ABCDEFGH"), ("TimeOtp-Algorithm", "HMAC-MD5")],
            [("TimeOtp-Secret-Base32", "ABCDEFGH"), ("TimeOtp-Length", "99")], [("TimeOtp-Secret", "a"), ("TimeOtp-Secret-Hex", "61")],
            [("TOTP Seed", "ABCDEFGH"), ("TOTP Settings", "0;6")], [("TOTP Seed", "ABCDEFGH"), ("TOTP Settings", "60;S")],
            [("HmacOtp-Secret", "abc"), ("HmacOtp-Counter", "5")],
        ] {
            let read = try code(fields)
            #expect(read.secret.isEmpty && read.isListed, "\(fields)")
            #expect(read.fields == fields.map { .init(name: $0.0, value: $0.1.replacingOccurrences(of: "&amp;", with: "&"), isSecret: true) })
        }
    }

    // MARK: Groups, versions and the rest

    @Test func groupsBecomeOneTagAndTheBinIsLeftOut() throws {
        let login = { KeePassFiles.entry($0, [("Title", "Login \($0)"), ("Password", "pw")]) }
        let root = login(1) + KeePassFiles.group(10, "Home", "<Tags>family;  garden</Tags>" + KeePassFiles.group(11, "Bank", login(2)))
            + KeePassFiles.group(12, "Bin", login(3) + KeePassFiles.group(13, "Old", login(4)))
        let meta = "<RecycleBinUUID>\(KeePassFiles.id(12))</RecycleBinUUID>"
        #expect(try drafts(root, meta: meta).map(\.tags) == [[], ["family", "garden", "Home/Bank"]])
        #expect(try omissions(root, meta: meta) == [.init(3, .trashed), .init(4, .trashed)])
        // Without a bin, a group of that name is one like any other.
        #expect(try drafts(root).count == 4)
    }

    @Test func aBinThatIsTurnedOffIsAGroupLikeAnyOther() throws {
        let root = KeePassFiles.group(12, "Bin", KeePassFiles.entry(1, [("Title", "Login"), ("Password", "pw")]))
        let bin = "<RecycleBinUUID>\(KeePassFiles.id(12))</RecycleBinUUID>"
        func enabled(_ value: String) -> String { "<RecycleBinEnabled>\(value)</RecycleBinEnabled>" }
        for meta in [enabled("False") + bin, bin + enabled("False")] {
            #expect(try drafts(root, meta: meta).map(\.tags) == [["Bin"]])
            #expect(try omissions(root, meta: meta).isEmpty)
        }
        #expect(try omissions(root, meta: enabled("True") + bin) == [.init(1, .trashed)])
    }

    /// The file lists the earlier versions from the oldest on.
    @Test func ofOldPasswordsWithoutTimesTheNewestAreKept() throws {
        let earlier = (1...60).map { KeePassFiles.entry(1, [("Password", "old \($0)")]) }.joined()
        let root = KeePassFiles.entry(1, [("Title", "Login"), ("Password", "now")], more: "<History>\(earlier)</History>")
        let row = try #require(try KeePassFiles.logins(root: root).rows.first)
        #expect(row.history.map(\.password) == (11...60).reversed().map { "old \($0)" })
        #expect(try omissions(root) == [.init(1, .oldPasswords(10))])
    }

    @Test func anEmptyEntryInAGroupIsNoLogin() throws {
        let root = KeePassFiles.group(10, "Home", KeePassFiles.entry(1, [("Title", ""), ("Password", "")]))
        #expect(try drafts(root).isEmpty)
        #expect(try omissions(root) == [.init(1, .empty)])
    }

    @Test func oldPasswordsAreDatedByWhenTheyWereSet() throws {
        func version(_ password: String, _ time: String) -> String {
            KeePassFiles.entry(1, [("Title", "Login"), ("Password", password)], more: "<Times><LastModificationTime>\(time)</LastModificationTime></Times>")
        }
        let earlier = [version("one", "2021-01-01T00:00:00Z"), version("one", "2021-06-01T00:00:00Z"), version("two", "2022-01-01T00:00:00Z"),
                       version("{REF:P@T:Gone}", "2023-01-01T00:00:00Z"), version("three", "2024-01-01T00:00:00Z")].joined()
        let root = KeePassFiles.entry(1, [("Title", "Login"), ("Password", "now")],
                                      more: "<Times><LastModificationTime>2025-01-01T00:00:00Z</LastModificationTime></Times><History>\(earlier)</History>")
        let row = try #require(try KeePassFiles.logins(root: root).rows.first)
        #expect(row.history.map(\.password) == ["three", "two", "one"])
        #expect(row.history.last?.stamp.millis == (try millis("2021-01-01T00:00:00Z")))
        #expect(try omissions(root) == [.init(1, .oldReference)])
    }

    @Test func whatTheProgramDoesWithALoginIsListed() throws {
        let root = KeePassFiles.entry(1, [("Title", "Login"), ("Password", "pw")], more: """
        <OverrideURL>cmd://open</OverrideURL><AutoType><Enabled>True</Enabled><DefaultSequence/>\
        <Association><Window>a</Window><KeystrokeSequence>b</KeystrokeSequence></Association></AutoType>
        """)
        #expect(try Set(omissions(root).map(\.what)) == [.setting("Auto-Type"), .setting("URL override")])
    }

    @Test func timesOfBothVersionsAreRead() {
        let seconds: UInt64 = 62_135_596_800 + 1_700_000_000
        #expect(KeePassXML.seconds(Data(KeePassFiles.little(seconds, 8)).base64EncodedString()) == 1_700_000_000)
        #expect(KeePassXML.seconds("2023-11-14T22:13:20Z") == 1_700_000_000)
        #expect(KeePassXML.seconds("soon") == nil)
    }

    @Test func anExpiryDateOfAnyYearIsKeptAndOneThatCannotBeReadIsListed() throws {
        func root(_ time: String, expires: String = "True") -> String {
            KeePassFiles.entry(1, [("Title", "Login")], more: "<Times><Expires>\(expires)</Expires><ExpiryTime>\(time)</ExpiryTime></Times>")
        }
        func encoded(_ seconds: UInt64) -> String { Data(KeePassFiles.little(seconds, 8)).base64EncodedString() }
        let day: UInt64 = 86_400
        for (time, text) in [
            ("9999-12-31T23:59:59Z", "9999-12-31 23:59:59 UTC"), (encoded(3_652_059 * day - 1), "9999-12-31 23:59:59 UTC"),
            ("0001-01-01T00:00:00Z", "0001-01-01 00:00:00 UTC"), (encoded(0), "0001-01-01 00:00:00 UTC"),
            ("1500-03-01T00:00:00Z", "1500-03-01 00:00:00 UTC"), (encoded(547_538 * day), "1500-02-10 00:00:00 UTC"),
            ("1969-12-31T23:59:59Z", "1969-12-31 23:59:59 UTC"), ("2300-02-28T12:00:00Z", "2300-02-28 12:00:00 UTC"),
        ] {
            #expect(try drafts(root(time)).first?.customFields == [.init(name: "Expires", value: text)], "\(time)")
            #expect(try omissions(root(time)).isEmpty)
        }
        for time in ["soon", "", "2023-02-31T00:00:00Z", "10000-01-01T00:00:00Z", "9999-12-31T23:30:00-01:00",
                     "2147484000-01-01T00:00:00Z", "9999999999-01-01T00:00:00Z", "0000-01-01T00:00:00+00:00", encoded(3_652_059 * day), encoded(.max)] {
            #expect(try drafts(root(time)).first?.customFields == [], "\(time)")
            #expect(try omissions(root(time)) == [.init(1, .expiry)], "\(time)")
            #expect(try omissions(root(time, expires: "False")).isEmpty)
        }
    }

    /// The last that is not empty counts for the login, for references to it, and for its old passwords.
    @Test func aRepeatedFieldIsListedAndReadAlikeEverywhere() throws {
        let twice = KeePassFiles.entry(1, [("Title", "Login"), ("Password", "one"), ("Password", "two"), ("Password", ""), ("Title", "Login")],
                                       more: "<History>\(KeePassFiles.entry(1, [("Password", "two")]))</History>")
        let root = twice + KeePassFiles.entry(2, [("Title", "Other"), ("Password", "{REF:P@T:Login}")])
        let read = try KeePassFiles.logins(root: root)
        #expect(read.rows.map(\.draft.password) == ["two", "two"] && read.rows[0].history.isEmpty)
        #expect(try omissions(root) == [.init(1, .repeated("Password"))])
    }

    @Test(arguments: [
        ([("TOTP Seed", "JBSWY3DPEHPK3PXP"), ("TOTP Settings", "30;6;https://time.example")], "TOTP Settings"),
        ([("otp", "key=JBSWY3DPEHPK3PXP&amp;step=30&amp;size=6&amp;server=a")], "otp"),
        ([("otp", "otpauth://totp/a?secret=JBSWY3DPEHPK3PXP"), ("otp", "otpauth://totp/b?secret=ABCDEFGH")], "otp"),
    ]) func settingsThatTheCodeCannotHoldStay(_ fields: [(String, String)], _ kept: String) throws {
        let draft = try #require(try drafts(KeePassFiles.entry(1, [("Title", "Login")] + fields)).first)
        #expect(TOTP(draft.totpSecret) == TOTP("JBSWY3DPEHPK3PXP"))
        let value = try #require(fields.last).1.replacingOccurrences(of: "&amp;", with: "&")
        #expect(draft.customFields == [.init(name: kept, value: value, isSecret: true)])
    }
}
