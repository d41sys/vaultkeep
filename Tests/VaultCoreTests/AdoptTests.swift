import Foundation
import Testing
@testable import VaultCore

@Suite struct AdoptTests {
    /// A peer that was told of a higher number asks only for what comes after it.
    @Test func aChangeAdoptedUnderAnOldNumberIsStillSentToPeers() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let edited = vault.add(CredentialDraft(title: "A", password: "old")).id
        let other = vault.add(CredentialDraft(title: "B")).id
        let copy = try UnlockedVault.open(try vault.serialized(), password: "pw")
        let before = copy.sequence
        try copy.update(edited, to: CredentialDraft(title: "A", password: "new"))
        for password in ["1", "2"] { try vault.update(other, to: CredentialDraft(title: "B", password: password)) }
        let told = vault.sequence

        vault.adopt(copy.saved(since: before))

        #expect(vault.changes(since: told).map(\.id) == [edited])
        #expect(vault[edited]?.password.value == "new")
    }
}
