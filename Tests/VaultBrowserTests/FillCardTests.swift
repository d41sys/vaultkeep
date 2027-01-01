import Foundation
import Testing
@testable import VaultBrowser
@testable import VaultCore

/// Cards on payment pages: the page learns little until the user says yes in the app, each time.
@MainActor @Suite struct FillCardTests {
    private static let page = "https://shop.example/pay?cart=1"
    private static let details = CardDetails(holder: "MAI TRAN", number: "5555 5555 5555 4444", expiry: "08/29", code: "123", pin: "2468")

    private func card(_ title: String = "Everyday", _ details: CardDetails = details) -> CredentialDraft {
        CredentialDraft(title: title, kind: .card, card: details)
    }

    private func harness(_ drafts: [CredentialDraft], decision: BrowserCardDecision = .fill(includingCode: false),
                         meanwhile: @escaping @MainActor (Harness) -> Void = { _ in }) throws -> (Harness, Asked) {
        let h = try Harness(drafts), asked = Asked()
        let service = BrowserService(provider: h.provider, clients: h.service.clients, approveAssociation: { _ in false },
                                     confirmSave: { _ in .decline }, confirmCard: { request in
            asked.requests.append(request)
            meanwhile(h)
            return decision
        }, now: { h.now })
        return (h.with(service), asked)
    }

    @MainActor final class Asked { var requests: [BrowserCardRequest] = [] }

    private func fill(_ h: Harness, _ id: UUID, url: String = page, asksForCode: Bool = true) async throws -> BrowserResult.FillCard {
        try await h.send(.fillCard, BrowserPayload.FillCard(id: id, url: url, asksForCode: asksForCode), as: BrowserResult.FillCard.self)
    }

    @Test func theListHasNoNumberAndOnlyCardsInUse() async throws {
        var old = card("Old")
        old.archived = true
        let (h, asked) = try harness([card(), old, card("No number", CardDetails(holder: "MAI")), login("Shop", ["https://shop.example"])])
        let request = try h.request(.getCards, BrowserPayload.Cards(url: Self.page))
        let response = await h.service.handle(request)
        let text = try #require(response.payload)
        #expect(!text.contains("5555") && !text.contains("123") && !text.contains("MAI"))
        let cards = try response.result(BrowserResult.Cards.self, key: h.key, nonce: request.nonce).cards
        #expect(cards.map(\.title) == ["Everyday"])
        #expect(cards.map(\.lastDigits) == ["4444"])
        #expect(asked.requests.isEmpty)
    }

    @Test func aCardIsGivenOutAfterAYesAndTheCodeOnlyIfItsBoxIsTicked() async throws {
        let (h, asked) = try harness([card()])
        let id = h.provider.vault!.items[0].id
        let filled = try #require(try await fill(h, id).card)
        #expect(filled == .init(number: "5555555555554444", holder: "MAI TRAN", month: "08", year: "2029", code: nil))
        // The user sees the site, not the whole address.
        #expect(asked.requests.map(\.url) == ["https://shop.example"])
        #expect(asked.requests.map(\.offersCode) == [true])

        let (ticked, _) = try harness([card()], decision: .fill(includingCode: true))
        let other = ticked.provider.vault!.items[0].id
        #expect(try await fill(ticked, other).card?.code == "123")
        // A page without a field for it does not get it, whatever the answer.
        #expect(try await fill(ticked, other, asksForCode: false).card?.code == nil)
    }

    /// The first is how Chrome sends a name in Cyrillic letters that looks like "apple.com".
    @Test(arguments: [
        ("https://xn--80ak6aa92e.com/pay", "https://xn--80ak6aa92e.com"), ("https://аррӏе.com/pay", "https://xn--80ak6aa92e.com"),
        ("https://Shop.Example:8443/pay", "https://shop.example:8443"),
    ])
    func aNameInOtherLettersIsShownAsWhatItIs(page: String, shown: String) async throws {
        let (h, asked) = try harness([card()])
        _ = try await fill(h, h.provider.vault!.items[0].id, url: page)
        #expect(asked.requests.map(\.url) == [shown])
    }

    @Test func everyFillIsAskedAbout() async throws {
        let (h, asked) = try harness([card()])
        let id = h.provider.vault!.items[0].id
        _ = try await fill(h, id)
        _ = try await fill(h, id)
        #expect(asked.requests.count == 2)
    }

    @Test func aNoGivesNothing() async throws {
        let (h, _) = try harness([card()], decision: .decline)
        #expect(try await fill(h, h.provider.vault!.items[0].id).card == nil)
    }

    @Test(arguments: [("8/2031", "08", "2031"), ("2031-08", "08", "2031"), (" 08 / 31 ", "08", "2031")])
    func anExpiryDateIsReadAsItWasTyped(expiry: String, month: String, year: String) async throws {
        let (h, _) = try harness([card("A", CardDetails(number: "4111111111111111", expiry: expiry))])
        let filled = try #require(try await fill(h, h.provider.vault!.items[0].id).card)
        #expect([filled.month, filled.year] == [month, year])
    }

    @Test func whatTheCardDoesNotHaveIsLeftOut() async throws {
        let (h, asked) = try harness([card("A", CardDetails(number: "4111111111111111", expiry: "soon"))])
        let filled = try #require(try await fill(h, h.provider.vault!.items[0].id).card)
        #expect(filled == .init(number: "4111111111111111", holder: nil, month: nil, year: nil, code: nil))
        #expect(asked.requests.map(\.offersCode) == [false])
    }

    @Test(arguments: ["http://shop.example/pay", "ftp://shop.example", "about:blank", ""])
    func onlyAnHttpsPageIsAnswered(url: String) async throws {
        let (h, asked) = try harness([card()])
        await #expect(throws: BrowserErrorCode.badRequest) {
            try await h.send(.getCards, BrowserPayload.Cards(url: url), as: BrowserResult.Cards.self)
        }
        await #expect(throws: BrowserErrorCode.badRequest) { try await fill(h, h.provider.vault!.items[0].id, url: url) }
        #expect(asked.requests.isEmpty)
    }

    @Test func aLoginIsNoCard() async throws {
        let (h, asked) = try harness([login("Shop", ["https://shop.example"])])
        await #expect(throws: BrowserErrorCode.notFound) { try await fill(h, h.provider.vault!.items[0].id) }
        #expect(asked.requests.isEmpty)
    }

    @Test func aVaultLockedOrABrowserDisconnectedMeanwhileGivesNothing() async throws {
        let (locked, _) = try harness([card()], meanwhile: { $0.provider.vault = nil })
        let id = locked.provider.vault!.items[0].id
        await #expect(throws: BrowserErrorCode.locked) { try await fill(locked, id) }

        var service: BrowserService?
        let (gone, _) = try harness([card()], meanwhile: { _ in service?.revoke(clientID: "client-1") })
        service = gone.service
        let client = gone.service.clients[0].id
        #expect(client == "client-1")
        await #expect(throws: BrowserErrorCode.unknownClient) { try await fill(gone, gone.provider.vault!.items[0].id) }
    }
}
