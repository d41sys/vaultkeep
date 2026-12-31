import Foundation
import Testing
@testable import VaultCore

/// The list can be ordered by title, by date changed and by date added.
@Suite struct LoginOrderTests {
    private let vault: UnlockedVault
    private let node = UUID()

    init() throws {
        let kdf = KDFParams(memoryKiB: 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
        vault = try UnlockedVault.create(password: "pw", kdf: kdf)
    }

    /// A login added at `time`, as it would arrive from a paired device.
    @discardableResult
    private func add(_ title: String, at time: UInt64) -> Credential {
        let login = Credential(id: UUID(), draft: CredentialDraft(title: title),
                               stamp: Stamp(millis: time, counter: 0, node: node))
        vault.merge([login])
        return login
    }

    private func titles(_ order: LoginOrder) -> [String] {
        vault.credentials.ordered(by: order).map(\.title.value)
    }

    private func edit(_ id: UUID, _ change: (inout CredentialDraft) -> Void) throws {
        var draft = CredentialDraft(try #require(vault[id]))
        change(&draft)
        try vault.update(id, to: draft)
    }

    @Test func datesAreNewestFirstAndTiesGoByTitle() {
        add("Delta", at: 1000)
        add("bravo", at: 3000)
        add("Charlie", at: 2000)
        add("Alpha", at: 2000)
        #expect(titles(.title) == ["Alpha", "bravo", "Charlie", "Delta"])
        #expect(titles(.dateChanged) == ["bravo", "Alpha", "Charlie", "Delta"])
        #expect(titles(.dateAdded) == ["bravo", "Alpha", "Charlie", "Delta"])
    }

    @Test func anEditChangesOnlyTheDateChanged() throws {
        let old = add("Old", at: 1000)
        add("New", at: 2000)
        try edit(old.id) { $0.notes = "again" }
        #expect(titles(.dateChanged) == ["Old", "New"])
        #expect(titles(.dateAdded) == ["New", "Old"])
    }

    @Test func aMergeWithAnotherDevicesEditKeepsTheDateAdded() {
        var theirs = add("Old", at: 1000)
        add("Middle", at: 2000)
        add("New", at: 4000)
        var draft = CredentialDraft(theirs)
        draft.username = "mai"
        _ = theirs.apply(draft, stamp: Stamp(millis: 3000, counter: 0, node: UUID()))
        vault.merge([theirs])
        #expect(titles(.dateChanged) == ["New", "Old", "Middle"])
        #expect(titles(.dateAdded) == ["New", "Middle", "Old"])
    }

    @Test func importedLoginsCountAsAddedAtTheImport() {
        add("Zulu", at: 1000)
        vault.apply(LoginBatch(added: ["Yankee", "Echo", "Mike"].map { CredentialDraft(title: $0) }))
        #expect(titles(.dateAdded) == ["Echo", "Mike", "Yankee", "Zulu"])
        #expect(titles(.dateChanged) == ["Echo", "Mike", "Yankee", "Zulu"])
    }

    @Test func restoredLoginsCountAsAddedAtTheRestore() {
        let backup = ["Yankee", "Echo"].map {
            Credential(id: UUID(), draft: CredentialDraft(title: $0, password: "x"),
                       stamp: Stamp(millis: 1000, counter: 0, node: node))
        }
        add("Zulu", at: 2000)
        vault.add(copying: backup)
        #expect(titles(.dateAdded) == ["Echo", "Yankee", "Zulu"])
    }

    @Test func fiveThousandLoginsAreOrderedWithoutAVisibleDelay() {
        vault.merge((0..<5000).map {
            Credential(id: UUID(), draft: CredentialDraft(title: "Login \($0)"),
                       stamp: Stamp(millis: UInt64($0 / 10), counter: 0, node: node))
        })
        let logins = vault.credentials
        var ordered: [Credential] = []
        // Processor time: on a busy Mac the time on the clock says nothing about this code.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for order in LoginOrder.allCases { ordered = logins.ordered(by: order) }
        #expect(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start < 1_000_000_000)
        #expect(ordered.count == 5000)
        #expect(ordered.first?.title.value == "Login 4990")
    }
}
