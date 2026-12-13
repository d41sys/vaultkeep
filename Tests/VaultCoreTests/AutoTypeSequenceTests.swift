import Foundation
import Testing
@testable import VaultCore

@Suite struct AutoTypeSequenceTests {
    private func makeCredential(
        username: String = "alice@example.com",
        password: String = "s3cr3t-pass!",
        totpSecret: String = "",
        customFields: [CustomField] = []
    ) -> Credential {
        let stamp = Stamp(millis: 1_700_000_000_000, counter: 0, node: UUID())
        let draft = CredentialDraft(
            title: "Example",
            urls: ["https://example.com"],
            username: username,
            password: password,
            totpSecret: totpSecret,
            customFields: customFields
        )
        return Credential(id: UUID(), draft: draft, stamp: stamp)
    }

    @Test func parsesDefaultSequenceAndAllSupportedTokens() throws {
        let defaultTokens = try AutoTypeSequence.parse(AutoTypeSequence.defaultSequence)
        #expect(defaultTokens == [.username, .tab, .password, .enter])

        let allTokens = try AutoTypeSequence.parse("pre-{USERNAME}{SPACE}{TAB}{PASSWORD}{DELAY 250}{TOTP}{ENTER}-post")
        #expect(allTokens == [
            .literal("pre-"),
            .username,
            .space,
            .tab,
            .password,
            .delay(milliseconds: 250),
            .totp,
            .enter,
            .literal("-post"),
        ])
    }

    @Test func parsesTokensCaseInsensitively() throws {
        let tokens = try AutoTypeSequence.parse("{username}{Tab}{pAsSwOrD}{eNtEr}{Space}{totp}{delay 150}")
        #expect(tokens == [
            .username,
            .tab,
            .password,
            .enter,
            .space,
            .totp,
            .delay(milliseconds: 150),
        ])
    }

    @Test func parsesEscapedBracesAsLiterals() throws {
        let escapedToken = try AutoTypeSequence.parse("{{USERNAME}}")
        #expect(escapedToken == [.literal("{USERNAME}")])

        let mixed = try AutoTypeSequence.parse("a{{b}}c{TAB}{{}}{{}}")
        #expect(mixed == [.literal("a{b}c"), .tab, .literal("{}{}")])
    }

    @Test func rejectsEmptyAndOversizedTemplates() throws {
        #expect(throws: AutoTypeError.emptySequence) {
            try AutoTypeSequence.parse("")
        }

        let maxTemplate = String(repeating: "a", count: AutoTypeSequence.maxSequenceLength)
        let parsed = try AutoTypeSequence.parse(maxTemplate)
        #expect(parsed == [.literal(maxTemplate)])

        let overLimit = String(repeating: "a", count: AutoTypeSequence.maxSequenceLength + 1)
        #expect(throws: AutoTypeError.sequenceTooLong(limit: AutoTypeSequence.maxSequenceLength)) {
            try AutoTypeSequence.parse(overLimit)
        }
    }

    @Test func rejectsUnclosedAndStrayBraces() {
        for bad in ["{USERNAME", "abc{TAB", "abc}def", "{", "}", "{{a}"] {
            #expect(throws: AutoTypeError.unclosedBrace) {
                try AutoTypeSequence.parse(bad)
            }
        }
    }

    @Test func rejectsUnknownTokens() {
        #expect(throws: AutoTypeError.unknownToken("FOO")) {
            try AutoTypeSequence.parse("{FOO}")
        }
        #expect(throws: AutoTypeError.unknownToken("")) {
            try AutoTypeSequence.parse("{}")
        }
        #expect(throws: AutoTypeError.unknownToken("DELAYFOO")) {
            try AutoTypeSequence.parse("{DELAYFOO}")
        }
    }

    @Test func enforcesDelayBoundsAndCaps() throws {
        #expect(try AutoTypeSequence.parse("{DELAY 50}") == [.delay(milliseconds: 50)])
        #expect(try AutoTypeSequence.parse("{DELAY 3000}") == [.delay(milliseconds: 3000)])

        for invalid in ["{DELAY}", "{DELAY 49}", "{DELAY 3001}", "{DELAY abc}", "{DELAY -100}", "{DELAY +100}"] {
            #expect {
                try AutoTypeSequence.parse(invalid)
            } throws: { error in
                if case AutoTypeError.invalidDelay = error { return true }
                return false
            }
        }

        let eightDelays = String(repeating: "{DELAY 500}", count: 8)
        #expect(try AutoTypeSequence.parse(eightDelays).count == 8)

        let nineDelays = String(repeating: "{DELAY 50}", count: 9)
        #expect(throws: AutoTypeError.tooManyDelays(limit: AutoTypeSequence.maxDelayTokens)) {
            try AutoTypeSequence.parse(nineDelays)
        }

        let exactTotalDelay = String(repeating: "{DELAY 2500}", count: 4)
        #expect(try AutoTypeSequence.parse(exactTotalDelay).count == 4)

        let overTotalDelay = exactTotalDelay + "{DELAY 50}"
        #expect(throws: AutoTypeError.totalDelayExceeded(limitMs: AutoTypeSequence.maxTotalDelayMs)) {
            try AutoTypeSequence.parse(overTotalDelay)
        }
    }

    @Test func rejectsControlCharactersInTemplate() {
        for bad in ["a\nb", "a\rb", "a\tb", "a\0b", "a\u{001B}b", "a\u{007F}b"] {
            #expect(throws: AutoTypeError.controlCharacterNotAllowed) {
                try AutoTypeSequence.parse(bad)
            }
        }
    }

    @Test func expandsCredentialFieldsAndTOTP() throws {
        // RFC 6238 test secret ("12345678901234567890" in Base32)
        let secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let expectedCode = try #require(TOTP(secret)).code(at: date)

        let credential = makeCredential(username: "alice", password: "pw!", totpSecret: secret)
        let tokens = try AutoTypeSequence.parse("{USERNAME}{TAB}{PASSWORD}{DELAY 500}{TOTP}{ENTER}")
        let actions = try AutoTypeSequence.expand(tokens: tokens, credential: credential, now: date)

        #expect(actions == [
            .text("alice"),
            .key(.tab),
            .text("pw!"),
            .delay(milliseconds: 500),
            .text(expectedCode),
            .key(.enter),
        ])
    }

    @Test func throwsMissingTOTPWhenSecretAbsentOrInvalid() throws {
        let tokens = try AutoTypeSequence.parse("{USERNAME}{TAB}{TOTP}")
        let emptySecret = makeCredential(totpSecret: "")
        #expect(throws: AutoTypeError.missingTOTP) {
            try AutoTypeSequence.expand(tokens: tokens, credential: emptySecret)
        }

        let invalidSecret = makeCredential(totpSecret: "!!!not-base32!!!")
        #expect(throws: AutoTypeError.missingTOTP) {
            try AutoTypeSequence.expand(tokens: tokens, credential: invalidSecret)
        }
    }

    @Test func stripsControlCharactersFromExpandedFields() throws {
        let credential = makeCredential(
            username: "al\nice\r\t\u{007F}",
            password: "p\0a\u{001B}ss"
        )
        let tokens = try AutoTypeSequence.parse("{USERNAME}{TAB}{PASSWORD}")
        let actions = try AutoTypeSequence.expand(tokens: tokens, credential: credential)
        #expect(actions == [.text("alice"), .key(.tab), .text("pass")])
    }

    @Test func enforcesMaxExpandedCharacterCap() throws {
        let tokens = try AutoTypeSequence.parse("{PASSWORD}")
        let exact = makeCredential(password: String(repeating: "x", count: AutoTypeSequence.maxExpandedCharacters))
        let actions = try AutoTypeSequence.expand(tokens: tokens, credential: exact)
        #expect(actions == [.text(String(repeating: "x", count: AutoTypeSequence.maxExpandedCharacters))])

        let tooLong = makeCredential(password: String(repeating: "x", count: AutoTypeSequence.maxExpandedCharacters + 1))
        #expect(throws: AutoTypeError.expandedTooLong(limit: AutoTypeSequence.maxExpandedCharacters)) {
            try AutoTypeSequence.expand(tokens: tokens, credential: tooLong)
        }
    }

    @Test func resolvesPerCredentialCustomFieldOverride() {
        let custom = makeCredential(customFields: [
            CustomField(name: "Notes", value: "ignored"),
            CustomField(name: "  auto-type sequence  ", value: "   "),
            CustomField(name: "AUTO-TYPE SEQUENCE", value: "  {PASSWORD}{ENTER}  "),
        ])
        #expect(AutoTypeSequence.sequence(for: custom) == "{PASSWORD}{ENTER}")

        let fallback = makeCredential(customFields: [
            CustomField(name: "Other", value: "{USERNAME}"),
        ])
        #expect(AutoTypeSequence.sequence(for: fallback, fallback: "{USERNAME}{TAB}{PASSWORD}") == "{USERNAME}{TAB}{PASSWORD}")
    }

    @Test func utf16ChunksPreservesSurrogatePairAtBoundaryIndex19() {
        // 19 ASCII code units (indices 0...18) followed by a 2-unit UTF-16 surrogate pair
        // ("😀" = U+1F600 -> 0xD83D, 0xDE00 at indices 19 and 20) plus trailing ASCII "z".
        let prefix19 = String(repeating: "a", count: 19)
        let text = prefix19 + "😀z"
        let chunks = AutoTypeSequence.utf16Chunks(of: text, maxCodeUnits: 20)

        #expect(chunks.count == 2)
        #expect(chunks[0].count == 19)
        #expect(chunks[0] == Array(prefix19.utf16))
        #expect(chunks[1] == [0xD83D, 0xDE00, UInt16(UInt8(ascii: "z"))])

        let reconstructed = chunks.map { String(decoding: $0, as: UTF16.self) }.joined()
        #expect(reconstructed == text)
        for chunk in chunks {
            #expect(!String(decoding: chunk, as: UTF16.self).contains("\u{FFFD}"))
        }
    }

    @Test func utf16ChunksClampsMinSizeAndHandlesEdgeCases() {
        #expect(AutoTypeSequence.utf16Chunks(of: "", maxCodeUnits: 20).isEmpty)

        let exact20 = String(repeating: "k", count: 20)
        let singleChunk = AutoTypeSequence.utf16Chunks(of: exact20, maxCodeUnits: 20)
        #expect(singleChunk.count == 1)
        #expect(singleChunk[0].count == 20)

        // Clamped to >= 2 so every surrogate pair stays intact even when caller passes 1.
        let emojis = "🔐🔑🛡"
        let clampedChunks = AutoTypeSequence.utf16Chunks(of: emojis, maxCodeUnits: 1)
        #expect(clampedChunks.count == 3)
        #expect(clampedChunks.allSatisfy { $0.count == 2 })
        #expect(clampedChunks.map { String(decoding: $0, as: UTF16.self) }.joined() == emojis)
    }
}
