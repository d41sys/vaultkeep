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

    @Test func showsNamesFromALinkAsShortPlainText() throws {
        let code = try CodeSetup("otpauth://totp/a%0Ab%E2%80%AEc?secret=\(Self.secret)&issuer=\(String(repeating: "i", count: 500))")
        #expect(code.shownAccount == "a b c")
        #expect(code.shownIssuer == String(repeating: "i", count: 80) + "…")
        #expect(code.newLogin.title == code.shownIssuer)
        #expect(code.newLogin.username == "a b c")
        #expect(code.newLogin.totpSecret == code.link)
        #expect(try CodeSetup("otpauth://totp/?secret=\(Self.secret)").newLogin.title == "One-time code")
    }
}
