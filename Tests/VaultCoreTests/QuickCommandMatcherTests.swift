import Testing
import VaultCore

@Suite struct QuickCommandMatcherTests {
    @Test func scoringOrderPrefersExactThenPrefixThenWordBoundaryThenConsecutiveThenScattered() throws {
        let exact = try #require(QuickCommandMatcher.score(query: "git", against: "Git"))
        let shortPrefix = try #require(QuickCommandMatcher.score(query: "git", against: "GitHub"))
        let longPrefix = try #require(QuickCommandMatcher.score(query: "git", against: "GitHub Enterprise"))
        let wordBoundary = try #require(QuickCommandMatcher.score(query: "git", against: "My Git"))
        let midWordConsecutive = try #require(QuickCommandMatcher.score(query: "git", against: "Digital"))
        let scattered = try #require(QuickCommandMatcher.score(query: "git", against: "gxxixxt"))

        #expect(exact > shortPrefix)
        #expect(shortPrefix > longPrefix)
        #expect(longPrefix > wordBoundary)
        #expect(wordBoundary > midWordConsecutive)
        #expect(midWordConsecutive > scattered)
    }

    @Test func wordBoundaryInitialsOutrankMidWordMatches() throws {
        let initials = try #require(QuickCommandMatcher.score(query: "gh", against: "Git Hub"))
        let midWord = try #require(QuickCommandMatcher.score(query: "gh", against: "night"))
        let scatteredMidWord = try #require(QuickCommandMatcher.score(query: "gh", against: "agbh"))

        #expect(initials > midWord)
        #expect(midWord > scatteredMidWord)
    }

    @Test func caseAndDiacriticInsensitiveMatching() throws {
        let plain = try #require(QuickCommandMatcher.score(query: "cafe", against: "cafe"))
        let accented = try #require(QuickCommandMatcher.score(query: "cafe", against: "Café"))
        let decomposed = try #require(QuickCommandMatcher.score(query: "cafe", against: "Cafe\u{0301}"))
        let upper = try #require(QuickCommandMatcher.score(query: "CAFE", against: "café"))

        #expect(plain == accented)
        #expect(plain == decomposed)
        #expect(plain == upper)
        #expect(QuickCommandMatcher.score(query: "uber", against: "Über Bank") != nil)
    }

    @Test func nonMatchingQueriesReturnNil() {
        #expect(QuickCommandMatcher.score(query: "ba", against: "ab") == nil)
        #expect(QuickCommandMatcher.score(query: "github", against: "git") == nil)
        #expect(QuickCommandMatcher.score(query: "a", against: "") == nil)
        #expect(QuickCommandMatcher.score(query: "xyz", against: "GitHub") == nil)
    }

    @Test func emptyAndWhitespaceQueriesMatchWithZeroAndRespectBoostOrder() {
        #expect(QuickCommandMatcher.score(query: "", against: "GitHub") == 0)
        #expect(QuickCommandMatcher.score(query: "   \t\n ", against: "GitHub") == 0)
        #expect(QuickCommandMatcher.score(query: "", against: "") == 0)

        struct Item: Equatable {
            let name: String
            let favorite: Bool
        }
        let items = [
            Item(name: "Alpha", favorite: false),
            Item(name: "Beta", favorite: true),
            Item(name: "Gamma", favorite: false),
            Item(name: "Delta", favorite: true),
        ]

        let ranked = QuickCommandMatcher.rank(
            items,
            query: "   ",
            primary: \.name,
            boost: { $0.favorite ? 100 : 0 }
        )
        #expect(ranked.map(\.name) == ["Beta", "Delta", "Alpha", "Gamma"])
    }

    @Test func rankCombinesPrimarySecondaryAndBoostDeterministically() {
        struct Entry {
            let title: String
            let secondary: [String]
            let favorite: Bool
        }

        let entries = [
            Entry(title: "Personal Mail", secondary: ["alice@work.example", "work"], favorite: false),
            Entry(title: "Work", secondary: ["alice@example.com"], favorite: false),
            Entry(title: "Unrelated", secondary: ["none"], favorite: true),
            Entry(title: "Work Portal", secondary: ["portal.example"], favorite: true),
        ]

        let ranked = QuickCommandMatcher.rank(
            entries,
            query: "work",
            primary: \.title,
            secondary: \.secondary,
            boost: { $0.favorite ? 120 : 0 }
        )

        #expect(ranked.map(\.title) == ["Work", "Personal Mail", "Work Portal"])

        // When two candidates have identical match quality, favorite boost wins.
        let tied = [
            Entry(title: "Cloud Console", secondary: [], favorite: false),
            Entry(title: "Cloud Console", secondary: [], favorite: true),
        ]
        let rankedTied = QuickCommandMatcher.rank(
            tied,
            query: "cloud",
            primary: \.title,
            boost: { $0.favorite ? 50 : 0 }
        )
        #expect(rankedTied.map(\.favorite) == [true, false])
    }

    @Test func handlesUnicodeAndLongQueryStressWithoutOverflow() {
        let longQuery = String(repeating: "ab", count: 2_500)
        let longCandidate = String(repeating: "axb", count: 2_500)
        let score = QuickCommandMatcher.score(query: longQuery, against: longCandidate)
        #expect(score != nil)

        let longMismatch = QuickCommandMatcher.score(query: longQuery + "z", against: longCandidate)
        #expect(longMismatch == nil)

        // CJK and emoji matching
        #expect(QuickCommandMatcher.score(query: "東京", against: "東京銀行") != nil)
        #expect(QuickCommandMatcher.score(query: "🔑", against: "Vault 🔑 Main") != nil)
    }

    @Test func spokenDigitsFormatsNumericAndAlphanumericCodes() {
        #expect(QuickCommandMatcher.spokenDigits("482 910") == "4, 8, 2, 9, 1, 0")
        #expect(QuickCommandMatcher.spokenDigits("123456") == "1, 2, 3, 4, 5, 6")
        #expect(QuickCommandMatcher.spokenDigits("1234 5678") == "1, 2, 3, 4, 5, 6, 7, 8")
        #expect(QuickCommandMatcher.spokenDigits("K7M2P") == "K, 7, M, 2, P")
        #expect(QuickCommandMatcher.spokenDigits("") == "")
        #expect(QuickCommandMatcher.spokenDigits("  \t\n ") == "")
    }
}
