import Foundation
import Testing
import VaultCore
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
}
