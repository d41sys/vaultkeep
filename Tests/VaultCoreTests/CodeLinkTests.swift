import Foundation
import Testing
@testable import VaultCore

@Suite struct CodeLinkTests {
    private static let secret = "JBSWY3DPEHPK3PXP"

    private func code(issuer: String?, account: String) throws -> CodeSetup {
        let query = issuer.map { "&issuer=\($0)" } ?? ""
        return try CodeSetup("otpauth://totp/\(account)?secret=\(Self.secret)\(query)")
    }

    private let vault: UnlockedVault

    init() throws {
        vault = try UnlockedVault.create(password: "p", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                      salt: Data(repeating: 1, count: 16)))
    }

    private func login(_ title: String, _ username: String, urls: [String] = []) -> Credential {
        vault.add(CredentialDraft(title: title, urls: urls, username: username))
    }

    @Test func suggestsTheServiceFirstWithTheAccountAhead() throws {
        let logins = [login("GitHub", "bob"), login("Work", "alice", urls: ["https://github.com/login"]),
                      login("GitHub", "Alice"), login("Mail", "alice"), login("Lab", "x")]
        #expect(logins.suggested(for: try code(issuer: "GitHub", account: "alice")).map(\.id)
                == [logins[1].id, logins[2].id, logins[0].id])
    }

    @Test func fallsBackToTheAccountWhenNoLoginIsOfTheService() throws {
        let logins = [login("Mail", "alice"), login("Bank", "bob")]
        #expect(logins.suggested(for: try code(issuer: "Nowhere", account: "alice")).map(\.id) == [logins[0].id])
        #expect(logins.suggested(for: try code(issuer: nil, account: "carol")).isEmpty)
    }

    @Test func aLoginNamedLikeAPartOfTheServiceIsSuggested() throws {
        let logins = [login("Dropbox", "a"), login("x", "b")]
        #expect(logins.suggested(for: try code(issuer: "Dropbox%20Business", account: "z")).map(\.id) == [logins[0].id])
    }

    @Test func aShortIssuerIsOnlyAWholeTitleOrHostLabel() throws {
        let logins = [login("Gmail", "a"), login("AI Lab", "b"), login("x", "c", urls: ["https://mail.example.ai"]),
                      login("ai", "d"), login("y", "e", urls: ["https://ai.example.com"]), login("Work", "alice")]
        #expect(logins.suggested(for: try code(issuer: "ai", account: "z")).map(\.id) == [logins[3].id, logins[4].id])
        #expect(logins.suggested(for: try code(issuer: "Zq", account: "alice")).map(\.id) == [logins[5].id])
    }

    @Test func limitsNamesByScalarsToo() throws {
        let marks = String(repeating: "%CC%81", count: 5000)
        let code = try CodeSetup("otpauth://totp/a\(marks)?secret=\(Self.secret)&issuer=b\(marks)")
        #expect(code.shownIssuer?.unicodeScalars.count == 241)
        #expect(code.shownAccount?.unicodeScalars.count == 241)
        #expect(code.newLogin.title.unicodeScalars.count == 241)
        #expect(code.newLogin.username.isEmpty)
    }

    @Test func aNewLoginKeepsTheWholeAccount() throws {
        let account = String(repeating: "a", count: 200) + "@example.com"
        let code = try CodeSetup("otpauth://totp/\(account)?secret=\(Self.secret)")
        #expect(code.shownAccount == String(repeating: "a", count: 80) + "…")
        #expect(code.newLogin.username == account)
        let saved = [login("Mail", account)]
        #expect(saved.suggested(for: code).map(\.id) == [saved[0].id])
        let endless = try CodeSetup("otpauth://totp/\(String(repeating: "a", count: 321))?secret=\(Self.secret)")
        #expect(endless.newLogin.username.isEmpty)
    }

    @Test func invisibleCharactersAreNoName() throws {
        let code = try CodeSetup("otpauth://totp/a%E2%81%A0b?secret=\(Self.secret)&issuer=%E2%81%A0%E2%80%8B")
        #expect(code.shownAccount == "ab")
        #expect(code.shownIssuer == nil)
    }

    @Test func showsNamesFromALinkAsShortPlainText() throws {
        let code = try CodeSetup("otpauth://totp/a%0Ab%E2%80%AEc?secret=\(Self.secret)&issuer=\(String(repeating: "i", count: 500))")
        #expect(code.shownAccount == "a bc")
        #expect(code.shownIssuer == String(repeating: "i", count: 80) + "…")
        #expect(code.newLogin.title == code.shownIssuer)
        #expect(code.newLogin.username == "a bc")
        #expect(code.newLogin.totpSecret == code.link)
        #expect(try CodeSetup("otpauth://totp/?secret=\(Self.secret)").newLogin.title == "One-time code")
    }
}
