import Foundation
import Testing
@testable import VaultCore

/// All data is made up. That other programs open these files is not tested here.
@Suite struct KeePassExportTests {
    private static let password = "mật-khẩu của tệp 🔑"

    private func vault(_ drafts: [CredentialDraft] = []) throws -> UnlockedVault {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func file(_ items: [Credential], password: String = password) throws -> Data {
        try KeePassExport.data(items, password: password, cost: .init(memoryKiB: 64, passes: 1, lanes: 1), CancellationFlag())
    }

    private func preview(_ data: Data, _ vault: UnlockedVault) throws -> ImportPreview {
        try KeePassFiles.open(data, password: Self.password).preview(against: vault.items)
    }

    private static let items: [CredentialDraft] = [
        CredentialDraft(title: "Ngân hàng <Á Châu> & con 🏦", urls: ["https://a.example/?q=1&r=<2>", "https://b.example", "https://c.example"],
                        username: " nguyễn.văn.ánh ", password: "p<&>\"'Đ🔐", notes: "first\r\nsecond\n\n\tthird ]]>\n",
                        totpSecret: "otpauth://totp/A:b?secret=GEZDGNBVGY3TQOJQ&algorithm=SHA256&digits=8&period=60",
                        customFields: [.init(name: "PIN", value: "12\n34", isSecret: true), .init(name: "Mã <khách>", value: "C-9 & 10")],
                        tags: ["gia đình", "work/home", "🔑"], favorite: true),
        // The same letter in its two ways: neither is changed into the other.
        CredentialDraft(title: "e\u{301} \u{E9}", username: "e\u{301}", password: "\u{E9}e\u{301}"),
        // No XML can have these as they are.
        CredentialDraft(title: "Bell \u{7}", password: "a\0b\u{1B}", notes: "\u{FFFF}\u{2028}"),
        CredentialDraft(title: "Steam", password: "p", totpSecret: "steam://GEZDGNBVGY3TQOJQ"),
        CredentialDraft(title: "Old shop", urls: ["https://old.example"], username: "ann", password: "p", archived: true),
        CredentialDraft(title: "Nhà cũ", notes: "Khoá cửa:\r\nsố 9", customFields: [.init(name: "Mã", value: "7", isSecret: true)],
                        tags: ["gia đình"], favorite: true, kind: .note),
        CredentialDraft(title: "Put away", notes: "n", kind: .note, archived: true),
        CredentialDraft(title: "Thẻ", notes: "xanh", customFields: [.init(name: "Limit", value: "100")], kind: .card,
                        card: CardDetails(holder: "NGUYỄN A", number: "4111 1111 1111 1111", expiry: "08/27", code: "032", pin: "0077")),
        CredentialDraft(title: "Typed card", kind: .card, card: CardDetails(number: "4111", expiry: "08 / 27")),
        CredentialDraft(title: "Odd card", kind: .card, card: CardDetails(number: "4112", expiry: "8/27 or later")),
        CredentialDraft(title: "Empty card", kind: .card),
    ]

    @Test func everyItemComesBackAsItWas() throws {
        let source = try vault(Self.items), other = try vault()

        let preview = try preview(file(source.items), other)
        #expect(preview.unreadable.isEmpty && preview.unusableCodes.isEmpty)
        #expect(preview.notImported(choices: [:]).isEmpty)
        other.apply(preview.batch(choices: [:]))

        let found = other.items.map(CredentialDraft.init)
        #expect(found.count == Self.items.count)
        for draft in Self.items {
            let back = try #require(found.first { $0.title.hasSameBytes(as: draft.title) }, "\(draft.title)")
            #expect(!back.differs(from: draft) && back == draft, "\(draft.title)")
            #expect(back.password.hasSameBytes(as: draft.password) && back.username.hasSameBytes(as: draft.username))
            #expect(back.notes.hasSameBytes(as: draft.notes))
        }
    }

    @Test func intoItsOwnVaultTheFileAddsNothing() throws {
        let vault = try vault(Self.items + [
            CredentialDraft(title: "Bare", password: "p", totpSecret: "gezd gnbv-gy3t qojq"),
            CredentialDraft(title: "Names", password: "p", customFields: [
                .init(name: "Password", value: "1"), .init(name: "PIN", value: "2"), .init(name: "PIN", value: "3"), .init(name: "", value: "4"),
            ]),
        ])

        let preview = try preview(file(vault.items), vault)

        #expect(preview.added.isEmpty && preview.conflicts.isEmpty && preview.completions.isEmpty)
        #expect(preview.alreadySaved.count == vault.items.count)
    }

    @Test func oldPasswordsComeBackWithTheirTimes() throws {
        let source = try vault([CredentialDraft(title: "A", username: "a", password: "first")]), other = try vault()
        let id = source.items[0].id
        for password in ["second", "third", "first"] {
            try source.update(id, to: CredentialDraft(title: "A", username: "a", password: password))
        }
        let old = source.items[0].passwordHistory
        #expect(old.count > 1)

        other.apply(try preview(file(source.items), other).batch(choices: [:]))

        let back = other.items[0].passwordHistory
        #expect(back.map(\.password) == old.map(\.password).filter { $0 != "first" })
        #expect(zip(back, old.filter { $0.password != "first" }).allSatisfy { $0.stamp.millis / 1000 == $1.stamp.millis / 1000 })
    }

    /// An entry has one value for each name, and some names have a meaning of their own.
    @Test func noCustomFieldTakesThePlaceOfAnother() throws {
        func secret(_ name: String, _ value: String) -> CustomField { .init(name: name, value: value, isSecret: true) }
        let source = try vault([CredentialDraft(
            title: "A", password: "real", totpSecret: "GEZDGNBVGY3TQOJQ",
            customFields: [secret("Password", "1"), secret("otp", "2"), secret("Note", "3"), secret("Note", "4"),
                           secret("", "5"), secret("KP2A_URL", "6"), secret("KPEX_PASSKEY_X", "7")])])

        let draft = try #require(try preview(file(source.items), vault()).added.first?.draft)

        #expect(draft.password == "real" && draft.urls.isEmpty)
        #expect(TOTP(draft.totpSecret) == TOTP("GEZDGNBVGY3TQOJQ"))
        #expect(draft.customFields.map(\.value) == ["1", "2", "3", "4", "5", "6", "7"])
        #expect(Set(draft.customFields.map(\.name)).count == 7)
    }

    @Test func onlyWhatIsInTheGroupOfTheArchiveIsPutAway() throws {
        let mark = "<CustomData><Item><Key>VaultKeep</Key><Value>login favorite</Value></Item></CustomData>"
        func entry(_ number: Int, _ title: String) -> String {
            KeePassFiles.entry(number, [("Title", title), ("Password", "p")], more: mark)
        }
        let logins = try KeePassFiles.logins(root: entry(1, "In use") + KeePassFiles.group(2, "Archive", entry(3, "Put away")
            + KeePassFiles.entry(4, [("Title", "Made elsewhere"), ("Password", "p")])) + KeePassFiles.group(5, "Work", entry(6, "Sorted")))

        let drafts = try logins.preview(against: vault().items).added.map(\.draft)

        #expect(drafts.map(\.archived) == [false, true, false, false])
        #expect(drafts.map(\.favorite) == [true, true, false, true])
        #expect(drafts.map(\.tags) == [[], [], ["Archive"], ["Work"]])
    }

    @Test func onlyItsPasswordOpensTheFile() throws {
        let data = try file(vault(Self.items).items)
        #expect(throws: KeePassFileError.wrongKey) { try KeePassFiles.open(data, password: "mat-khau") }
        // Typed in the other way.
        #expect(throws: Never.self) { try KeePassFiles.open(data, password: Self.password.decomposedStringWithCanonicalMapping) }
        var changed = data
        changed[changed.count - 60] ^= 1
        #expect(throws: KeePassFileError.damaged) { try KeePassFiles.open(changed, password: Self.password) }
    }

    /// Two files of one vault have nothing in common but what every such file begins with.
    @Test func theFileShowsNothingOfWhatIsInIt() throws {
        let items = try vault(Self.items).items
        let data = try file(items), again = try file(items)
        for text in ["Steam", "GEZDGNBV", "4111", "0077", "example", "VaultKeep", "<Entry", Self.password] {
            #expect(data.firstRange(of: Data(text.utf8)) == nil, "\(text)")
        }
        let header = 12 + 21 + 9 // The signature, the cipher and the compression.
        #expect(data.prefix(header) == again.prefix(header))
        #expect(data[(header + 5)..<(header + 37)] != again[(header + 5)..<(header + 37)])
        #expect(data.suffix(200) != again.suffix(200))
    }

    /// The file is encrypted, and the XML in it still keeps secret values apart from the rest, as KeePass programs expect.
    @Test func secretValuesAreMarked() throws {
        let contents = try KeePassFile(file(vault(Self.items).items)).contents(password: Self.password, keyFile: nil, CancellationFlag())
        let card = try #require(contents.entries.first { $0.current["Title"] == "Thẻ" }).current
        #expect(card.fields.filter(\.isProtected).map(\.key) == ["Card Number", "Security Code", "PIN"])
        let bank = try #require(contents.entries.first { $0.current["Title"].hasPrefix("Ngân") }).current
        #expect(bank.standard["Password"]?.isProtected == true && bank.standard["UserName"]?.isProtected == false)
        #expect(bank.fields.filter(\.isProtected).map(\.key) == ["otp", "PIN"])
    }

    @Test func moreThanOnePieceIsReadBack() throws {
        let drafts = (0..<60).map { CredentialDraft(title: "\($0)", password: "p", notes: String(repeating: "ghi chú \($0) ", count: 5000)) }
        let added = try preview(file(vault(drafts).items), vault()).added
        #expect(Set(added.map(\.draft.notes)) == Set(drafts.map(\.notes)))
    }

    @Test func itStopsOnceItIsCancelled() throws {
        let cancellation = CancellationFlag(), items = try vault(Self.items).items
        cancellation.cancel()
        #expect(throws: CancellationError.self) {
            try KeePassExport.data(items, password: "pw", cost: .init(memoryKiB: 64, passes: 1, lanes: 1), cancellation)
        }
    }

    /// As the app writes them, once: a phone can open it, and it is no quick guess.
    @Test func theRealCostIsOneThatVaultKeepReads() throws {
        let data = try KeePassExport.data(vault([CredentialDraft(title: "A", password: "p")]).items, password: "pw", CancellationFlag())
        #expect(throws: Never.self) { try KeePassExport.check(data, password: "pw", CancellationFlag()) }
    }
}
