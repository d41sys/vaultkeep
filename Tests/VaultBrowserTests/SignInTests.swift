import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

/// Pages for which Chrome itself asks for a username and password.
@MainActor @Suite struct SignInTests {
    @MainActor final class Asked {
        var requests: [BrowserSignInRequest] = []
        var choice: @MainActor (Harness, BrowserSignInRequest) -> UUID? = { $1.logins.first?.id }
    }

    private func harness(_ drafts: [CredentialDraft]) throws -> (Harness, Asked) {
        let h = try Harness(drafts), asked = Asked()
        let service = BrowserService(provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
                                     confirmSave: { _ in .decline }, chooseSignIn: { request in
            asked.requests.append(request)
            return asked.choice(h, request)
        }, now: { h.now })
        return (h.with(service), asked)
    }

    private func signIn(_ h: Harness, _ url: String) async throws -> BrowserResult.SignIn.Login? {
        try await h.send(.signIn, BrowserPayload.SignIn(url: url), as: BrowserResult.SignIn.self).login
    }

    @Test func theChosenLoginIsGivenOutAndTheUserSeesWhoAsks() async throws {
        let (h, asked) = try harness([
            login("Router", ["http://router.test:8080"], user: "admin", password: "one"),
            login("Guest", ["http://router.test:8080"], user: "guest", password: "two"),
            login("Other", ["https://other.test"]),
        ])
        asked.choice = { $1.logins.first { $0.username.value == "guest" }?.id }
        #expect(try await signIn(h, "http://router.test:8080/status?x=1") == .init(username: "guest", password: "two"))
        let request = try #require(asked.requests.first)
        #expect(request.url == "http://router.test:8080" && !request.isEncrypted)
        #expect(Set(request.logins.map(\.title.value)) == ["Router", "Guest"])
    }

    /// Such an address is another device on another network, and the window warns of that.
    @Test(arguments: [
        ("http://192.168.1.1", true), ("https://10.0.0.5:8443", true), ("http://172.16.0.1", true), ("http://172.31.255.1", true),
        ("http://169.254.7.7", true), ("http://router", true), ("http://nas.local", true), ("http://pi.home.arpa", true),
        ("http://[fd12:3456::1]", true), ("http://[fe80::1]", true),
        ("http://172.32.0.1", false), ("http://192.169.1.1", false), ("http://8.8.8.8", false), ("http://127.0.0.1", false),
        ("http://localhost:8080", false), ("http://[::1]", false), ("http://[2001:db8::1]", false),
        ("https://router.example", false), ("https://192.168.1.1.example", false), ("https://local.example", false),
    ])
    func anAddressOfTheLocalNetworkIsKnown(url: String, isLocal: Bool) {
        #expect(BrowserSignInRequest(url: url, logins: []).isOnLocalNetwork == isLocal)
    }

    /// The same rules as for any fill: nobody is asked about a page that no login is for.
    @Test(arguments: ["http://bank.test/", "https://bank.test.evil.example/", "https://empty.test/", "https://old.test/"])
    func aPageWithoutALoginIsLeftToTheBrowser(url: String) async throws {
        var old = login("Old", ["https://old.test"])
        old.archived = true
        let (h, asked) = try harness([login("Bank", ["https://bank.test"]), login("Empty", ["https://empty.test"], user: "", password: ""), old])
        await #expect(throws: BrowserErrorCode.notFound) { try await signIn(h, url) }
        #expect(asked.requests.isEmpty)
    }

    @Test func cancelAndALockedVaultGiveNothing() async throws {
        let (h, asked) = try harness([login("Bank", ["https://bank.test"])])
        asked.choice = { _, _ in nil }
        #expect(try await signIn(h, "https://bank.test/") == nil)
        #expect(asked.requests.first?.isEncrypted == true)
        asked.choice = { h, request in
            h.provider.vault = nil
            return request.logins.first?.id
        }
        await #expect(throws: BrowserErrorCode.locked) { try await signIn(h, "https://bank.test/") }
        await #expect(throws: BrowserErrorCode.locked) { try await signIn(h, "https://bank.test/") }
        #expect(asked.requests.count == 2)
    }

    /// The login was moved to another site while the window was up.
    @Test func aLoginThatNoLongerFitsIsNotGivenOut() async throws {
        let (h, asked) = try harness([login("Bank", ["https://bank.test"])])
        asked.choice = { h, request in
            let id = request.logins[0].id
            try? h.provider.vault?.update(id, to: login("Bank", ["https://elsewhere.test"]))
            return id
        }
        await #expect(throws: BrowserErrorCode.notFound) { try await signIn(h, "https://bank.test/") }
    }
}
