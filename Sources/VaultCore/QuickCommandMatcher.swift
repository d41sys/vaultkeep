import Foundation

/// Pure-Swift fuzzy subsequence matcher and accessibility digit formatter used by quick command search and VoiceOver.
public enum QuickCommandMatcher {
    private static let exactMatchBonus = 1_000
    private static let prefixBonus = 500
    private static let primaryFieldBonus = 50
    private static let baseCharScore = 10
    private static let wordBoundaryBonus = 25
    private static let consecutiveBaseBonus = 20
    private static let consecutiveStepBonus = 5
    private static let maxConsecutiveSteps = 8
    private static let maxGapPenalty = 20
    private static let maxLengthPenalty = 200
    private static let maxFirstMatchPenalty = 100
    private static let scoreClamp = 1_000_000

    /// Scores `query` as a case- and diacritic-insensitive subsequence of `candidate`.
    ///
    /// Higher scores represent stronger matches: exact match > prefix > word boundary > consecutive run >
    /// shorter candidate. Returns `nil` when `query` is not a subsequence of `candidate`, and `0` when
    /// `query` is empty or whitespace-only.
    ///
    /// Runs in O(|query| + |candidate|) time with bounded score arithmetic.
    public static func score(query: String, against candidate: String) -> Int? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return 0 }

        let foldedQuery = fold(trimmedQuery)
        guard !foldedQuery.isEmpty else { return 0 }
        let foldedCandidate = fold(candidate)

        let qChars = Array(foldedQuery)
        let cChars = Array(foldedCandidate)
        guard !cChars.isEmpty, qChars.count <= cChars.count else { return nil }

        var qi = 0
        var lastMatchIndex = -2
        var firstMatchIndex = -1
        var consecutive = 0
        var total = 0

        for ci in cChars.indices {
            if cChars[ci] == qChars[qi] {
                if firstMatchIndex < 0 {
                    firstMatchIndex = ci
                }
                var delta = baseCharScore
                if ci == 0 || isWordBoundarySeparator(cChars[ci - 1]) {
                    delta += wordBoundaryBonus
                }
                if ci == lastMatchIndex + 1 {
                    consecutive = min(consecutive + 1, maxConsecutiveSteps)
                    delta += consecutiveBaseBonus + consecutive * consecutiveStepBonus
                } else {
                    consecutive = 0
                    if lastMatchIndex >= 0 {
                        delta -= min(ci - lastMatchIndex - 1, maxGapPenalty)
                    }
                }
                total = clampScore(total + delta)
                lastMatchIndex = ci
                qi += 1
                if qi == qChars.count {
                    break
                }
            }
        }

        guard qi == qChars.count else { return nil }

        if foldedCandidate == foldedQuery {
            total = clampScore(total + exactMatchBonus)
        } else if foldedCandidate.hasPrefix(foldedQuery) {
            total = clampScore(total + prefixBonus)
        }

        total = clampScore(total - min(cChars.count - qChars.count, maxLengthPenalty))
        if firstMatchIndex > 0 {
            total = clampScore(total - min(firstMatchIndex, maxFirstMatchPenalty))
        }
        return total
    }

    /// Ranks `items` against `query` using a primary string, optional secondary strings, and an optional boost
    /// (for example, to elevate favorites). Non-matching items are excluded when `query` is non-empty.
    ///
    /// Preserves original relative order on ties.
    public static func rank<T>(
        _ items: [T],
        query: String,
        primary: (T) -> String,
        secondary: (T) -> [String] = { _ in [] },
        boost: (T) -> Int = { _ in 0 }
    ) -> [T] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return items.enumerated()
                .sorted { lhs, rhs in
                    let lb = boost(lhs.element)
                    let rb = boost(rhs.element)
                    return lb != rb ? lb > rb : lhs.offset < rhs.offset
                }
                .map(\.element)
        }

        var scored: [(index: Int, score: Int, item: T)] = []
        scored.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            let primaryScore = score(query: trimmed, against: primary(item)).map { clampScore($0 + primaryFieldBonus) }
            let secondaryScore = secondary(item).compactMap { score(query: trimmed, against: $0) }.max()

            let bestMatch: Int?
            switch (primaryScore, secondaryScore) {
            case let (p?, s?): bestMatch = max(p, s)
            case let (p?, nil): bestMatch = p
            case let (nil, s?): bestMatch = s
            case (nil, nil): bestMatch = nil
            }

            guard let matchScore = bestMatch else { continue }
            let itemBoost = clampScore(boost(item))
            let combined = clampScore(matchScore + itemBoost)
            scored.append((index: index, score: combined, item: item))
        }

        scored.sort { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.index < rhs.index
        }
        return scored.map(\.item)
    }

    /// Formats a verification code for screen readers by separating each character with a comma and space
    /// (e.g., `"482 910"` -> `"4, 8, 2, 9, 1, 0"`).
    public static func spokenDigits(_ code: String) -> String {
        code.filter { !$0.isWhitespace }
            .map(String.init)
            .joined(separator: ", ")
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func isWordBoundarySeparator(_ character: Character) -> Bool {
        if character.isWhitespace { return true }
        switch character {
        case "-", "_", ".", "/", ":", "@", "+", "|", "(", ")", "[", "]", ",":
            return true
        default:
            return false
        }
    }

    private static func clampScore(_ value: Int) -> Int {
        min(max(value, -scoreClamp), scoreClamp)
    }
}
