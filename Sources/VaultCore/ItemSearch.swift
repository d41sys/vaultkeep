import Foundation

/// What was typed to find items: words as in `SearchQuery`, and terms such as `tag:work`, `site:github`, `is:favorite` or
/// `has:code`. A minus in front leaves out what a word or term finds, and quotes keep words together.
///
/// The Chrome popup has words only.
public struct ItemSearch: Sendable {
    /// The names before a colon. Any other name is a part of an ordinary word, as in `http://`.
    public enum Field: String, CaseIterable, Sendable {
        case title, user, site, tag, kind
        case mark = "is"
        case part = "has"
    }

    private enum Condition: Sendable {
        case text(Field?, String)
        case kind(ItemKind)
        case isFavorite, isArchived, isExpiring, hasCode, hasNote

        /// Nil for a name without a value, or with one it does not have: then it is an ordinary word.
        init?(_ field: Field, _ value: String) {
            /// The choice that `value` begins, so that the list does not empty while it is being typed.
            func choice<Value>(_ choices: [(String, Value)]) -> Value? {
                choices.first { $0.0.hasPrefix(value) || $0.0 + "s" == value }?.1
            }
            switch field {
            case .title, .user, .site, .tag: self = .text(field, value)
            case .kind:
                guard let kind = choice(ItemKind.allCases.map { ($0.rawValue, $0) }) else { return nil }
                self = .kind(kind)
            case .mark:
                guard let mark = choice([("favorite", Condition.isFavorite), ("favourite", .isFavorite),
                                         ("archived", .isArchived), ("expiring", .isExpiring)]) else { return nil }
                self = mark
            case .part:
                guard let part = choice([("code", Condition.hasCode), ("note", .hasNote)]) else { return nil }
                self = part
            }
        }
    }

    private struct Term: Sendable {
        let condition: Condition
        let isLeftOut: Bool
        /// The value as it was typed, for showing.
        var typed = ""
    }

    private let terms: [Term]
    /// For cards that run out.
    private let today: Date
    /// The words that are in no term, for what has a name only and for the order of what is found.
    public let words: SearchQuery

    public init(_ text: String, today: Date = .now) {
        var terms: [Term] = [], words: [String] = []
        for part in Self.parts(of: text) {
            let value = SearchQuery.folded(part.value)
            if let field = part.field {
                // Still being typed.
                if value.isEmpty { continue }
                if let condition = Condition(field, value) {
                    terms.append(Term(condition: condition, isLeftOut: part.isLeftOut, typed: part.value))
                    continue
                }
            }
            let word = (part.field.map { "\($0.rawValue):" } ?? "") + part.value
            if part.isLeftOut || part.isQuoted {
                if !value.isEmpty { terms.append(Term(condition: .text(nil, SearchQuery.folded(word)), isLeftOut: part.isLeftOut)) }
            } else {
                words.append(word)
            }
        }
        self.terms = terms
        self.today = today
        self.words = SearchQuery(words.joined(separator: " "))
    }

    public var isEmpty: Bool { terms.isEmpty && words.isEmpty }

    /// Whether only archived items can be found.
    public var looksInArchive: Bool {
        terms.contains { if case .isArchived = $0.condition { !$0.isLeftOut } else { false } }
    }

    /// The first tag asked for that none of `items` has, which is why nothing is found.
    public func missingTag(in items: [Credential]) -> String? {
        terms.first { term in
            guard case .text(.tag, _) = term.condition, !term.isLeftOut else { return false }
            return !items.contains { matches($0, term.condition) }
        }?.typed
    }

    /// Whether what has only this name is found. Terms speak of items.
    public func matches(name: String) -> Bool { terms.isEmpty && words.matches(name) }

    func matches(_ item: Credential) -> Bool {
        (words.isEmpty || words.matches(item.searchedTexts)) && terms.allSatisfy { matches(item, $0.condition) != $0.isLeftOut }
    }

    private func matches(_ item: Credential, _ condition: Condition) -> Bool {
        switch condition {
        case .text(let field, let text):
            let values = switch field {
            case .title: [item.title.value]
            case .user: [item.username.value, item.card?.holder.value ?? ""]
            case .site: item.urls.value
            case .tag: item.tags.value
            case nil, .kind, .mark, .part: item.searchedTexts
            }
            // The blanks between quoted words are read as one, so those of the item are too.
            return SearchQuery.finds([text], in: text.contains(" ") ? values.map(Self.spaced) : values)
        case .kind(let kind): return item.kind == kind
        case .isFavorite: return item.favorite.value
        case .isArchived: return item.archived.value
        case .isExpiring: return item.expiryToWarnOf(on: today) != nil
        case .hasCode: return !item.totpSecret.value.isEmpty
        case .hasNote: return !item.notes.value.allSatisfy(\.isWhitespace)
        }
    }

    // MARK: Writing

    /// `text` with the tag `new` in every `tag:` term that has the whole of `old` as its value, whatever the case and
    /// accents. All else stays byte for byte: `tag:` also finds parts of a tag, and those terms still do.
    public static func renamingTag(_ old: String, to new: String, in text: String) -> String {
        let name = SearchQuery.folded(spaced(old))
        guard !name.isEmpty else { return text }
        var renamed = "", rest = text.startIndex
        for part in parts(of: text) where part.field == .tag && SearchQuery.folded(part.value) == name {
            // Quotes stay: words may follow the last one without a space.
            guard let value = value(ofTag: new, isQuoted: part.isQuoted) else { return text }
            renamed += text[rest..<part.source.lowerBound]
            renamed += value
            rest = part.source.upperBound
        }
        return renamed + text[rest...]
    }

    /// The term that finds `tag`, or nil if its name cannot be written in one.
    public static func term(forTag tag: String) -> String? { value(ofTag: tag, isQuoted: false).map { "tag:" + $0 } }

    /// `words` and `more` as one search.
    public static func joining(_ words: String, _ more: String) -> String {
        if words.isEmpty || more.isEmpty { return words + more }
        // An open quote would take in what follows.
        return words + (parts(of: words).last?.isOpen == true ? "\" " : " ") + more
    }

    /// In quotes if it has to be. Nil for a name that would be read as something else, such as one with a space and a quote.
    private static func value(ofTag tag: String, isQuoted: Bool) -> String? {
        let value = isQuoted || tag.contains(where: isSpace) ? "\"\(tag)\"" : tag
        let parts = parts(of: "tag:" + value)
        return parts.count == 1 && parts[0].field == .tag && parts[0].value == spaced(tag) ? value : nil
    }

    // MARK: Reading

    private static func isSpace(_ character: Character) -> Bool { character.unicodeScalars.allSatisfy(\.properties.isWhitespace) }

    /// `text` with one space between its words.
    private static func spaced(_ text: some StringProtocol) -> String { text.split(whereSeparator: isSpace).joined(separator: " ") }

    private struct Part {
        var field: Field?
        var value: String
        var isLeftOut = false
        var isQuoted = false
        /// The end quote is missing.
        var isOpen = false
        /// Where the value is in the text, with its quotes.
        var source: Range<String.Index>
    }

    private static func parts(of text: String) -> [Part] {
        var parts: [Part] = []
        var rest = text[...]
        while let start = rest.firstIndex(where: { !isSpace($0) }) {
            rest = rest[start...]
            var part = Part(value: "", source: rest.startIndex..<rest.startIndex)
            // A minus alone is a word.
            if rest.first == "-", let next = rest.dropFirst().first, !isSpace(next) {
                part.isLeftOut = true
                rest = rest.dropFirst()
            }
            if let colon = rest.firstIndex(where: { $0 == ":" || isSpace($0) || $0 == "\"" }), rest[colon] == ":",
               let field = Field(rawValue: rest[..<colon].lowercased()) {
                part.field = field
                rest = rest[rest.index(after: colon)...]
            }
            let valueStart = rest.startIndex
            // The end quote may still be missing. A quote inside a word is a part of it, as in 27".
            if rest.first == "\"", let next = rest.dropFirst().first, next != "\"" {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                part.isQuoted = true
                part.isOpen = end == rest.endIndex
                part.value = spaced(rest[..<end])
                rest = rest[end...].dropFirst()
            } else {
                let end = rest.firstIndex(where: isSpace) ?? rest.endIndex
                part.value = String(rest[..<end])
                rest = rest[end...]
            }
            part.source = valueStart..<rest.startIndex
            parts.append(part)
        }
        return parts
    }
}
