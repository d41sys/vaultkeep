import Foundation
import Testing
@testable import VaultCore
@testable import VaultKeepUI

/// The places have to be those a person counts, because a bank asks for "the 3rd and 7th character".
@Suite struct LargeSecretTests {
    private func characters(_ value: String) -> [LargeCharacter] {
        LargeSecret(label: "Password", item: "Mail", value: value).characters
    }

    @Test func everyCharacterHasItsPlace() {
        let value = "correct-Horse 9 battery#staple_0Ol1I?xyz"
        let shown = characters(value)
        #expect(value.count == 40)
        #expect(shown.map(\.position) == Array(1...40))
        #expect(shown.map(\.shown).joined().replacing("␣", with: " ") == value)
    }

    @Test func whatIsSeenAsOneCountsAsOne() {
        // The second ế is an e with two marks of its own.
        #expect(characters("ế\u{65}\u{302}\u{301}👨‍👩‍👧🇻🇳é9").map(\.position) == [1, 2, 3, 4, 5, 6])
        #expect(characters("a\r\nb").map(\.shown) == ["a", "↵", "b"])
    }

    @Test(arguments: [
        ("K", "capital k", LargeCharacter.Kind.letter), ("k", "k", .letter), ("Đ", "capital đ", .letter), ("7", "7", .digit),
        ("#", "number sign", .sign), (".", "dot", .sign), ("_", "underscore", .sign), (" ", "space", .sign),
    ])
    func aCharacterIsSpoken(character: Character, spoken: String, kind: LargeCharacter.Kind) {
        let shown = LargeCharacter(character, position: 3)
        #expect(shown.spoken == spoken)
        #expect(shown.kind == kind)
    }

    /// A space that is none, or a mark of no width, would otherwise be typed wrong or not at all.
    @Test func whatCannotBeSeenIsNamed() {
        #expect(characters("\u{A0}\u{200B}").map(\.shown) == ["U+00A0", "U+200B"])
        #expect(characters("\u{A0}\u{200B}").map(\.spoken) == ["no-break space", "zero width space"])
    }

    /// What is typed without the mark is another password.
    @Test func whatSticksToACharacterAndCannotBeSeenIsNamed() {
        let marks: [Unicode.Scalar] = ["\u{200C}", "\u{200D}", "\u{34F}", "\u{FE0F}"]
        for mark in marks {
            let shown = characters("a\(mark)b")
            #expect(shown.map(\.shown) == ["a", "b"])
            #expect(shown.map(\.hidden) == ["U+" + String(format: "%04X", mark.value), nil])
        }
        #expect(characters("K\u{200C}")[0].spoken == "capital k, followed by zero width non-joiner")
        #expect(characters("©\u{200D}®").map(\.hidden) == ["U+200D"])
        // An accent is seen, and so are the parts of an emoji.
        #expect(characters("\u{65}\u{301}👨‍👩‍👧❤️1️⃣🇻🇳👍🏽🏳️‍🌈🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}").allSatisfy { $0.hidden == nil })
        // An emoji hides what sticks to it as well as a letter does.
        for (text, shown, hidden) in [("🔑\u{200D}", "🔑", "U+200D"), ("🔑\u{200C}", "🔑", "U+200C"), ("❤️\u{FE0F}", "❤️", "U+FE0F"),
                                      ("👨‍👩‍👧\u{200D}", "👨‍👩‍👧", "U+200D")] {
            #expect(characters(text).map(\.shown) == [shown])
            #expect(characters(text).map(\.hidden) == [hidden])
        }
    }

    @Test func theMainSecretOfAnItem() throws {
        func secret(_ draft: CredentialDraft) throws -> LargeSecret? {
            let vault = try UnlockedVault.create(
                password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
            return LargeSecret(mainOf: vault.add(draft))
        }
        let card = try secret(CredentialDraft(title: "Card", kind: .card, card: CardDetails(number: "4111 1111 1111 1111")))
        #expect(card?.label == "Number")
        #expect(card?.characters.count == 16)
        #expect(try secret(CredentialDraft(title: "Mail", password: "pw"))?.label == "Password")
        #expect(try secret(CredentialDraft(title: "Mail", username: "linh")) == nil)
        #expect(try secret(CredentialDraft(title: "Router", notes: "text", kind: .note)) == nil)
    }
}
