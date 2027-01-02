import Foundation
import Testing
@testable import VaultCore

/// Swift takes "é" and "e" with a combining accent for the same. A server does not.
@Suite struct SpellingTests {
    private static let composed = "caf\u{E9}", combined = "cafe\u{301}"

    private static func draft(_ text: String) -> [CredentialDraft] {
        [CredentialDraft(title: text), CredentialDraft(title: "T", username: text), CredentialDraft(title: "T", notes: text),
         CredentialDraft(title: "T", customFields: [.init(name: "Key", value: text, isSecret: true)]),
         CredentialDraft(title: "T", customFields: [.init(name: text, value: "v")]),
         CredentialDraft(title: "T", tags: [text]), CredentialDraft(title: "T", kind: .card, card: .init(pin: text))]
    }

    @Test func everyTextIsSavedInItsNewSpelling() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: .init(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
        for (old, new) in zip(Self.draft(Self.composed), Self.draft(Self.combined)) {
            #expect(new.differs(from: old) && !new.differs(from: new))
            let id = vault.add(old).id
            try vault.update(id, to: new)
            let saved = CredentialDraft(try #require(vault[id]))
            #expect(!saved.differs(from: new), "\(new)")
        }
    }
}
