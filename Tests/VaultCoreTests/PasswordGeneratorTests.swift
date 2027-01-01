import Testing
@testable import VaultCore

/// Deterministic generator (SplitMix64) so failures reproduce.
private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct PasswordGeneratorTests {
    @Test(arguments: [1, 4, 8, 20, 64, 128])
    func producesRequestedLength(length: Int) throws {
        let options = PasswordOptions(length: length, lowercase: true, uppercase: length >= 2,
                                      digits: length >= 3, symbols: length >= 4)
        #expect(try PasswordGenerator.password(options).count == length)
    }

    @Test func containsEverySelectedClassEveryTime() throws {
        var rng = SeededRNG(state: 1)
        let options = PasswordOptions(length: 4)
        for _ in 0..<2000 {
            let p = try PasswordGenerator.password(options, using: &rng)
            #expect(p.contains { $0.isLowercase })
            #expect(p.contains { $0.isUppercase })
            #expect(p.contains { $0.isNumber })
            #expect(p.contains { PasswordCharacters.special.contains($0) })
        }
    }

    @Test func respectsDeselectedClassesAndAmbiguousExclusion() throws {
        var rng = SeededRNG(state: 2)
        let options = PasswordOptions(length: 32, symbols: false, excludeAmbiguous: true)
        for _ in 0..<500 {
            let p = try PasswordGenerator.password(options, using: &rng)
            #expect(p.allSatisfy { $0.isLetter || $0.isNumber })
            #expect(!p.contains { PasswordCharacters.ambiguous.contains($0) })
        }
    }

    @Test func everyPoolCharacterAppearsAndNoneDominates() throws {
        var rng = SeededRNG(state: 3)
        let options = PasswordOptions(length: 16, symbols: false)
        var counts: [Character: Int] = [:]
        for _ in 0..<5000 {
            for c in try PasswordGenerator.password(options, using: &rng) { counts[c, default: 0] += 1 }
        }
        #expect(counts.count == 62)
        // 80_000 draws over 62 characters: about 1290 each. Digits are slightly favoured by rejection of
        // passwords without one, so allow a generous band; a biased or broken picker falls far outside it.
        #expect(counts.values.allSatisfy { (900...1900).contains($0) })
    }

    @Test func rejectsImpossibleOptions() {
        #expect(throws: PasswordGenerator.Failure.invalidLength) { try PasswordGenerator.password(PasswordOptions(length: 0)) }
        #expect(throws: PasswordGenerator.Failure.unsatisfiable) { try PasswordGenerator.password(PasswordOptions(length: 3)) }
        #expect(throws: PasswordGenerator.Failure.emptyCharacterSet) {
            try PasswordGenerator.password(PasswordOptions(length: 8, required: [[]]))
        }
        #expect(throws: PasswordGenerator.Failure.emptyCharacterSet) {
            try PasswordGenerator.password(PasswordOptions(length: 8, required: []))
        }
        #expect(throws: PasswordGenerator.Failure.unsatisfiable) {
            try PasswordGenerator.password(PasswordOptions(length: 3, required: [], allowed: ["a"], maxConsecutive: 2))
        }
    }

    @Test func tightConstraintsStillSucceed() throws {
        var rng = SeededRNG(state: 4)
        let options = PasswordOptions(length: 6, required: [["a"], ["b"], ["c"], ["d"], ["e"], ["f"]],
                                      allowed: PasswordCharacters.asciiPrintable)
        let p = try PasswordGenerator.password(options, using: &rng)
        #expect(Set(p) == Set("abcdef"))
    }

    @Test func maxConsecutiveIsHonoured() throws {
        var rng = SeededRNG(state: 5)
        let options = PasswordOptions(length: 40, required: [], allowed: ["a", "b"], maxConsecutive: 2)
        for _ in 0..<200 {
            let p = Array(try PasswordGenerator.password(options, using: &rng))
            #expect(!p.indices.dropFirst(2).contains { p[$0] == p[$0 - 1] && p[$0] == p[$0 - 2] })
        }
    }

    @Test func passphraseUsesWordListAndOptions() throws {
        #expect(PasswordGenerator.wordList.count == 1296)
        #expect(Set(PasswordGenerator.wordList).count == 1296)
        var rng = SeededRNG(state: 6)
        let words = Set(PasswordGenerator.wordList)
        let plain = try PasswordGenerator.passphrase(PassphraseOptions(wordCount: 5, separator: " "), using: &rng)
        #expect(plain.split(separator: " ").count == 5)
        #expect(plain.split(separator: " ").allSatisfy { words.contains(String($0)) })

        let fancy = try PasswordGenerator.passphrase(
            PassphraseOptions(wordCount: 4, separator: ".", capitalize: true, includeDigit: true), using: &rng)
        let parts = fancy.split(separator: ".")
        #expect(parts.count == 4)
        #expect(parts.allSatisfy { $0.first!.isUppercase })
        #expect(fancy.filter(\.isNumber).count == 1)
        #expect(throws: PasswordGenerator.Failure.invalidLength) { try PasswordGenerator.passphrase(PassphraseOptions(wordCount: 0)) }
    }

    @Test func passwordsStopAt128Characters() throws {
        #expect(try PasswordGenerator.password(PasswordOptions(length: 10_000)).count == 128)
        // A site's rules can ask for more than that.
        let rules = PasswordRules(parsing: "minlength: 500; required: digit;")
        #expect(try PasswordGenerator.password(rules.options()).count == 128)
    }

    @Test func passphrasesStopAt20Words() throws {
        let phrase = try PasswordGenerator.passphrase(PassphraseOptions(wordCount: 10_000, separator: " "))
        #expect(phrase.split(separator: " ").count == 20)
    }
}

@Suite struct PasswordRulesTests {
    @Test func parsesApplesExample() throws {
        let rules = PasswordRules(parsing:
            "required: lower; required: upper; required: digit; allowed: [-().&@?'#,/\"+]; minlength: 20; maxlength: 30;")
        #expect(rules.required == [PasswordCharacters.lower, PasswordCharacters.upper, PasswordCharacters.digits])
        #expect(Set(rules.allowed) == Set("-().&@?'#,/\"+"))
        #expect(rules.minLength == 20)
        #expect(rules.maxLength == 30)

        var rng = SeededRNG(state: 7)
        let options = rules.options()
        #expect(options.length == 20)
        let pool = Set(PasswordCharacters.lower + PasswordCharacters.upper + PasswordCharacters.digits + Array("-().&@?'#,/\"+"))
        for _ in 0..<500 {
            let p = try PasswordGenerator.password(options, using: &rng)
            #expect(p.count == 20)
            #expect(p.allSatisfy(pool.contains))
            #expect(p.contains { $0.isLowercase } && p.contains { $0.isUppercase } && p.contains { $0.isNumber })
        }
    }

    @Test func unionsCaseInsensitiveClassesAndCombinesRepeats() {
        let rules = PasswordRules(parsing: "REQUIRED: Upper, [xyz]; minlength: 8; minlength: 12; maxlength: 40; maxlength: 16; max-consecutive: 3; max-consecutive: 2; bogus: 1")
        #expect(rules.required == [Array("ABCDEFGHIJKLMNOPQRSTUVWXYZxyz")])
        #expect(rules.minLength == 12)
        #expect(rules.maxLength == 16)
        #expect(rules.maxConsecutive == 2)
        #expect(rules.options(preferredLength: 30).length == 16)
        #expect(rules.options(preferredLength: 4).length == 12)
    }

    @Test func customClassEdgeCases() {
        #expect(Set(PasswordRules(parsing: "allowed: [-a]]").allowed) == Set("-a]"))
        #expect(Set(PasswordRules(parsing: "allowed: [a;b], digit").allowed) == Set("a;b0123456789"))
        #expect(PasswordRules(parsing: "allowed: [é ]").allowed.isEmpty)
    }

    @Test func emptyRulesAllowPrintableAscii() throws {
        let options = PasswordRules(parsing: "").options(preferredLength: 24)
        #expect(options.allowed == PasswordCharacters.asciiPrintable)
        #expect(try PasswordGenerator.password(options).count == 24)
    }

    @Test func requiredWithoutAllowedLimitsPoolToRequired() throws {
        var rng = SeededRNG(state: 8)
        let options = PasswordRules(parsing: "required: digit; maxlength: 6").options()
        let p = try PasswordGenerator.password(options, using: &rng)
        #expect(p.count == 6 && p.allSatisfy(\.isNumber))
    }

    @Test(arguments: [
        "maxlength: 4;", "maxlength: 7; required: digit;", "allowed: [abcdefghi];", "required: [a];",
    ])
    func aPageCannotWeakenAPassword(rules: String) {
        #expect(PasswordRules(parsing: rules).pageOptions(preferredLength: 20) == nil)
    }

    @Test(arguments: [("", 20), ("maxlength: 8;", 8)])
    func tooManyRequiredSetsAreIgnoredAndTheLengthStillHolds(limit: String, length: Int) throws {
        // Twenty sets of one character each would leave a password nothing to choose.
        let sets = "abcdefghijklmnopqrst".map { "required: [\($0)];" }.joined()
        let page = try #require(PasswordRules(parsing: "allowed: digit; " + sets + limit).pageOptions(preferredLength: 20))
        #expect(page.setsIgnored)
        #expect(page.options == PasswordOptions(length: length))
    }

    @Test func aPageWithoutCharacterRulesKeepsTheUsualClasses() throws {
        let options = try #require(PasswordRules(parsing: "maxlength: 12; max-consecutive: 2;").pageOptions(preferredLength: 20)).options
        var usual = PasswordOptions(length: 12)
        usual.maxConsecutive = 2
        #expect(Set(options.required.map(Set.init)) == Set(usual.required.map(Set.init)))
        #expect(options.length == 12 && options.maxConsecutive == 2 && options.allowed.isEmpty)
    }

    @Test func aRequiredSetNamedOverAndOverDoesNotTakeThePasswordOver() throws {
        var rng = SeededRNG(state: 10)
        let rules = PasswordRules(parsing: "allowed: digit; " + String(repeating: "required: [a];", count: 40))
        let options = try #require(rules.pageOptions(preferredLength: 20)).options
        let password = try PasswordGenerator.password(options, using: &rng)
        #expect(password.count == 20 && password.contains("a") && password.contains(where: \.isNumber))
    }

    @Test(arguments: [
        ("allowed: digit;", 20), ("required: digit; maxlength: 8", 8), ("minlength: 30; maxlength: 12", 12),
        ("minlength: 99999999999999999999; maxlength: -5", 20), ("minlength: 1000000000", 128),
        (";;:::[[[", 20), ("required: [é😀]; maxlength: １２;", 20), ("", 20),
    ])
    func strangeRulesStillGiveAPassword(rules: String, length: Int) throws {
        let options = try #require(PasswordRules(parsing: rules).pageOptions(preferredLength: 20)).options
        #expect(try PasswordGenerator.password(options).count == length)
    }

    @Test func excludeAmbiguousAppliesToRules() throws {
        var rng = SeededRNG(state: 9)
        let options = PasswordRules(parsing: "required: lower, upper, digit").options(excludeAmbiguous: true)
        for _ in 0..<300 {
            #expect(!(try PasswordGenerator.password(options, using: &rng)).contains { PasswordCharacters.ambiguous.contains($0) })
        }
    }
}
