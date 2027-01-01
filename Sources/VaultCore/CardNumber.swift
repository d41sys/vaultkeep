import Foundation

/// The number of a payment card, however it was typed.
public struct CardNumber: Equatable, Sendable {
    public enum Brand: CaseIterable, Sendable {
        case visa, mastercard, americanExpress, discover, jcb, dinersClub, unionPay, napas

        public var name: String {
            switch self {
            case .visa: "Visa"
            case .mastercard: "Mastercard"
            case .americanExpress: "American Express"
            case .discover: "Discover"
            case .jcb: "JCB"
            case .dinersClub: "Diners Club"
            case .unionPay: "UnionPay"
            case .napas: "Napas"
            }
        }

        /// The ranges of first digits the networks have published.
        fileprivate var prefixes: [ClosedRange<Int>] {
            switch self {
            case .visa: [4...4]
            case .mastercard: [51...55, 2221...2720]
            case .americanExpress: [34...34, 37...37]
            case .discover: [6011...6011, 644...649, 65...65]
            case .jcb: [3528...3589]
            case .dinersClub: [300...305, 36...36, 38...39]
            case .unionPay: [62...62]
            case .napas: [9704...9704]
            }
        }
    }

    /// The characters without spaces and dashes.
    public let digits: String

    public init(_ text: String) {
        digits = text.filter { !$0.isWhitespace && $0 != "-" }
    }

    /// Nil for what is not a number, and for one of no known network.
    public var brand: Brand? {
        guard isNumeric else { return nil }
        return Brand.allCases.first { brand in
            brand.prefixes.contains { range in
                let length = String(range.lowerBound).count
                return digits.count >= length && Int(digits.prefix(length)).map(range.contains) == true
            }
        }
    }

    /// Whether it can be the number of a card: 12 to 19 digits with the right check digit (ISO/IEC 7812).
    public var isPlausible: Bool {
        guard isNumeric, (12...19).contains(digits.count) else { return false }
        var sum = 0
        for (place, digit) in digits.utf8.reversed().enumerated() {
            let value = Int(digit - UInt8(ascii: "0")) * (place.isMultiple(of: 2) ? 1 : 2)
            sum += value > 9 ? value - 9 : value
        }
        return sum.isMultiple(of: 10)
    }

    /// The last four, for telling cards apart without showing the number. Empty for what is too short to hide any, and for
    /// other text: that may end in anything.
    public var lastDigits: String { isNumeric && digits.count >= 8 ? String(digits.suffix(4)) : "" }

    /// In the groups printed on the card: 4-6-5 for 15 digits, otherwise fours.
    public var grouped: String {
        guard isNumeric else { return digits }
        let sizes = digits.count == 15 ? [4, 6, 5] : Array(repeating: 4, count: digits.count / 4 + 1)
        var rest = Substring(digits), groups: [Substring] = []
        for size in sizes where !rest.isEmpty {
            groups.append(rest.prefix(size))
            rest = rest.dropFirst(size)
        }
        return groups.joined(separator: " ")
    }

    private var isNumeric: Bool { !digits.isEmpty && digits.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } }
}
