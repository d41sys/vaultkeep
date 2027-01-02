import Foundation
import Testing
@testable import VaultCore
@testable import VaultKeepUI

@Suite struct ItemComparisonTests {
    @Test func onlyWhatDiffersIsCompared() {
        var a = CredentialDraft(title: "Shop", urls: ["https://a.example"], username: "ada", password: "1")
        a.customFields = [CustomField(name: "PIN", value: "1", isSecret: true), CustomField(name: "Note", value: "x", isSecret: false),
                          CustomField(name: "PIN", value: "2", isSecret: true)]
        var b = a
        b.password = "2"
        b.customFields.removeLast()
        b.customFields.append(CustomField(name: "New", value: "n", isSecret: false))
        let rows = ComparedValue.differences(between: [a, b])
        #expect(rows.map(\.label) == ["Password", "PIN", "New"])
        #expect(rows.map(\.values) == [["1", "2"], ["2", ""], ["", "n"]])
        #expect(rows.map(\.isSecret) == [true, true, false])
        #expect(ComparedValue.differences(between: [a, a]).isEmpty)
    }

    @Test func aGroupThatIsNoDoubleStaysHiddenUntilAnotherLoginJoinsIt() throws {
        let name = "ItemComparisonTests-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = try UnlockedVault.create(password: "pw", kdf: .init(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16)))
        func add() { vault.add(CredentialDraft(title: "A", urls: ["https://a.example"], username: "ada", password: "1")) }
        func shown() -> Int { DoubleLogins.groups(of: vault.credentials).without(defaults.notDoubles).count }
        add(); add()
        #expect(shown() == 1)
        defaults.notDoubles = DoubleLogins.groups(of: vault.credentials).map(\.ids)
        #expect(shown() == 0)
        add()
        #expect(shown() == 1)
    }

    @Test func valuesAreCopiedOneByOne() {
        var old = CredentialDraft(title: "Shop", urls: ["https://a.example"], username: "ada", password: "1", tags: ["x"])
        old.customFields = ["A", "B", "C"].map { CustomField(name: $0, value: $0) }
        var now = CredentialDraft(title: "Shop", urls: [], username: "bob", password: "2", notes: "new")
        now.customFields = [CustomField(name: "N", value: "1"), CustomField(name: "N", value: "2"), CustomField(name: "B", value: "b")]
        now.favorite = true
        let rows = ComparedValue.differences(between: [old, now])
        #expect(ComparedValue.copy(rows, from: old, to: now) == old)
        var some = now
        some.username = "ada"
        #expect(ComparedValue.copy(rows.filter { $0.label == "Username" }, from: old, to: now) == some)
    }

    @Test(arguments: [
        ([("PIN", "1"), ("PIN", "2")], []),
        ([("PIN", "1"), ("PIN", "2"), ("PIN", "3")], [("PIN", "1")]),
        ([("A", "a"), ("B", "b"), ("C", "c")], []),
        ([("A", "a"), ("PIN", "1"), ("B", "b"), ("PIN", "2")], [("PIN", "9"), ("N", "n"), ("N", "m")]),
    ] as [([(String, String)], [(String, String)])])
    func allFieldsComeBackInTheirOrder(old: [(String, String)], now: [(String, String)]) {
        func draft(_ fields: [(String, String)]) -> CredentialDraft {
            CredentialDraft(title: "Shop", customFields: fields.map { CustomField(name: $0.0, value: $0.1, isSecret: true) })
        }
        let rows = ComparedValue.differences(between: [draft(old), draft(now)])
        #expect(ComparedValue.copy(rows, from: draft(old), to: draft(now)).customFields == draft(old).customFields)
    }

    @Test func aBackupTellsWhichItemsChangedSinceIfItIsOfThisVault() throws {
        let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))
        let vault = try UnlockedVault.create(password: "pw", kdf: kdf)
        let ids = ["Same", "Note changed", "Lost", "Changed and back"].map { vault.add(CredentialDraft(title: $0, username: $0, password: "1")).id }
        let backup = try UnlockedVault.open(vault.serialized(), password: "pw")
        func set(_ index: Int, notes: String) throws {
            var draft = CredentialDraft(try #require(vault[ids[index]]))
            draft.notes = notes
            try vault.update(ids[index], to: draft)
        }
        try set(1, notes: "n"); try set(3, notes: "n"); try set(3, notes: "")
        try vault.delete(ids[2])
        var contents = BackupContents(backup, comparedTo: vault)
        #expect(contents.changed == [ids[1]])
        #expect(contents.items.prefix(2).map(\.id) == [ids[2], ids[1]])
        try set(1, notes: "")
        contents.compare(to: vault)
        #expect(contents.changed.isEmpty)

        let other = try UnlockedVault.create(password: "pw", kdf: kdf)
        #expect(BackupContents(backup, comparedTo: other).changed.isEmpty)
    }
}
