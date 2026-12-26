import Testing
@testable import VaultCore
@testable import VaultKeepUI

/// Return copies the password of the first row, or opens it if it is a tool.
@Suite struct SearchOrderTests {
    private let logins: [Credential]

    init() throws {
        let kdf = KDFParams(memoryKiB: 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
        let vault = try UnlockedVault.create(password: "pw", kdf: kdf)
        for draft in [
            CredentialDraft(title: "Đà Nẵng Travel", urls: ["https://danang.example"], username: "ngan"),
            CredentialDraft(title: "Bitbucket", username: "a", tags: ["Work"]),
            CredentialDraft(title: "GitHub", username: "b", tags: ["work"]),
            CredentialDraft(title: "Git work notes", username: "c"),
            CredentialDraft(title: "Ngân hàng", username: "d"),
            CredentialDraft(title: "Clipboard", urls: ["https://paste.example"], username: "e"),
        ] { vault.add(draft) }
        logins = vault.credentials
    }

    private func rows(_ search: String, filter: VaultFilter = .all) -> [String] {
        VaultItem.sections(logins, filter: filter, search: search).flatMap(\.items).map(\.title)
    }

    @Test func titlesThatBeginWithTheSearchComeFirst() {
        for search in ["ngan", "Ngân", "NGA\u{302}N", " ngan "] {
            #expect(rows(search) == ["Ngân hàng", "Đà Nẵng Travel"])
        }
        #expect(rows("ngan  hang") == ["Ngân hàng"])
        #expect(rows("da nang") == ["Đà Nẵng Travel"])
        // Both words are in both; the tag alone does not put GitHub first.
        #expect(rows("git work") == ["Git work notes", "GitHub"])
        #expect(rows("git xyz").isEmpty)
    }

    @Test func aToolTypedByNameComesBeforeLoginsThatOnlyHaveTheText() {
        for search in ["paste", "Pasté", "paste &"] { #expect(rows(search).first == "Paste & Parse") }
        #expect(rows("paste") == ["Paste & Parse", "Clipboard"])
        // Not named: "Generated Passwords" has the text further on.
        #expect(rows("work") == ["Bitbucket", "Git work notes", "GitHub"])
        #expect(rows("paste", filter: .tag("work")).isEmpty)
    }
}
