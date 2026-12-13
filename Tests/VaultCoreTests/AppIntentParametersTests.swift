import Foundation
import Testing
@testable import VaultCore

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

@Suite struct AppIntentParametersTests {
    @Test func defaultsMatchExpectedValues() {
        let request = IntentPasswordRequest()
        #expect(request.style == .characters)
        #expect(request.length == 20)
        #expect(request.wordCount == 5)
    }

    @Test(arguments: [
        (Int.min, 8),
        (-10, 8),
        (0, 8),
        (1, 8),
        (7, 8),
        (8, 8),
        (20, 20),
        (64, 64),
        (128, 128),
        (129, 128),
        (500, 128),
        (Int.max, 128),
    ])
    func clampsCharacterLength(requested: Int, expected: Int) {
        let request = IntentPasswordRequest(style: .characters, length: requested)
        #expect(request.length == expected)
        #expect(request.passwordOptions.length == expected)
    }

    @Test(arguments: [
        (Int.min, 3),
        (-5, 3),
        (0, 3),
        (1, 3),
        (2, 3),
        (3, 3),
        (5, 5),
        (12, 12),
        (13, 12),
        (100, 12),
        (Int.max, 12),
    ])
    func clampsPassphraseWordCount(requested: Int, expected: Int) {
        let request = IntentPasswordRequest(style: .passphrase, wordCount: requested)
        #expect(request.wordCount == expected)
        #expect(request.passphraseOptions.wordCount == expected)
    }

    @Test(arguments: [(4, 8), (8, 8), (20, 20), (64, 64), (128, 128), (256, 128)])
    func generatesCharacterPasswordOfClampedLength(requested: Int, expectedLength: Int) throws {
        var rng = SeededRNG(state: UInt64(expectedLength))
        let request = IntentPasswordRequest(style: .characters, length: requested)
        let generated = try request.generate(using: &rng)
        #expect(generated.count == expectedLength)
    }

    @Test(arguments: [8, 20, 128])
    func characterPasswordSatisfiesAllCharacterClassInvariants(length: Int) throws {
        var rng = SeededRNG(state: UInt64(length * 37))
        let request = IntentPasswordRequest(style: .characters, length: length)
        let special = Set(PasswordCharacters.special)
        let ascii = Set(PasswordCharacters.asciiPrintable)

        for _ in 0..<200 {
            let password = try request.generate(using: &rng)
            #expect(password.count == length)
            #expect(password.contains { $0.isLowercase })
            #expect(password.contains { $0.isUppercase })
            #expect(password.contains { $0.isNumber })
            #expect(password.contains { special.contains($0) })
            #expect(password.allSatisfy { ascii.contains($0) })
        }
    }

    @Test(arguments: [(1, 3), (3, 3), (5, 5), (12, 12), (25, 12)])
    func generatesPassphraseWithClampedWordCountFromWordList(requested: Int, expectedWords: Int) throws {
        var rng = SeededRNG(state: UInt64(requested * 101 + 7))
        let request = IntentPasswordRequest(style: .passphrase, wordCount: requested)
        let wordSet = Set(PasswordGenerator.wordList)

        for _ in 0..<50 {
            let phrase = try request.generate(using: &rng)
            let parsed = splitHyphenatedWords(phrase, in: wordSet)
            #expect(parsed != nil)
            #expect(parsed?.count == expectedWords)
        }
    }

    @Test func systemRNGGenerationProducesNonEmptyDistinctSecrets() throws {
        let charRequest = IntentPasswordRequest(style: .characters, length: 24)
        let firstPassword = try charRequest.generate()
        let secondPassword = try charRequest.generate()
        #expect(firstPassword.count == 24)
        #expect(secondPassword.count == 24)
        #expect(firstPassword != secondPassword)

        let phraseRequest = IntentPasswordRequest(style: .passphrase, wordCount: 6)
        let wordSet = Set(PasswordGenerator.wordList)
        let firstPhrase = try phraseRequest.generate()
        let secondPhrase = try phraseRequest.generate()
        #expect(splitHyphenatedWords(firstPhrase, in: wordSet)?.count == 6)
        #expect(splitHyphenatedWords(secondPhrase, in: wordSet)?.count == 6)
        #expect(firstPhrase != secondPhrase)
    }

    @Test func styleCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for style in IntentPasswordStyle.allCases {
            let data = try encoder.encode(style)
            let decoded = try decoder.decode(IntentPasswordStyle.self, from: data)
            #expect(decoded == style)
        }
        #expect(IntentPasswordStyle.characters.rawValue == "characters")
        #expect(IntentPasswordStyle.passphrase.rawValue == "passphrase")
    }

    @Test func requestCodableRoundTripAndDecodeClamping() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let original = IntentPasswordRequest(style: .passphrase, length: 32, wordCount: 7)
        let encoded = try encoder.encode(original)
        let decoded = try decoder.decode(IntentPasswordRequest.self, from: encoded)
        #expect(decoded == original)

        let outOfRangeJSON = Data(#"{"style":"characters","length":999,"wordCount":1}"#.utf8)
        let clamped = try decoder.decode(IntentPasswordRequest.self, from: outOfRangeJSON)
        #expect(clamped == IntentPasswordRequest(style: .characters, length: 128, wordCount: 3))

        let negativeJSON = Data(#"{"style":"passphrase","length":-5,"wordCount":99}"#.utf8)
        let clampedNegative = try decoder.decode(IntentPasswordRequest.self, from: negativeJSON)
        #expect(clampedNegative == IntentPasswordRequest(style: .passphrase, length: 8, wordCount: 12))
    }

    /// Splits a hyphen-joined passphrase into wordlist entries, accounting for hyphenated wordlist words (e.g. "yo-yo").
    private func splitHyphenatedWords(_ phrase: String, in wordSet: Set<String>) -> [String]? {
        let parts = phrase.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        var words: [String] = []
        var index = 0
        while index < parts.count {
            if index + 1 < parts.count {
                let joined = "\(parts[index])-\(parts[index + 1])"
                if wordSet.contains(joined) {
                    words.append(joined)
                    index += 2
                    continue
                }
            }
            guard wordSet.contains(parts[index]) else { return nil }
            words.append(parts[index])
            index += 1
        }
        return words
    }
}
