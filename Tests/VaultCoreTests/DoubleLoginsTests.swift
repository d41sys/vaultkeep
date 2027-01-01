import Foundation
import Testing
@testable import VaultCore

@Suite struct DoubleLoginsTests {
    private let vault = try! UnlockedVault.create(password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1,
                                                                                salt: Data(repeating: 1, count: 16)))

    @discardableResult
    private func add(_ title: String, _ username: String = "ada", _ urls: [String] = ["https://shop.example"],
                     password: String = "p", edit: (inout CredentialDraft) -> Void = { _ in }) -> Credential {
        var draft = CredentialDraft(title: title, urls: urls, username: username, password: password)
        edit(&draft)
        return vault.add(draft)
    }

    private func groups() -> [Set<String>] {
        DoubleLogins.groups(of: vault.credentials).map { Set($0.logins.map(\.title.value)) }
    }

    @Test func oneUsernameOnOneSiteIsAGroup() {
        add("A")
        add("B", " ADA ", ["https://www.shop.example/login"])
        add("Other user", "bob")
        add("Other site", "ada", ["https://shop.example.net"])
        add("Other port", "ada", ["https://shop.example:8443"])
        add("No site", "ada", [])
        add("Archived") { $0.archived = true }
        #expect(groups() == [["A", "B"]])
    }

    /// Two subdomains are one account only through a login for the domain of both.
    @Test func aDomainJoinsItsSubdomains() {
        add("Mail", "ada", ["https://mail.shop.example"])
        add("Docs", "ada", ["https://docs.shop.example"])
        #expect(groups().isEmpty)
        add("All", "ada", ["http://shop.example"])
        #expect(groups() == [["Mail", "Docs", "All"]])
    }

    @Test func theNewestPasswordIsFirst() {
        let old = add("Old"), new = add("New")
        #expect(DoubleLogins.groups(of: vault.credentials).first?.logins.map(\.id) == [new.id, old.id])
    }

    @Test func fiveThousandLoginsOfOneAddressAreGroupedQuickly() {
        let logins = (0..<5000).map { index in
            add("\(index)", "ada@example.com", ["https://a.b.site\(index / 2).example"])
        }
        let start = ContinuousClock.now
        #expect(DoubleLogins.groups(of: logins).count == 2500)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    private func join(_ others: [Credential], into kept: Credential, joiningCodes: Bool = false) throws -> LoginJoin {
        let (batch, join) = try #require(vault.join(others.map(\.id), into: kept.id, joiningCodes: joiningCodes))
        vault.apply(batch)
        return join
    }

    @Test func theLoginThatStaysGetsWhatTheOthersHaveAndUndoBringsThemBack() throws {
        let kept = add("Shop", password: "new") { $0.tags = ["a"]; $0.notes = "mine" }
        let other = add("Shop 2", "Ada", ["https://shop.example", "https://pay.shop.example"], password: "old") {
            $0.tags = ["a", "b"]
            $0.notes = "theirs"
            $0.favorite = true
            $0.totpSecret = "JBSWY3DPEHPK3PXP"
            $0.customFields = [CustomField(name: "Number", value: "7", isSecret: false)]
        }
        let before = CredentialDraft(kept)
        let made = try join([other], into: kept)

        let joined = try #require(vault[kept.id])
        #expect(joined.title.value == "Shop" && joined.username.value == "ada" && joined.password.value == "new")
        #expect(joined.urls.value == ["https://shop.example", "https://pay.shop.example"])
        #expect(joined.tags.value == ["a", "b"] && joined.notes.value == "mine\n\ntheirs" && joined.favorite.value)
        #expect(joined.totpSecret.value == "JBSWY3DPEHPK3PXP" && joined.customFields.value.map(\.value) == ["7"])
        #expect(joined.passwordHistory.map(\.password) == ["old"])
        #expect(vault.items.map(\.id) == [kept.id] && vault.recentlyDeleted.map(\.id) == [other.id])

        // What changed since stays.
        var draft = CredentialDraft(joined)
        draft.notes = "written since"
        try vault.update(kept.id, to: draft)
        vault.apply(vault.undo(made))
        var expected = before
        expected.notes = "written since"
        #expect(CredentialDraft(try #require(vault[kept.id])) == expected)
        #expect(vault[other.id].map(CredentialDraft.init) == CredentialDraft(other))
        #expect(vault.recentlyDeleted.isEmpty)
    }

    @Test func severalCodesAreJoinedOnlyWhenTheUserAgrees() throws {
        let kept = add("A") { $0.totpSecret = "JBSWY3DPEHPK3PXP" }
        let other = add("B") { $0.totpSecret = "GEZDGNBVGY3TQOJQ" }
        #expect(vault.join([other.id], into: kept.id, joiningCodes: false) == nil)
        _ = try join([other], into: kept, joiningCodes: true)
        let joined = try #require(vault[kept.id])
        #expect(joined.totpSecret.value == "JBSWY3DPEHPK3PXP")
        #expect(joined.customFields.value.contains { $0.value == "GEZDGNBVGY3TQOJQ" && $0.isSecret })
    }

    @Test func whatTheLoginCannotTakeIsSaid() {
        let kept = add("A"), other = add("B", "ada", ["http://old.shop.example", "https://shop.example"])
        let joined = JoinedLogin(keeping: kept, with: [other])
        #expect(joined.leftOut == [.address("http://old.shop.example")] && joined.draft.urls == ["https://shop.example"])
    }

    /// A full history takes the password in use of the other login, if it has any room, before its old ones.
    @Test func aHistoryWithOneFreePlaceTakesThePasswordInUse() throws {
        let kept = add("A", password: "a0"), other = add("B", password: "b0")
        for index in 1..<Credential.historyLimit { try change(kept.id, to: "a\(index)") }
        for index in 1...2 { try change(other.id, to: "b\(index)") }
        let joined = JoinedLogin(keeping: try #require(vault[kept.id]), with: [try #require(vault[other.id])])
        #expect(joined.oldPasswords.map(\.password) == ["b2"] && joined.leftOut == [.oldPasswords(2)])
    }

    private func change(_ id: UUID, to password: String) throws {
        var draft = CredentialDraft(try #require(vault[id]))
        draft.password = password
        try vault.update(id, to: draft)
    }

    @Test func nothingHappensWithoutOneOfTheLogins() throws {
        let kept = add("A"), other = add("B")
        try vault.moveToTrash(other.id)
        #expect(vault.join([other.id], into: kept.id, joiningCodes: false) == nil)
        #expect(vault.join([], into: kept.id, joiningCodes: false) == nil)
        #expect(vault.join([kept.id], into: kept.id, joiningCodes: false) == nil)
    }
}
