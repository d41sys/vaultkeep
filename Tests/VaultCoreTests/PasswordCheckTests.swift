import Foundation
import Testing
@testable import VaultCore

/// What Password Check finds in a list of logins.
@Suite struct PasswordCheckTests {
    private let vault: UnlockedVault

    init() throws {
        vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                        salt: randomBytes(16)))
    }

    @discardableResult
    private func add(_ title: String, _ password: String, username: String = "", url: String = "") -> UUID {
        vault.add(CredentialDraft(title: title, urls: url.isEmpty ? [] : [url], username: username, password: password)).id
    }

    private func check(_ answers: [String: Int] = [:]) -> PasswordCheck {
        PasswordCheck(vault.credentials, answers: Dictionary(uniqueKeysWithValues: answers.map { (Data($0.utf8), $1) }))
    }

    private func titles(_ logins: [Credential]) -> [String] { logins.map(\.title.value) }

    @Test func weakPasswordsAreListedWithTheLoginTheyBelongTo() {
        add("A", "Password123!")
        add("B", "mai12345", username: "mai")
        add("C", "netflix1!", url: "https://www.netflix.com")
        add("D", "k7#Qv-9pLw2x", username: "mai")
        add("E", "abc")
        #expect(titles(check().weak.map(\.login)) == ["A", "B", "C", "E"])
        #expect(check().weak.map(\.strength.guess) == [.commonPassword, .ownName, .ownName, nil])
    }

    @Test func loginsWithOnePasswordAreOneGroupUntilOneChanges() throws {
        let first = add("A", "k7#Qv-9pLw2x")
        add("B", "other-R4ndom-one")
        add("C", "k7#Qv-9pLw2x")
        add("D", "k7#Qv-9pLw2x ")
        #expect(check().reused.map(titles) == [["A", "C"]])

        var draft = CredentialDraft(try #require(vault[first]))
        draft.password = "n3w-R4ndom-value"
        try vault.update(first, to: draft)
        #expect(check().reused.isEmpty)
    }

    /// A website gets the bytes, and so does the hash.
    @Test func anotherUnicodeSpellingIsAnotherPassword() {
        add("A", "Ng\u{E2}n-k7#Qv-9p")
        add("B", "Nga\u{302}n-k7#Qv-9p")
        #expect(check().reused.isEmpty)
        #expect(check().total == 2)
        #expect(titles(check(["Ng\u{E2}n-k7#Qv-9p": 3]).exposed.map(\.login)) == ["A"])
        #expect(check(["Ng\u{E2}n-k7#Qv-9p": 3]).unchecked == 1)
    }

    @Test func loginsWithoutAPasswordAndDeletedOnesDoNotCount() throws {
        add("A", "")
        add("B", "")
        let gone = add("C", "abc")
        try vault.delete(gone)
        #expect(check().reused.isEmpty)
        #expect(check().weak.isEmpty)
        #expect(check().total == 0)
    }

    @Test func anAnswerIsForThePasswordAndNotForTheLogin() throws {
        let id = add("A", "k7#Qv-9pLw2x")
        add("B", "k7#Qv-9pLw2x")
        add("C", "other-R4ndom-one")
        let answers = ["k7#Qv-9pLw2x": 12, "other-R4ndom-one": 0]
        #expect(titles(check(answers).exposed.map(\.login)) == ["A", "B"])
        #expect(check(answers).exposed.map(\.count) == [12, 12])
        #expect(check(answers).total == 2)
        #expect(check(answers).unchecked == 0)

        var draft = CredentialDraft(try #require(vault[id]))
        draft.password = "n3w-R4ndom-value"
        try vault.update(id, to: draft)
        #expect(titles(check(answers).exposed.map(\.login)) == ["B"])
        #expect(check(answers).unchecked == 1)
    }
}
