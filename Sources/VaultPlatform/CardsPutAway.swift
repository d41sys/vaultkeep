import Foundation
import VaultCore

extension UserDefaults {
    /// Cards that the list no longer warns of, with the stamp of the expiry date that was known: another date warns
    /// again. Not the date itself, which other programs could read here.
    private var cardsPutAway: [String: String] {
        get { dictionary(forKey: "VaultKeepCardsPutAway") as? [String: String] ?? [:] }
        set { set(newValue, forKey: "VaultKeepCardsPutAway") }
    }

    private static func stamp(of card: Credential) -> String? {
        card.card.map { "\($0.expiry.stamp.millis).\($0.expiry.stamp.counter).\($0.expiry.stamp.node.uuidString)" }
    }

    public func isPutAway(_ card: Credential) -> Bool {
        cardsPutAway[card.id.uuidString].map { $0 == Self.stamp(of: card) } ?? false
    }

    /// Forgets the cards that are not in `all`, so that the list does not grow for ever.
    public func putAway(_ cards: [Credential], of all: [Credential]) {
        let kept = Set(all.map(\.id.uuidString))
        var new = cardsPutAway.filter { kept.contains($0.key) }
        for card in cards { new[card.id.uuidString] = Self.stamp(of: card) }
        cardsPutAway = new
    }

    public func takeBack(_ cards: [Credential]) {
        for card in cards { cardsPutAway[card.id.uuidString] = nil }
    }
}
