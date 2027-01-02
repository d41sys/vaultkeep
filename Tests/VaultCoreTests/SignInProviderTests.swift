import Foundation
import Testing
@testable import VaultCore

/// Logins for websites where the user signs in with an account elsewhere.
@Suite struct SignInProviderTests {
    private let google = CredentialDraft(host: "club.example", origin: "https://club.example", signsInWith: " Google ", account: "ada@example.com ")

    private func vault(_ drafts: CredentialDraft...) throws -> UnlockedVault {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        let vault = try UnlockedVault.create(password: "pw", kdf: kdf)
        for draft in drafts { vault.add(draft) }
        return vault
    }

    private func saved(_ draft: CredentialDraft) throws -> Credential { try vault(draft).items[0] }

    @Test func theLoginSaysWithWhatOnlyOnItsSiteAndSearchFindsIt() throws {
        let login = try saved(google)
        #expect(login.signInProvider == "Google")
        #expect(login.title.value == "club.example" && login.username.value == "ada@example.com")
        #expect(login.fills(on: "https://club.example/login") && !login.fills(on: "https://other.example"))
        #expect(login.matches("google") && !login.matches("github"))
    }

    @Test func aPasswordOrASecretOrEmptyFieldMakesItAnOrdinaryLogin() throws {
        var draft = google
        draft.password = "secret"
        #expect(try saved(draft).signInProvider == nil)
        draft = google
        draft.customFields[0].name = "signs in WITH "
        #expect(try saved(draft).signInProvider == "Google")
        draft.customFields[0].isSecret = true
        #expect(try saved(draft).signInProvider == nil)
        draft.customFields[0] = CustomField(name: "Signs in with", value: " ")
        #expect(try saved(draft).signInProvider == nil)
    }

    @Test func itIsInNoListOfWeakOrRepeatedPasswords() throws {
        let vault = try vault(google, google)
        let check = PasswordCheck(vault.credentials, answers: [:])
        #expect(check.weak.isEmpty && check.reused.isEmpty)
    }
}
