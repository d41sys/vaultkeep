import Foundation
import Testing
@testable import VaultCore

/// Labels are never searched for inside a web address (S9).
@Suite struct PastedAddressTests {
    /// A server can have another page at each.
    @Test func twoSpellingsOfAnAddressAreBothPasted() throws {
        let composed = "https://a.example/caf\u{E9}", combined = "https://a.example/cafe\u{301}"
        let draft = try #require(PasteParser.parse("\(composed)\n\(combined)\n\(composed)\nuser: bob\npassword: pw").first)
        #expect(draft.urls.hasSameBytes(as: [composed, combined]))

        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                            salt: Data(repeating: 1, count: 16)))
        let saved = vault.add(CredentialDraft(title: "Cafe", urls: [composed], username: "bob", password: "pw"))
        #expect(draft.applied(to: saved).urls.hasSameBytes(as: [composed, combined]))
    }

    @Test(arguments: [
        "https://shop.example/login?id=42", "http://10.0.0.5:8443/ui?user=x&pass=y", "HTTPS://a.com/#id=1&email=me@x.com",
        "https://a.com/;user=1", "shop.example/login?id=42", "www.shop.example/login?id=42", "192.168.1.1/login?id=42",
        "10.0.0.5:8443/ui?user=x&pass=y", "localhost:3000/login?id=42", "router/login?id=42",
        "my.app:8443/login?id=42", "my_app:8443/login?id=42", "localhost:8080/app;jsessionid=1A2B?id=42",
        "localhost:8080/app;v=1?user=x&pass=y", "<https://a.com/a,b?id=42>", "<portal.example.id:8443/login>", "\"my_app:8443/x?id=42\"", "<my.app:8443>", "\"https://a.com/x;v=1?id=42\"", "my-app:3000/login?id=42", "portal.example.id:8443/login", "      router/login?id=42", "https://kibana.example/app/discover#/?_a=(index:logs,user:bob,id:42)",
    ])
    func anAddressStaysWhole(address: String) {
        let site = ["url: \(address)", "username: alice", "password: x"]
        for separator in ["\n", " "] {
            let drafts = PasteParser.parse(site.joined(separator: separator))
            #expect(drafts.count == 1 && drafts.first?.username == "alice" && drafts.first?.password == "x", "\(drafts)")
            #expect(drafts.first?.urls.count == 1 && drafts.first?.urls.first?.hasSuffix(address.trimmingCharacters(in: .whitespaces)) == true, "\(drafts)")
        }
        #expect(PasteParser.parse("url: \(address)").isEmpty)
    }

    @Test func anAddressWithoutItsLabelStaysWhole() {
        #expect(PasteParser.parse("https://shop.example/login?id=42 user: bob").map(\.username) == ["bob"])
        #expect(PasteParser.parse("shop.example/login?id=42 user: bob").map(\.username) == ["bob"])
    }

    @Test func usernamesAndPasswordsAreNoAddresses() {
        for (text, username, password) in [
            ("user=corp.local/alice;pass=pw", "corp.local/alice;", "pw"), ("pass=ab.cd/ef;user=alice", "alice", "ab.cd/ef;"),
            ("pass:ab.cd/x?9;user:alice;site:github.com", "alice;", "ab.cd/x?9;"), ("user: a.b/c?d pass: e.f/g?h", "a.b/c?d", "e.f/g?h"),
        ] {
            let drafts = PasteParser.parse(text)
            #expect(drafts.map(\.username) == [username] && drafts.map(\.password) == [password], "\(text) → \(drafts)")
        }
    }

    @Test func aLabelThatStartsInAnAddressAndEndsBehindItIsOne() {
        #expect(PasteParser.parse("url: https://a.com/user id: bob pass: pw").map(\.username) == ["bob"])
        for text in ["url: https://a.com/settings/2fa secret: JBSWY3DPEHPK3PXP user: bob pass: pw", "https://a.com/otp secret: JBSWY3DPEHPK3PXP pass: pw"] {
            #expect(PasteParser.parse(text).map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"], "\(text)")
        }
        #expect(PasteParser.parse("https://a.com/settings/2fa: JBSWY3DPEHPK3PXP user: bob pass: pw").map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"])
        #expect(PasteParser.parse("url: https://a.com/?q=1;user: me").map(\.username) == ["me"])
        #expect(PasteParser.parse("url: https://a.com/?q=1;user= me").map(\.username) == ["me"])
        #expect(PasteParser.parse("url: https://a.com/?q=1;user =me").map(\.username) == ["me"])
        #expect(PasteParser.parse("url: my.app:8443;user:me").map(\.username) == ["me"])
        #expect(PasteParser.parse("url: a.com otpauth://totp/App?secret=JBSWY3DPEHPK3PXP&digits=6;user=me").map(\.username) == ["me"])
        #expect(PasteParser.parse("pass=pw;https://a.com/x;user=bob").map(\.username) == ["bob"])
    }

    @Test func aBlankWebsiteTakesNoOtherField() {
        for text in ["user: bob url: pass: hunter2", "url: user: bob pass: hunter2", "url:user:bob pass:hunter2", "user=bob site=pass=hunter2"] {
            let drafts = PasteParser.parse(text)
            #expect(drafts.map(\.username) == ["bob"] && drafts.map(\.password) == ["hunter2"] && drafts.first?.urls == [], "\(text) → \(drafts)")
        }
        #expect(PasteParser.parse("user: bob url: \"pass: hunter2").map(\.password) == ["hunter2"])
        #expect(PasteParser.parse("user: bob pass: x url: 2fa secret: JBSWY3DPEHPK3PXP").map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"])
        #expect(PasteParser.parse("url: site: router/login?id=4 user: bob").map(\.username) == ["bob"])
        // Was read without end.
        #expect(PasteParser.parse("pass:2url:user:bob").map(\.username) == ["bob"])
    }

    @Test(arguments: ["2fa secret:", "otp secret=", "secret key:", "2fa =", "totp:"])
    func aSecretInAListIsNotTakenForAPartOfTheAddress(label: String) {
        for address in ["https://a.com", "url:https://a.com/?q=1", "a.com/x?q=1"] {
            let drafts = PasteParser.parse("\(address);user:me;\(label)JBSWY3DPEHPK3PXP")
            #expect(drafts.map(\.username) == ["me;"] && drafts.map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"], "\(drafts)")
        }
        #expect(PasteParser.parse("https://a.com;user:me;pass = pw").map(\.password) == ["pw"])
        for list in ["site: https://a.com;user:me", "site: https://a.com;user=me", "site: https://a.com/x;user:me"] {
            #expect(PasteParser.parse("\(list)\npass: pw").map(\.username) == ["me"], "\(list)")
        }
    }

    /// "https://a.com;user:me;pass:pw" is a list. Its password must not be shown as a part of the address.
    @Test(arguments: [";", ",", "|"], [":", "="])
    func aListWithoutSpacesIsRead(separator: String, equals: String) throws {
        let fields = ["url\(equals)https://a.com/?q=1", "user\(equals)alice", "pass\(equals)hunter2"]
        for order in [[0, 1, 2], [1, 0, 2], [2, 0, 1], [2, 1, 0], [0, 2, 1], [1, 2, 0]] {
            let text = order.map { fields[$0] }.joined(separator: separator)
            let draft = try #require(PasteParser.parse(text).first)
            #expect(draft.username.hasPrefix("alice") && draft.password.hasPrefix("hunter2"), "\(text) → \(draft)")
            #expect(draft.urls.count == 1 && draft.urls[0].hasPrefix("https://a.com/?q=1") && draft.urls[0].count <= 19, "\(draft.urls)")
        }
        for text in ["url\(equals)https://a.com/x\(separator)user\(equals)alice", "url\(equals) https://a.com/?q=1\(separator)user \(equals) alice"] {
            #expect(PasteParser.parse(text).map(\.username) == ["alice"], "\(text)")
        }
    }

    @Test(arguments: ["App", "Login", "Site", "Email"])
    func aLabelWordInALinkIsNoLabel(name: String) {
        let link = "otpauth://totp/\(name):alice?secret=JBSWY3DPEHPK3PXP&issuer=\(name)"
        #expect(PasteParser.parse("2fa: \(link)") == [CredentialDraft(totpSecret: link)])
        #expect(PasteParser.parse("GitHub 2fa: \(link) user: bob pass: pw")
            == [CredentialDraft(title: "GitHub", username: "bob", password: "pw", totpSecret: link)])
        let list = PasteParser.parse("user:bob;2fa:\(link);pass:pw")
        #expect(list.first?.username == "bob;" && list.first?.password == "pw")
    }
}

@Suite struct OneTimeCodeSecretTests {
    private static let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ" // "12345678901234567890"

    private func uri(_ query: String) -> String { "otpauth://totp/X:me?secret=\(Self.seed)\(query)" }

    /// RFC 6238 appendix B, T = 59 s, with each algorithm's own seed.
    @Test(arguments: [
        ("SHA1", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", "94287082"),
        ("sha-1", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", "94287082"),
        ("SHA256", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA", "46119246"),
        ("SHA-256", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA", "46119246"),
        ("sha512", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA",
         "90693936"),
        ("SHA-512", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA",
         "90693936"),
    ])
    func computesEverySupportedAlgorithm(algorithm: String, seed: String, expected: String) throws {
        let totp = try #require(TOTP("otpauth://totp/X:me?secret=\(seed)&digits=8&algorithm=\(algorithm)"))
        #expect(totp.code(at: Date(timeIntervalSince1970: 59)) == expected)
    }

    @Test(arguments: [6, 7, 8, 9, 10])
    func computesEverySupportedDigitCount(digits: Int) throws {
        let totp = try #require(TOTP(uri("&digits=\(digits)")))
        #expect(totp.code(at: Date(timeIntervalSince1970: 59)).count == digits)
    }

    @Test(arguments: [
        "&algorithm=MD5", "&algorithm=SHA384", "&algorithm=",
        "&digits=5", "&digits=11", "&digits=eight", "&digits=",
        "&period=0", "&period=60s",
    ])
    func refusesWhatItCannotCompute(parameter: String) {
        #expect(TOTP(uri(parameter)) == nil)
    }

    @Test(arguments: [
        "otpauth://totp/X:me?secret=&issuer=X", "otpauth://totp/X:me?secret====", "otpauth://totp/X:me?secret=A",
        "steam://", "steam://A",
    ])
    func refusesALinkWithoutASecret(link: String) {
        #expect(TOTP(link) == nil)
    }

    /// A refused link never pushes out a secret that works, and neither of the two is lost.
    @Test(arguments: [
        "{refused}\n{usable}", "{usable}\n{refused}", "{refused}\n2fa: JBSWY3DPEHPK3PXP\n{usable}",
        "user: alice\npass: pw\n{refused}\n\n2fa: JBSWY3DPEHPK3PXP", "user: alice\npass: pw\n2fa: JBSWY3DPEHPK3PXP\n\n{refused}",
    ])
    func pasteKeepsBothARefusedLinkAndAUsableOne(template: String) throws {
        let refused = "otpauth://hotp/?secret=\(Self.seed)&counter=1"
        let usable = "otpauth://totp/?secret=JBSWY3DPEHPK3PXP"
        let text = template.replacingOccurrences(of: "{refused}", with: refused)
            .replacingOccurrences(of: "{usable}", with: usable)
        let draft = try #require(PasteParser.parse(text.hasPrefix("user") ? text : "user: alice\n" + text).first)
        let secret = try #require(TOTP(draft.totpSecret))
        #expect(secret == TOTP(usable))
        #expect(unused(draft) == [refused])
        #expect(draft.notes.isEmpty, "notes are shown in clear")
    }

    /// Secrets that did not fit into the one-time-code field.
    private func unused(_ draft: CredentialDraft) -> [String] {
        draft.customFields.filter(\.isSecret).map(\.value)
    }

    /// A refused link names an account too, but that must not turn its block into a second login or rename this one.
    @Test func aRefusedLinksAccountNameChangesNothingElseInThePaste() throws {
        let link = "otpauth://hotp/GitHub:alice?secret=\(Self.seed)&counter=1"
        let apart = PasteParser.parse("user: alice\npass: pw\n\n\(link)\n\n2fa: JBSWY3DPEHPK3PXP")
        #expect(apart.map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"])
        #expect(apart.first.map(unused) == [link])

        let above = try #require(PasteParser.parse("\(link)\nuser: bob\ntitle: Work\npass: pw").first)
        #expect(above.username == "bob" && above.title == "Work")
    }

    @Test func severalPastedLoginsKeepARefusedLinkStandingAlone() {
        let link = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"
        let drafts = PasteParser.parse("user: a\npass: 1\n\nuser: b\npass: 2\n\n\(link)")
        #expect(drafts.map(\.username) == ["a", "b", "alice"])
        #expect(drafts.map(\.title) == ["", "", "GitHub"])
        #expect(drafts.last?.totpSecret == link)
    }

    @Test func severalPastedLoginsKeepASecretStandingAlone() {
        let drafts = PasteParser.parse("user: a\npass: 1\n\nuser: b\npass: 2\n\n2fa: JBSWY3DPEHPK3PXP")
        #expect(drafts.map(\.totpSecret) == ["", "", "JBSWY3DPEHPK3PXP"])
    }

    /// It must not end up in someone else's login.
    @Test(arguments: [
        "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP", "user: alice\npass: pw",
        "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP&digits=5", "title: GitHub\nuser: bob\npass: pw",
    ])
    func aRefusedLinkOfAnotherAccountGetsItsOwnLogin(first: String) {
        let link = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5"
        for text in ["\(first)\n\n\(link)", "\(link)\n\n\(first)", "\(first)\n\n2fa: \(link)"] {
            let drafts = PasteParser.parse(text)
            #expect(drafts.count == 2)
            let own = drafts.first { $0.totpSecret == link }
            #expect(own?.username == "bob" && own?.title == "AWS" && own?.password == "")
            #expect(drafts.allSatisfy { unused($0).isEmpty && $0.notes.isEmpty })
        }
    }

    @Test func aRefusedLinkOfTheSameAccountStaysWithItsLogin() {
        let link = "otpauth://totp/GitHub:%20Alice?secret=\(Self.seed)&algorithm=MD5"
        for heading in ["", "GitHub 2FA\n", "My codes\n"] {
            let drafts = PasteParser.parse("https://github.com\nuser: alice\npass: pw\n\n\(heading)\(link)")
            #expect(drafts.map(\.totpSecret) == [link])
            #expect(drafts.first?.password == "pw" && drafts.first?.title == "github.com")
        }
    }

    @Test func aRefusedLinkUnderAHeadingKeepsBothNames() {
        let link = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5"
        let drafts = PasteParser.parse("user: alice\npass: pw\n\nWork codes\n\(link)")
        #expect(drafts.map(\.username) == ["alice", "bob"])
        #expect(drafts.last?.title == "Work codes")
    }

    /// The heading is all there is to tell whose link it is.
    @Test func aHeadingNamesALinkThatNamesNoSite() {
        let link = "otpauth://totp/alice?secret=\(Self.seed)&algorithm=MD5"
        let login = "title: GitHub\nuser: alice\npass: pw"
        #expect(PasteParser.parse("\(login)\n\nAWS\n\(link)").map(\.title) == ["GitHub", "AWS"])
        #expect(PasteParser.parse("\(login)\n\nGitHub\n\(link)").map(\.totpSecret) == [link])
    }

    /// Without any login in the paste.
    @Test func aRefusedLinkUnderAHeadingAloneIsKept() {
        let link = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5"
        for heading in ["Work codes", "title: Amazon", "https://console.amazon.com"] {
            for line in [link, "2fa: \(link)"] {
                let alone = PasteParser.parse("\(heading)\n\(line)")
                #expect(alone.map(\.totpSecret) == [link] && alone.first?.username == "bob")
                let again = PasteParser.parse("\(heading)\n\(line)\n\nAmazon\notpauth://totp/AWS:bob?secret=JBSWY3DPEHPK3PXP&digits=5")
                #expect(again.count == 1, "the same account twice")
            }
        }
    }

    @Test func aWorkingSecretDoesNotTakeTheNamesOfARefusedLink() {
        let link = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5"
        let apart = PasteParser.parse("GitHub\n2fa: JBSWY3DPEHPK3PXP\n\n\(link)")
        #expect(Set(apart.map { "\($0.title)/\($0.username)/\($0.totpSecret)" }) == ["GitHub//JBSWY3DPEHPK3PXP", "AWS/bob/\(link)"])

        let unnamed = PasteParser.parse("2fa: JBSWY3DPEHPK3PXP\n\n\(link)")
        #expect(unnamed.map(\.username) == [""] && unnamed.first.map(unused) == [link])
    }

    @Test func theAccountOfARefusedLinkIsNoTitle() {
        let link = "otpauth://totp/GitHub:alice?secret=\(Self.seed)&algorithm=MD5"
        #expect(PasteParser.parse("Alice\nhunter2\n\(link)")
            == [CredentialDraft(title: "GitHub", username: "Alice", password: "hunter2", totpSecret: link)])
        for gap in ["\n", "\n\n"] {
            let drafts = PasteParser.parse("alice\nhunter2\n\(link)\(gap)2fa: JBSWY3DPEHPK3PXP")
            #expect(drafts.map { [$0.title, $0.username, $0.password, $0.totpSecret] } == [["GitHub", "alice", "hunter2", "JBSWY3DPEHPK3PXP"]])
            #expect(drafts.first.map(unused) == [link])
        }
    }

    @Test func aLoginWithOnlyAPasswordTakesTheNamesOfTheLinkBelow() {
        let link = "otpauth://totp/GitHub:alice?secret=\(Self.seed)&algorithm=MD5"
        #expect(PasteParser.parse("pass: pw\n\n\(link)")
            == [CredentialDraft(title: "GitHub", username: "alice", password: "pw", totpSecret: link)])
    }

    @Test func aLinkThatCannotBeReadIsStillASecret() {
        let link = "otpauth://totp:alice?secret=\(Self.seed)"
        #expect(PasteParser.parse("user: alice\npass: pw\n\(link)")
            == [CredentialDraft(username: "alice", password: "pw", totpSecret: link)])
        #expect(PasteParser.parse("user: alice\n\(link)") == [CredentialDraft(username: "alice", totpSecret: link)])
    }

    @Test func aLinkFromTheSourceOfAWebPageKeepsItsParameters() throws {
        let link = "otpauth://totp/me?secret=\(Self.seed)&algorithm=SHA256&digits=8&issuer=GitHub"
        let escaped = link.replacingOccurrences(of: "&", with: "&amp;")
        #expect(try #require(TOTP(escaped)) == TOTP(link))
        #expect(PasteParser.parse(escaped) == [CredentialDraft(title: "GitHub", username: "me", totpSecret: escaped)])
        #expect(TOTP(escaped.replacingOccurrences(of: "SHA256", with: "MD5")) == nil)
    }

    @Test(arguments: ["link", "site", "url", "note", "title", "2fa"])
    func aOneTimeCodeLinkBehindAnyLabelIsASecret(label: String) {
        for query in ["", "&algorithm=MD5"] {
            let link = uri(query)
            let drafts = PasteParser.parse("user: alice\npass: pw\n\(label): \(link)")
            #expect(drafts == [CredentialDraft(username: "alice", password: "pw", totpSecret: link)])
        }
    }

    /// The words must not become a part of the key.
    @Test(arguments: ["old phone", "recovery 1111-2222 3333-4444"])
    func aNoteThatStartsWithALinkStaysAsItIsWritten(words: String) {
        for query in ["", "&issuer=GitHub", "&algorithm=MD5"] {
            let note = "\(uri(query)) \(words)"
            #expect(PasteParser.parse("user: alice\npass: pw\nnote: \(note)")
                == [CredentialDraft(username: "alice", password: "pw", notes: note)])
        }
    }

    /// The link tells the account, so the lines beside it are the site and the password, as with a link that works.
    @Test func linesBesideARefusedLinkAreNotTakenForItsUsername() {
        let link = "otpauth://totp/GitHub:%20alice?secret=\(Self.seed)&algorithm=MD5"
        for text in ["GitHub\nhunter2\n\(link)", "hunter2\n\(link)", "\(link)\nhunter2"] {
            #expect(PasteParser.parse(text)
                == [CredentialDraft(title: "GitHub", username: "alice", password: "hunter2", totpSecret: link)])
        }
        let unnamed = "otpauth://totp/?secret=\(Self.seed)&digits=5"
        #expect(PasteParser.parse("\(unnamed)\nhunter2") == [CredentialDraft(password: "hunter2", totpSecret: unnamed)])
        #expect(PasteParser.parse("AWS\n\(unnamed)") == [CredentialDraft(title: "AWS", totpSecret: unnamed)])
        #expect(PasteParser.parse("note: \(uri(""))\nhunter2") == [CredentialDraft(password: "hunter2", totpSecret: uri(""))])
        #expect(PasteParser.parse("Codes\n\(link)") == [CredentialDraft(title: "Codes", username: "alice", totpSecret: link)])
        #expect(PasteParser.parse("Codes\n\n\(link)") == [CredentialDraft(title: "Codes", username: "alice", totpSecret: link)])
    }

    /// Every paste of up to four of these lines.
    @Test func noArrangementOfLinesLosesOrShowsASecret() {
        let usable = "otpauth://totp/GitHub:alice?secret=JBSWY3DPEHPK3PXP", key = "MFRGGZDFMZTWQ2LK"
        let refused = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5", other = "otpauth://hotp/alice?secret=GEZDGNBVGY3TQOJQ"
        let lines = ["", "user: alice", "pass: pw", "Work codes", "https://github.com", usable, "2fa: \(key)", refused, "site: \(other)"]
        var pastes: [[Int]] = [[]]
        var lost: [String] = [], shown: [String] = [], misnamed: [String] = []
        for _ in 1...4 {
            pastes = pastes.flatMap { paste in lines.indices.map { paste + [$0] } }
            for paste in pastes where paste.last != 0 && paste.contains(where: { $0 >= 5 }) {
                let text = paste.map { lines[$0] }.joined(separator: "\n")
                let drafts = PasteParser.parse(text)
                let kept = drafts.flatMap { [$0.totpSecret] + unused($0) }
                for secret in [usable, key, refused, other] where text.contains(secret) && !kept.contains(secret) { lost.append(text) }
                for draft in drafts {
                    let clear = ([draft.title, draft.username, draft.password, draft.notes] + draft.urls).joined(separator: "\n")
                    if clear.contains("secret=") || clear.contains(key) { shown.append(text) }
                    if draft.username == "bob", draft.totpSecret != refused { misnamed.append(text) }
                }
            }
        }
        #expect(lost.isEmpty, "\(lost.count) pastes, such as: \(lost.first ?? "")")
        #expect(shown.isEmpty, "\(shown.count) pastes, such as: \(shown.first ?? "")")
        #expect(misnamed.isEmpty, "\(misnamed.count) pastes, such as: \(misnamed.first ?? "")")
    }

    @Test func everySecretOfALaterBlockIsKept() {
        let secrets = ["JBSWY3DPEHPK3PXP", "GEZDGNBVGY3TQOJQ", "otpauth://totp/?secret=\(Self.seed)&digits=5"]
        let drafts = PasteParser.parse("user: alice\npass: pw\n\n" + secrets.map { "2fa: \($0)" }.joined(separator: "\n"))
        #expect(drafts.map(\.totpSecret) == [secrets[0]])
        #expect(drafts.first.map(unused) == Array(secrets[1...]))
        #expect(drafts.first?.customFields.map(\.name) == ["Unused one-time code secret", "Unused one-time code secret 2"])
    }

    @Test func aFieldIsAddedOnceAndUnderANameOfItsOwn() {
        var draft = CredentialDraft(customFields: [CustomField(name: "PIN", value: "1")])
        for value in ["1", "2", "3", "2"] { draft.add(CustomField(name: "PIN", value: value)) }
        #expect(draft.customFields.map(\.name) == ["PIN", "PIN 2", "PIN 3"])
        #expect(draft.customFields.map(\.value) == ["1", "2", "3"])
        draft.add(CustomField(name: "PIN", value: "1", isSecret: true))
        #expect(draft.customFields.last == CustomField(name: "PIN 4", value: "1", isSecret: true))
        var account = CredentialDraft(customFields: [CustomField(name: "Account number", value: "123")])
        account.add(CustomField(name: "Account", value: "123"))
        #expect(account.customFields.map(\.name) == ["Account number", "Account"])
    }

    @Test func aWorkingKeyBesideARefusedLinkStaysWithTheLogin() {
        let link = "otpauth://totp/AWS:bob?secret=\(Self.seed)&algorithm=MD5"
        for block in ["2fa: JBSWY3DPEHPK3PXP\n\(link)", "\(link)\n2fa: JBSWY3DPEHPK3PXP"] {
            let drafts = PasteParser.parse("user: alice\npass: pw\n\n\(block)")
            #expect(drafts.map(\.username) == ["alice"] && drafts.first?.totpSecret == "JBSWY3DPEHPK3PXP")
            #expect(drafts.first.map(unused) == [link])
        }
    }

    /// The on-device model gets a chance at such text, whatever the links in the paste are called.
    @Test func textTheRulesFindNoLoginInIsReported() {
        let links = "otpauth://totp/GitHub:alice?secret=\(Self.seed)&algorithm=MD5\n\notpauth://totp/AWS:bob?secret=\(Self.seed)&digits=5"
        func isUnread(_ text: String) -> Bool { PasteParser.parseNotingUnreadText(text).isUnread }
        #expect(isUnread("My mail login is carol and the password is hunter2\n\n\(links)"))
        #expect(!isUnread(links))
        #expect(!isUnread("otpauth://totp/My Site:alice?secret=\(Self.seed)&algorithm=MD5"))
        #expect(!isUnread("user: carol\npass: hunter2\nnote: old\n\n\(links)"))
        #expect(!isUnread("a:b\nc:d"))
        // The rules place all of these words, but in the wrong fields.
        #expect(isUnread("Website: example portal, login is carol and password is hunter2"))
        #expect(isUnread("Authenticator: Google, login carol, password hunter2"))
        #expect(isUnread("2fa: \(Self.seed)"))
        // Words on the line of a link.
        #expect(isUnread("otpauth://totp/GitHub:alice?secret=\(Self.seed), login carol, password hunter2"))
        #expect(isUnread("otpauth://totp/GitHub:alice?secret=\(Self.seed)&algorithm=MD5 login carol"))
        #expect(!isUnread(""))
    }

    @Test func aSecondUsableSecretOfALoginIsKept() {
        let second = "GEZDGNBVGY3TQOJQ"
        for gap in ["\n", "\n\n"] {
            let drafts = PasteParser.parse("user: alice\npass: pw\n2fa: JBSWY3DPEHPK3PXP\(gap)2fa: \(second)")
            #expect(drafts.map(\.totpSecret) == ["JBSWY3DPEHPK3PXP"])
            #expect(drafts.first.map(unused) == [second])
        }
        let same = PasteParser.parse("user: a\npass: b\n2fa: JBSWY3DPEHPK3PXP\n2fa: jbsw y3dp ehpk 3pxp")
        #expect(same.first.map(unused) == [])
    }

    /// The secret stays where the user can see that it is refused, instead of turning into a password or a note.
    @Test func pasteKeepsARefusedLinkAsTheOneTimeCodeSecret() throws {
        let link = uri("&algorithm=MD5")
        let drafts = PasteParser.parse("user: alice\n\(link)")
        #expect(drafts.map(\.totpSecret) == [link])
        #expect(drafts.first?.password == "" && drafts.first?.notes == "")
    }
}

@Suite struct DraftCleanupTests {
    /// The CSV export writes one tag or website per line.
    @Test func aTagOrWebsiteOfSeveralLinesBecomesSeveral() throws {
        let draft = CredentialDraft(title: "A", urls: ["a.example\nb.example", "c.example\r\nd.example"],
                                    tags: ["work\nhome", "work"])
        let cleaned = try draft.cleaned()
        #expect(cleaned.urls == ["a.example", "b.example", "c.example", "d.example"])
        #expect(cleaned.tags == ["work", "home"])
    }

    @Test func trimsEverythingButThePasswordAndDropsBlanks() throws {
        let draft = CredentialDraft(title: "  GitHub \n", urls: [" github.com ", "  "], username: " alice ",
                                    password: "  pass word \n", notes: " note ", totpSecret: " JBSWY3DPEHPK3PXP ",
                                    customFields: [CustomField(name: " ", value: ""), CustomField(name: "pin", value: " 1 ")],
                                    tags: [" work ", "work", " "])
        let cleaned = try draft.cleaned()
        #expect(cleaned.title == "GitHub")
        #expect(cleaned.urls == ["github.com"])
        #expect(cleaned.username == "alice")
        #expect(cleaned.password == "  pass word \n")
        #expect(cleaned.notes == " note ")
        #expect(cleaned.totpSecret == "JBSWY3DPEHPK3PXP")
        #expect(cleaned.customFields.map(\.value) == [" 1 "])
        #expect(cleaned.tags == ["work"])
    }

    /// A login saved before such links were refused must still take a new password.
    @Test func aRefusedSecretTheLoginAlreadyHasDoesNotBlockOtherEdits() throws {
        let link = "otpauth://totp/X?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"
        let draft = CredentialDraft(title: "X", password: "new", totpSecret: link)

        #expect(try draft.cleaned(savedSecret: link).password == "new")
        #expect(throws: DraftError.invalidTOTP) { try draft.cleaned(savedSecret: "JBSWY3DPEHPK3PXP") }
        #expect(throws: DraftError.invalidTOTP) { try draft.cleaned() }
    }

    @Test func titlesAnUntitledLoginAfterItsWebsite() throws {
        #expect(try CredentialDraft(urls: ["https://github.com/login"]).cleaned().title == "github.com")
    }

    @Test func refusesAnEmptyLoginAndAnUnusableOneTimeCodeSecret() {
        #expect(throws: DraftError.empty) { try CredentialDraft(notes: "only a note").cleaned() }
        #expect(throws: DraftError.invalidTOTP) {
            try CredentialDraft(title: "X", totpSecret: "otpauth://totp/X?secret=JBSWY3DPEHPK3PXP&algorithm=MD5").cleaned()
        }
    }
}

@Suite struct UpdatingASavedCodeTests {
    private static let saved = "JBSWY3DPEHPK3PXP"
    private static let other = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    /// What "Update existing" saves when `code` is pasted for a login that has `secret`.
    private func update(_ secret: String, pasting code: String) throws -> CredentialDraft {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let login = vault.add(CredentialDraft(title: "GitHub", username: "alice", password: "old", totpSecret: secret))
        let pasted = try #require(PasteParser.parse("GitHub\nuser: alice\npass: newpw\n2fa: \(code)").first)
        #expect(vault.duplicates(of: pasted).map(\.id) == [login.id])
        return try pasted.cleaned(savedSecret: secret).pasted(over: login)
    }

    private func secretFields(_ draft: CredentialDraft) -> [String] {
        draft.customFields.filter(\.isSecret).map(\.value)
    }

    @Test(arguments: ["enabled", "yes", other])
    func aSavedCodeStaysAndThePastedValueIsKeptAsASecretField(code: String) throws {
        let updated = try update(Self.saved, pasting: code)
        #expect(updated.totpSecret == Self.saved)
        #expect(secretFields(updated) == [code])
        #expect(updated.password == "newpw")
    }

    @Test(arguments: [saved, "jbswy3dpehpk3pxp", "otpauth://totp/GitHub:alice?secret=" + saved])
    func theSameCodeWrittenAnotherWayAddsNothing(code: String) throws {
        let updated = try update(Self.saved, pasting: code)
        #expect(updated.totpSecret == Self.saved)
        #expect(updated.customFields.isEmpty)
    }

    @Test(arguments: ["enabled", "yes", "Google", "GoogleAuthenticator", "authenticator app", "google authenticator"])
    func aWordThatHappensToBeBase32DoesNotBecomeACode(word: String) throws {
        let updated = try update("", pasting: word)
        #expect(updated.totpSecret.isEmpty)
        #expect(secretFields(updated) == [word.replacingOccurrences(of: " ", with: "")])
    }

    @Test func aNewLoginTakesAPastedCodeButNoWord() {
        for code in [Self.other, Self.saved, "otpauth://totp/X?secret=ABCDEFGH", ""] {
            let new = CredentialDraft(title: "GitHub", totpSecret: code).pastedAsNew()
            #expect(new.totpSecret == code)
            #expect(new.customFields.isEmpty)
        }
        let new = CredentialDraft(title: "GitHub", totpSecret: "enabled").pastedAsNew()
        #expect(new.totpSecret.isEmpty)
        #expect(secretFields(new) == ["enabled"])
    }

    /// Some services give out secrets that are short or have no digit.
    @Test func aWordTheUserConfirmedBecomesTheCode() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let login = vault.add(CredentialDraft(title: "GitHub", username: "alice", password: "old"))
        var pasted = CredentialDraft(title: "GitHub", username: "alice", password: "new", totpSecret: "ABCDEFGHABCDEFGH")
        pasted.isCodeConfirmed = true

        for saved in [try pasted.cleaned().pastedAsNew(), try pasted.cleaned().pasted(over: login)] {
            #expect(saved.totpSecret == "ABCDEFGHABCDEFGH")
            #expect(saved.customFields.isEmpty)
            #expect(!saved.isCodeConfirmed)
        }
    }

    @Test func aConfirmedWordDoesNotReplaceASavedCode() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let login = vault.add(CredentialDraft(title: "GitHub", username: "alice", password: "old", totpSecret: Self.saved))
        var pasted = CredentialDraft(title: "GitHub", username: "alice", totpSecret: "ABCDEFGHABCDEFGH")
        pasted.isCodeConfirmed = true

        let updated = pasted.pasted(over: login)

        #expect(updated.totpSecret == Self.saved)
        #expect(secretFields(updated) == ["ABCDEFGHABCDEFGH"])
    }

    /// Without a title or a website only the values tell, and those do not depend on who confirmed the code.
    @Test func aConfirmedCodePastedAgainIsNoNewLogin() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        var pasted = CredentialDraft(username: "alice", password: "pw", totpSecret: "ABCDEFGHABCDEFGH")
        pasted.isCodeConfirmed = true
        #expect(vault.newLogins(among: [pasted, pasted]) == [0])

        vault.add(try pasted.cleaned().pastedAsNew())

        #expect(vault.newLogins(among: [pasted]).isEmpty)
    }

    /// Without a title or a website only the values tell that it is there already.
    @Test func theSameTextPastedAgainIsNoNewLogin() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let pasted = CredentialDraft(username: "alice", password: "pw", totpSecret: "enabled")
        #expect(vault.newLogins(among: [pasted, pasted]) == [0])

        let login = vault.add(try pasted.cleaned().pastedAsNew())

        #expect(vault.newLogins(among: [pasted]).isEmpty)
        #expect(vault.duplicates(ofPasted: pasted).map(\.id) == [login.id])
    }

    /// Without a title or a website only the values tell, and the choice changes where the code is among them.
    @Test(arguments: [false, true])
    func aLoginIsFoundAgainWhateverWasChosenForItsCode(wasConfirmed: Bool) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        var before = CredentialDraft(username: "alice", password: "pw", totpSecret: "ABCDEFGHABCDEFGH")
        before.isCodeConfirmed = wasConfirmed
        var now = before
        now.isCodeConfirmed = !wasConfirmed
        #expect(vault.newLogins(among: [before, now]) == [0])

        let login = vault.add(try before.cleaned().pastedAsNew())

        #expect(vault.duplicates(ofPasted: now).map(\.id) == [login.id])
        #expect(vault.newLogins(among: [now]).isEmpty)

        try vault.update(login.id, to: now.pasted(over: login))

        #expect(vault[login.id]?.totpSecret.value == "ABCDEFGHABCDEFGH")
        for draft in [before, now] {
            #expect(vault.duplicates(ofPasted: draft).map(\.id) == [login.id])
            #expect(vault.newLogins(among: [draft]).isEmpty)
        }

        now.password = "another"
        #expect(vault.duplicates(ofPasted: now).isEmpty)
        #expect(vault.newLogins(among: [now]) == [0])
    }

    /// A column of a file that is imported as codes holds codes, also short ones, as for a login the import adds.
    @Test(arguments: ["ABCDEFGH", "abcdefghabcdefgh"])
    func anImportedCodeIsTakenByALoginWithoutOne(code: String) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let login = vault.add(CredentialDraft(title: "GitHub", username: "alice", password: "old"))

        var batch = LoginBatch()
        var filled = FilledLogin(login)
        filled.take(.init(number: 1, draft: CredentialDraft(totpSecret: code)))
        batch.updated = [.init(id: login.id, draft: filled.draft)]
        vault.apply(batch)

        #expect(vault[login.id]?.totpSecret.value == code)
    }

    @Test(arguments: [other, saved, "otpauth://totp/X?secret=ABCDEFGH"])
    func aLoginWithoutACodeTakesThePastedOne(code: String) throws {
        let updated = try update("", pasting: code)
        #expect(updated.totpSecret == code)
        #expect(updated.customFields.isEmpty)
    }
}

/// What is stored keeps its spaces, as a website gets the bytes. It is still the same account.
@Suite struct UsernameWithSpacesTests {
    private func vault(urls: [String] = ["https://mail.com"], title: String = "Mail") throws -> (UnlockedVault, Credential) {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        return (vault, vault.add(CredentialDraft(title: title, urls: urls, username: "Bob ", password: "old")))
    }

    @Test(arguments: ["Bob ", "bob", " BOB"])
    func aLoginStoredWithSpacesIsFoundAsADuplicate(username: String) throws {
        let (vault, login) = try vault()
        let draft = CredentialDraft(urls: ["https://mail.com"], username: username, password: "new")

        #expect(vault.duplicates(of: draft).map(\.id) == [login.id])
        #expect(vault.newLogins(among: [draft]).isEmpty)
        #expect(vault[login.id]?.username.value == "Bob ")
    }

    /// An update goes to the first one, so that must be the login with this very username.
    @Test(arguments: ["bob", "bob ", "Bob"])
    func theLoginWithThisVeryUsernameComesFirst(username: String) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for user in ["bob ", "Bob", "bob"] {
            vault.add(CredentialDraft(title: "Mail", urls: ["https://mail.com"], username: user, password: "old"))
        }

        let found = vault.duplicates(of: CredentialDraft(urls: ["https://mail.com"], username: username, password: "new"))

        #expect(found.first?.username.value == username)
        #expect(found.count == 3)
    }

    /// Spaces are more often a slip than a different case is.
    @Test func withoutThisVeryUsernameTheSameCaseComesFirst() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for user in ["Bob", "bob "] {
            vault.add(CredentialDraft(title: "Mail", urls: ["https://mail.com"], username: user, password: "old"))
        }

        let found = vault.duplicates(of: CredentialDraft(urls: ["https://mail.com"], username: "bob", password: "new"))

        #expect(found.map(\.username.value) == ["bob ", "Bob"])
    }

    @Test func twoDraftsThatDifferInSpacesAreOneNewLogin() throws {
        let (vault, _) = try vault()
        let drafts = ["carol", "carol "].map { CredentialDraft(urls: ["https://mail.com"], username: $0, password: "pw") }

        #expect(vault.newLogins(among: drafts) == [0])
    }

    /// Without a title or a website only the values tell it.
    @Test func aBareLoginStoredWithSpacesIsFoundByItsValues() throws {
        let (vault, login) = try vault(urls: [], title: "")

        for username in ["Bob ", "bob"] {
            let draft = CredentialDraft(username: username, password: "old")
            #expect(vault.duplicates(of: draft).map(\.id) == [login.id])
            #expect(vault.newLogins(among: [draft]).isEmpty)
        }
        #expect(vault.duplicates(of: CredentialDraft(username: "bob", password: "other")).isEmpty)
    }

    @Test func twoBareDraftsThatDifferInCaseAndSpacesAreOneNewLogin() throws {
        let (vault, _) = try vault()
        let drafts = ["Carol", "carol "].map { CredentialDraft(username: $0, password: "pw") }

        #expect(vault.newLogins(among: drafts) == [0])
    }

    @Test func aBackupOfALoginStoredWithSpacesIsStillHad() throws {
        let (vault, _) = try vault()
        let other = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        other.add(CredentialDraft(title: "Mail", urls: ["https://mail.com"], username: "bob", password: "old"))

        #expect(vault.stillHas(other.credentials) == Set(other.credentials.map(\.id)))
    }

    @Test func aLoginStoredWithSpacesIsNamedByItsUsername() throws {
        let (vault, login) = try vault()

        #expect(try vault.credentials.login(LoginName("Mail", username: "bob")).id == login.id)
    }

    @Test func updatingFromPastedTextDoesNotTrimTheStoredUsername() throws {
        let (_, login) = try vault()

        #expect(CredentialDraft(username: "Bob", password: "new").pasted(over: login).username == "Bob ")
        #expect(CredentialDraft(username: "robert", password: "new").pasted(over: login).username == "robert")
    }

    @Test func anImportedRowConflictsWithALoginStoredWithSpaces() throws {
        let (vault, login) = try vault()
        let preview = try LoginImport(Data("name,url,username,password,note\nMail,https://mail.com,bob,new,\n".utf8))
            .preview(against: vault.credentials)

        #expect(preview.conflicts.map(\.existing.id) == [login.id])
    }
}

@Suite struct TextSearchTests {
    private struct Case: Decodable {
        let query, title, username: String
        let matches: Bool

        /// Also read by the tests of the Chrome extension, whose popup searches in its own code.
        static func all() throws -> [Case] {
            let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "search-cases.json")
            return try JSONDecoder().decode([Case].self, from: Data(contentsOf: file))
        }
    }

    @Test func findsEveryWordWhateverTheAccentsAsTheChromePopupDoes() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        for c in try Case.all() {
            let login = vault.add(CredentialDraft(title: c.title, username: c.username))
            #expect(login.matches(c.query) == c.matches, "“\(c.query)” in “\(c.title)”, “\(c.username)”")
        }
    }

    @Test func eachWordMayBeInAnotherField() throws {
        #expect(try login().matches("work alice github.com"))
        #expect(try !login().matches("work alice hunter2"))
    }

    private func login() throws -> Credential {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        return vault.add(CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "Alice",
                                         password: "hunter2", notes: "recovery", tags: ["Work"]))
    }

    @Test(arguments: ["", "  ", "git", "ALICE", ".com", " work "])
    func findsTitleUsernameWebsiteAndTagWhateverTheCase(query: String) throws {
        #expect(try login().matches(query))
    }

    @Test(arguments: [
        ("tag:work", "GitHub, Shop"), ("TAG:WÓRK", "GitHub, Shop"), ("tag:work -site:github", "Shop"),
        ("user:ada", "Shop, Visa"), ("title:hub", "GitHub"), ("title:work", "Work diary"), ("site:shop", "Shop"),
        ("kind:card", "Visa"), ("kind:notes", "Work diary"), ("kind:l work", "GitHub, Shop"),
        ("is:favorite", "GitHub"), ("is:fav", "GitHub"), ("-is:favorite tag:work", "Shop"),
        ("is:archived", "Old"), ("has:code", "Shop"), ("has:note", "GitHub, Work diary"),
        ("-work", "Visa, Old"), ("-kind:login -kind:card", "Work diary"),
        ("tag:\"side job\"", "Shop"), ("tag:\"side jo", "Shop"), ("\"ada lovelace\"", "Visa"),
        ("\"lovelace ada\"", ""), ("lovelace ada", "Visa"), ("-\"ada lovelace\" ada", "Shop"),
        // Nothing to look for yet.
        ("tag:", "GitHub, Shop, Work diary, Visa, Old"), ("-tag: visa", "Visa"),
        // Ordinary words.
        ("https://git", "GitHub"), ("note:", "Work diary"), ("is:late", "Work diary"), ("-", "Shop"), ("e-shop", "Shop"),
        ("27\"", "Work diary"),
    ])
    func termsFindByField(search: String, titles: String) throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        var github = CredentialDraft(title: "GitHub", urls: ["https://github.com"], username: "alice", password: "p",
                                     notes: "recovery", tags: ["Work"])
        github.favorite = true
        var shop = CredentialDraft(title: "Shop", urls: ["https://e-shop.example"], username: "ada", password: "p",
                                   notes: " \n", tags: ["work", "side  job"])
        shop.totpSecret = "JBSWY3DPEHPK3PXP"
        var note = CredentialDraft(title: "Work diary", notes: "note: the 27\" screen is:late")
        note.kind = .note
        var card = CredentialDraft(title: "Visa")
        card.kind = .card
        card.card.holder = "Ada Lovelace"
        var old = CredentialDraft(title: "Old", username: "bob")
        old.archived = true
        let items = [github, shop, note, card, old].map { vault.add($0) }
        #expect(items.filter { $0.matches(search) }.map(\.title.value).joined(separator: ", ") == titles)
    }

    @Test func onlyWordsFindWhatHasNoFields() {
        #expect(ItemSearch("import").matches(name: "Import") && ItemSearch("").matches(name: "Import"))
        #expect(!ItemSearch("import tag:x").matches(name: "Import") && !ItemSearch("-tag:x").matches(name: "Import"))
    }

    @Test(arguments: ["hunter2", "recovery", "gitlab"])
    func neverSearchesThePasswordOrNotes(query: String) throws {
        #expect(try !login().matches(query))
    }
}
