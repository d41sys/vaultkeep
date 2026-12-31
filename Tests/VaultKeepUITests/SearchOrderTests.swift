import Foundation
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
        VaultItem.sections(logins, filter: filter, order: .title, search: search).flatMap(\.items).map(\.title)
    }

    /// Title and rows of every section but the tools, in the order by date changed after `edited` were, in turn.
    private func sections(after edited: [String], filter: VaultFilter = .all, search: String = "") throws -> [[String]] {
        var logins = logins
        for (time, title) in edited.enumerated() {
            let index = try #require(logins.firstIndex { $0.title.value == title })
            var draft = CredentialDraft(logins[index])
            draft.favorite = draft.favorite || title.hasPrefix("Git")
            draft.notes += "edited"
            _ = logins[index].apply(draft, stamp: Stamp(millis: UInt64.max - 100 + UInt64(time), counter: 0, node: UUID()))
        }
        return VaultItem.sections(logins, filter: filter, order: .dateChanged, search: search)
            .filter { $0.title != "Tools" }
            .map { [$0.title ?? ""] + $0.items.map(\.title) }
    }

    @Test func favoritesAndOtherLoginsAreEachInTheChosenOrder() throws {
        #expect(try sections(after: ["GitHub", "Clipboard", "Git work notes", "Ngân hàng"]) == [
            ["Favorites", "Git work notes", "GitHub"],
            ["Logins", "Ngân hàng", "Clipboard", "Bitbucket", "Đà Nẵng Travel"],
        ])
    }

    @Test func theOrderAppliesWithATagAndWithASearch() throws {
        #expect(try sections(after: ["Bitbucket", "GitHub"], filter: .tag("work")) == [["work", "GitHub"]])
        #expect(try sections(after: ["Bitbucket"], filter: .tag("Work")) == [["Work", "Bitbucket"]])
        #expect(try sections(after: ["Git work notes", "GitHub"], search: "git")
            == [["Results", "GitHub", "Git work notes"]])
        // Titles that begin with the search stay first, or Return would copy from a login that only has the text.
        #expect(try sections(after: ["Đà Nẵng Travel", "Git work notes"], search: "n")
            == [["Results", "Ngân hàng", "Git work notes", "Đà Nẵng Travel"]])
    }

    @Test func theChosenOrderSurvivesARestart() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "settings-\(UUID().uuidString)")
        let path = file.path(percentEncoded: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: path) }
        let defaults = try #require(UserDefaults(suiteName: path))
        #expect(defaults.loginOrder == .title)
        defaults.loginOrder = .dateAdded
        #expect(try #require(UserDefaults(suiteName: path)).loginOrder == .dateAdded)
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
