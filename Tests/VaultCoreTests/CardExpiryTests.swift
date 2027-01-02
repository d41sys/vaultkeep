import Foundation
import Testing
@testable import VaultCore

@Suite struct CardExpiryTests {
    private let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!

    private func day(_ text: String) throws -> Date {
        try Date.ISO8601FormatStyle(timeZone: zone).year().month().day().time(includingFractionalSeconds: false).parse(text)
    }

    @Test(arguments: ["08/27", "8/27", "08/2027", "8-2027", "08-27", "2027-08", " 08 / 27 "])
    func oneMonthIsReadHoweverItIsWritten(text: String) {
        #expect(CardExpiry(text)?.year == 2027)
        #expect(CardExpiry(text)?.month == 8)
    }

    @Test(arguments: ["", "soon", "13/27", "0/27", "08/271", "27", "2027-08-01", "08.27"])
    func whatIsNoMonthWarnsNobody(text: String) { #expect(CardExpiry(text) == nil) }

    @Test(arguments: [
        ("2027-05-31T23:59:59", nil), ("2027-06-01T00:00:00", CardExpiry.Warning.soon), ("2027-08-01T12:00:00", .soon),
        // Good until the end of its month.
        ("2027-08-31T23:59:59", .soon), ("2027-09-01T00:00:00", .ranOut), ("2031-01-01T00:00:00", .ranOut),
    ])
    func aCardIsGoodUntilTheEndOfItsMonth(today: String, warning: CardExpiry.Warning?) throws {
        #expect(try CardExpiry("08/27")?.warning(on: day(today), in: zone) == warning)
    }

    @Test func aYearEndsBetween() throws {
        #expect(try CardExpiry("01/27")?.warning(on: day("2026-11-02T00:00:00"), in: zone) == .soon)
        #expect(try CardExpiry("12/26")?.warning(on: day("2027-01-01T00:00:00"), in: zone) == .ranOut)
    }

    @Test func onlyCardsInUseAreNamedAndANewDateEndsIt() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let today = try day("2027-08-15T12:00:00")
        func draft(_ title: String, _ expiry: String) -> CredentialDraft {
            var draft = CredentialDraft(title: title)
            draft.kind = .card
            draft.card.expiry = expiry
            return draft
        }
        func found(_ search: String) -> [String] {
            vault.items.filter { $0.matches(ItemSearch(search, today: today)) }.map(\.title.value)
        }
        let blue = vault.add(draft("Blue", "09/27")).id
        var stored = draft("Stored", "01/20")
        stored.archived = true
        vault.add(stored)
        let gone = vault.add(draft("Gone", "01/20")).id
        try vault.delete(gone)
        vault.add(draft("Fresh", "01/29"))
        vault.add(CredentialDraft(title: "Login", username: "ada"))
        #expect(found("is:expiring") == ["Blue"])
        #expect(found("is:exp") == ["Blue"])
        #expect(found("kind:card -is:expiring") == ["Fresh", "Stored"])
        #expect(CheckReport(vault.credentials, items: vault.items, today: today).cards?.map(\.expiry) == ["2027-09"])
        #expect(vault.recentlyDeleted.allSatisfy { $0.expiryToWarnOf(on: today) == nil })

        try vault.update(blue, to: draft("Blue", "09/31"))
        #expect(found("is:expiring").isEmpty)
        #expect(CheckReport(vault.credentials, items: vault.items, today: today).isClean)
    }
}
