import Foundation
import Testing
@testable import VaultCore

@Suite struct UsernameGeneratorTests {
    private func vault(usernames: [String]) throws -> [Credential] {
        let vault = try UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
        for (index, username) in usernames.enumerated() {
            try vault.add(CredentialDraft(title: "Site \(index)", username: username, password: "p\(index)"))
        }
        return vault.items
    }

    @Test func everyKindGivesAnotherValueEachTime() throws {
        let words = (0..<50).map { _ in UsernameGenerator.words() }
        #expect(Set(words).count == 50)
        #expect(words.allSatisfy { $0.wholeMatch(of: /[a-z]+[0-9]{4}/) != nil })
        let tagged = try (0..<50).map { _ in try UsernameGenerator.plusAddress("ada@example.com") }
        #expect(Set(tagged).count == 50)
        #expect(tagged.allSatisfy { $0.wholeMatch(of: /ada\+[a-z2-9]{6}@example\.com/) != nil })
        let named = try (0..<50).map { _ in try UsernameGenerator.address(at: "example.com", website: "https://www.github.com/login") }
        #expect(Set(named).count == 50)
        #expect(named.allSatisfy { $0.wholeMatch(of: /github-[a-z2-9]{4}@example\.com/) != nil })
    }

    @Test(arguments: ["ada+old@example.com", "ada+old+older@example.com", " ada@Example.com\n"])
    func anAddressGetsOneTag(address: String) throws {
        let new = try UsernameGenerator.plusAddress(address, website: "shop.example.co.uk")
        #expect(new.wholeMatch(of: /ada\+example-[a-z2-9]{4}@example\.com/) != nil)
    }

    @Test(arguments: ["", "ada", "ada@", "@example.com", "+old@example.com", "a da@example.com", "ada@example", "ada@exa mple.com",
                      "ada@example..com", "ada.@example.com", "ada@-example.com", "a@b@example.com"])
    func aWrongAddressIsRefused(address: String) {
        #expect(throws: UsernameGenerator.Failure.invalidAddress) { try UsernameGenerator.plusAddress(address) }
    }

    @Test func aDomainMustBeOneThatCanBeTheirs() throws {
        #expect(try UsernameGenerator.address(at: " @Example.com").hasSuffix("@example.com"))
        for wrong in ["", "@", "example", "ada@example.com", "https://example.com"] {
            #expect(throws: UsernameGenerator.Failure.invalidDomain) { try UsernameGenerator.address(at: wrong) }
        }
        for taken in ["gmail.com", "hotmail.co.uk", "yahoo.co.uk", "outlook.fr", "icloud.com"] {
            #expect(throws: UsernameGenerator.Failure.publicProvider(taken)) { try UsernameGenerator.address(at: taken.uppercased()) }
        }
        #expect(throws: Never.self) { try UsernameGenerator.address(at: "live.example.com") }
    }

    @Test(arguments: [
        ("https://gist.github.com/login", "github"), ("shop.example.co.uk", "example"), ("my-bank.vn", "mybank"), ("t.co", "t"),
        ("localhost:8080", "localhost"), ("http://192.168.1.1", nil), ("xn--mnchen-3ya.de", "munchen"), ("пример.рф", nil), ("", nil),
    ] as [(String, String?)])
    func theNameOfAWebsite(website: String, word: String?) {
        #expect(UsernameGenerator.word(for: website) == word)
    }

    @Test func whatTheVaultUsesIsOffered() throws {
        let items = try vault(usernames: ["linh", "ada@example.com", "ada+shop@Example.com", "bob@gmail.com", "ada@gmail.com",
                                          "eve@gmail.com", "info@own.example", "shop@own.example", "INFO@own.example"])
        #expect(UsernameGenerator.usualAddress(in: items) == "ada@example.com")
        // Two names are not enough, and a provider's domain is never the person's own.
        #expect(UsernameGenerator.usualDomain(in: items) == nil)
        #expect(try UsernameGenerator.usualDomain(in: vault(usernames: ["a@own.example", "b@own.example", "c@own.example"])) == "own.example")
        #expect(UsernameGenerator.usualAddress(in: []) == nil)
    }
}
