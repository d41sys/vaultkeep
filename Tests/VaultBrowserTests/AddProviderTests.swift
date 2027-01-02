import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

@MainActor @Suite struct AddProviderTests {
    private func harness(_ drafts: [CredentialDraft] = [], answer: BrowserProvider?, asked: BrowserAddSiteRequest = .init(url: "https://club.example"),
                         meanwhile: @escaping @MainActor (Harness) -> Void = { _ in }) throws -> Harness {
        let h = try Harness(drafts)
        return h.with(BrowserService(provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
                                     confirmSave: { _ in .decline }, chooseProvider: { request in
            #expect(request == asked)
            meanwhile(h)
            return answer
        }, now: { h.now }))
    }

    private func add(_ h: Harness, _ url: String = "https://club.example/login?next=1") async throws -> BrowserResult.AddSite {
        try await h.send(.addProvider, BrowserPayload.AddProvider(url: url), as: BrowserResult.AddSite.self)
    }

    @Test func theAnswerIsSavedAndListedOnThatSiteOnly() async throws {
        let h = try harness(answer: .init(name: "Google", account: "ada@example.com"))
        let result = try await add(h)
        #expect(result.result == .added && result.login?.provider == "Google" && result.login?.username == "ada@example.com")
        #expect(h.provider.saves == 1)
        let here = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://club.example/"), as: BrowserResult.Logins.self)
        #expect(here.logins.map(\.provider) == ["Google"])
        #expect(here.logins.map(\.password) == [""])
        let elsewhere = try await h.send(.getLogins, BrowserPayload.Logins(url: "https://club.test/"), as: BrowserResult.Logins.self)
        #expect(elsewhere.logins.isEmpty)
        // Chrome's own question for a password is not for it.
        await #expect(throws: BrowserErrorCode.notFound) {
            try await h.send(.signIn, BrowserPayload.SignIn(url: "https://club.example/"), as: BrowserResult.SignIn.self)
        }
    }

    /// As when the site is added to a login: the window says what it only looks like.
    @Test func theWindowIsToldWhichSavedSiteThePageLooksLike() async throws {
        let h = try harness([login("Northwind", ["https://northwind.example"])], answer: nil,
                            asked: .init(url: "https://northwlnd.example", original: "northwind.example"))
        #expect(try await add(h, "https://northwlnd.example/login").result == .declined)
    }

    @Test func cancelAndALockedVaultSaveNothing() async throws {
        let declined = try harness(answer: nil)
        #expect(try await add(declined) == .init(result: .declined, login: nil))
        #expect(declined.provider.saves == 0 && declined.provider.vault?.items.isEmpty == true)
        let locked = try harness(answer: .init(name: "Google", account: "")) { $0.provider.vault = nil }
        await #expect(throws: BrowserErrorCode.locked) { try await add(locked) }
        #expect(locked.provider.saves == 0)
    }
}
