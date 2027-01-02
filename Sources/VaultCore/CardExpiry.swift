import Foundation

/// The month a payment card expires in. The card is good until the end of it.
public struct CardExpiry: Hashable, Sendable {
    public let year: Int
    public let month: Int

    public enum Warning: String, Codable, Sendable {
        case ranOut = "ran-out"
        /// This month or one of the two after it.
        case soon
    }

    /// Nil for text that is no month and year, and then nobody is warned.
    public init?(_ text: String) {
        guard let date = CardDetails.expiry(text.filter { !$0.isWhitespace }), let month = Int(date.prefix(2)),
              let year = Int(date.dropFirst(3)) else { return nil }
        self.month = month
        self.year = year < 100 ? 2000 + year : year
    }

    public func warning(on date: Date = .now, in zone: TimeZone = .current) -> Warning? {
        switch months(from: date, in: zone) {
        case ..<0: .ranOut
        case 0...2: .soon
        default: nil
        }
    }

    /// How many months after that of `date`.
    public func months(from date: Date, in zone: TimeZone = .current) -> Int {
        // A card counts by this calendar, whichever one the Mac is set to.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.dateComponents([.year, .month], from: date)
        return (year * 12 + month) - (today.year! * 12 + today.month!)
    }
}

extension Credential {
    /// The expiry date, if it is that of a card in use that ran out or soon does.
    public func expiryToWarnOf(on date: Date = .now) -> CardExpiry? {
        guard kind == .card, !archived.value, !isInTrash, let text = card?.expiry.value, let expiry = CardExpiry(text),
              expiry.warning(on: date) != nil else { return nil }
        return expiry
    }
}
