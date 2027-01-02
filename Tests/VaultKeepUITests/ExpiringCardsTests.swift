import Foundation
import Testing
import VaultPlatform
@testable import VaultCore
@testable import VaultKeepUI

@Suite struct ExpiringCardsTests {
    private let today = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 8, day: 20))!
    private let vault: UnlockedVault

    init() throws {
        vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 1024, iterations: 1, parallelism: 1, salt: randomBytes(16)))
    }

    private func card(_ expiry: String) -> Credential {
        vault.add(CredentialDraft(title: "Card", kind: .card, card: CardDetails(expiry: expiry)))
    }

    @Test(arguments: [
        ("07/26", "Ran out in July 2026"), ("08/26", "Runs out this month"), ("09/26", "Runs out next month"),
        ("10/2026", "Runs out in October 2026"),
    ])
    func thePageSaysWhen(expiry: String, words: String) throws {
        #expect(try #require(CardExpiry(expiry)).words(on: today, locale: Locale(identifier: "en_US")) == words)
    }

    @Test(arguments: [
        (["08/26"], "1 card runs out soon"), (["08/26", "10/26", "01/30"], "2 cards run out soon"), (["01/26"], "1 card ran out"),
        (["01/26", "02/26"], "2 cards ran out"), (["01/26", "09/26"], "1 card ran out, 1 runs out soon"),
        (["01/26", "09/26", "08/26"], "1 card ran out, 2 run out soon"),
    ])
    @MainActor func theLineCountsThem(expiries: [String], title: String) {
        #expect(ExpiringCardsLine.title(for: expiries.map(card), on: today) == title)
    }

    @Test func aCardStaysPutAwayUntilItsDateChanges() throws {
        let name = "ExpiringCardsTests-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let blue = card("01/20"), green = card("02/20")
        defaults.putAway([blue], of: vault.items)
        #expect(defaults.isPutAway(blue) && !defaults.isPutAway(green))
        // Neither another value nor the same date changes that.
        var draft = CredentialDraft(blue)
        draft.card.holder = "ADA"
        try vault.update(blue.id, to: draft)
        #expect(defaults.isPutAway(try #require(vault.items.first { $0.id == blue.id })))
        draft.card.expiry = "02/20"
        try vault.update(blue.id, to: draft)
        #expect(!defaults.isPutAway(try #require(vault.items.first { $0.id == blue.id })))

        // What is kept says nothing of the date, and goes with the card.
        defaults.putAway([green], of: vault.items)
        let kept = try #require(defaults.dictionary(forKey: "VaultKeepCardsPutAway") as? [String: String])
        #expect(!kept.values.contains { $0.contains("02/20") || $0.contains("2020") })
        defaults.putAway([], of: [blue])
        #expect(!defaults.isPutAway(green))
        defaults.putAway([blue], of: [blue])
        defaults.takeBack([blue])
        #expect(!defaults.isPutAway(blue))
    }
}
