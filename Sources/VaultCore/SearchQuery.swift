import Foundation

/// Words to look for, such as those typed into a search: folded and split into words once, then compared with every login.
///
/// The Chrome popup folds and splits in the same way, in `Extensions/Chrome/lib/search.js`. `Tests/search-cases.json`
/// holds the two to the same answers.
public struct SearchQuery: Sendable {
    private let words: [String]

    public init(_ text: String) {
        words = Self.words(text)
    }

    /// Nothing was typed, or only blanks.
    public var isEmpty: Bool { words.isEmpty }

    /// Whether every word is somewhere in `fields`, each in any of them.
    func matches(_ fields: [String]) -> Bool {
        isEmpty || Self.finds(words, in: fields)
    }

    /// Whether each of `words`, which are folded, is in any of `fields`.
    static func finds(_ words: [String], in fields: [String]) -> Bool {
        // No word has a line break in it, so none is found across two fields.
        var text = folded(fields.joined(separator: "\n"))
        return text.withUTF8 { text in
            words.allSatisfy { word in
                var word = word
                // `contains` takes several times as long, and this runs for every login at every key.
                return word.withUTF8 { memmem(text.baseAddress, text.count, $0.baseAddress, $0.count) != nil }
            }
        }
    }

    public func matches(_ field: String) -> Bool { matches([field]) }

    /// Whether `title` begins with what was typed, word for word; the last word may be unfinished.
    public func begins(_ title: String) -> Bool {
        Self.words(title).joined(separator: " ").utf8.starts(with: words.joined(separator: " ").utf8)
    }

    private static func words(_ text: String) -> [String] {
        text.unicodeScalars.split(whereSeparator: \.properties.isWhitespace).map { word in
            let word = String(word), folded = folded(word)
            // Nothing but marks: kept as it is, which no folded text contains, or it would match every login.
            return folded.isEmpty ? word : folded
        }
    }

    /// Lower case without accents, the same whatever the language of the Mac: "Đà Nẵng" is "da nang".
    static func folded(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.utf8.allSatisfy({ $0 < 0x80 }) { return lower }
        var folded = String.UnicodeScalarView()
        for scalar in lower.decomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case "đ": folded.append("d") // A letter of its own, not a "d" with a mark.
            case "ς": folded.append("σ") // JavaScript writes a Σ that ends a word this way.
            case "ß": folded.append(contentsOf: "ss".unicodeScalars)
            default:
                switch scalar.properties.generalCategory {
                case .nonspacingMark, .spacingMark, .enclosingMark: break
                default: folded.append(scalar)
                }
            }
        }
        return String(folded)
    }
}
