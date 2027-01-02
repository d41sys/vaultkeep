import Foundation
import Testing
@testable import VaultCore
@testable import VaultKeepUI

/// A kept search chosen in the filter menu.
@Suite struct KeptSearchFilterTests {
    private let vault: UnlockedVault
    private let search = KeptSearch(name: "Work, no code", text: "tag:work -has:code")

    init() throws {
        vault = try UnlockedVault.create(
            password: "pw", kdf: KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: randomBytes(16)))
        for draft in [
            CredentialDraft(title: "GitHub", username: "ada", tags: ["Work"]),
            CredentialDraft(title: "Payroll", username: "ada", totpSecret: "JBSWY3DPEHPK3PXP", tags: ["work"]),
            CredentialDraft(title: "Router", tags: ["work"], favorite: true, kind: .note),
            CredentialDraft(title: "Visa", kind: .card),
            CredentialDraft(title: "Old Job", username: "ada", tags: ["work"], archived: true),
        ] { vault.add(draft) }
    }

    private func sections(_ filter: VaultFilter, search: String = "") -> [[String]] {
        VaultItem.sections(vault.items, filter: filter, order: .title, search: search)
            .map { [$0.title ?? ""] + $0.items.map(\.title) }
    }

    private func count(_ search: KeptSearch) async -> Int? {
        await KeptSearchSheets.counts(of: [search], in: vault.items)[search.id]
    }

    @Test func itsPageHasWhatItFindsAndTypingSearchesWithinIt() {
        #expect(sections(.kept(search)) == [["Work, no code", "GitHub", "Router"]])
        #expect(sections(.kept(search), search: "ada") == [["Results", "GitHub"]])
        // Neither what it does not find nor a tool.
        #expect(sections(.kept(search), search: "pay").isEmpty)
        #expect(sections(.kept(search), search: "paste").isEmpty)
    }

    @Test func archivedItemsAreFoundOnlyIfItAsksForThem() {
        #expect(sections(.kept(KeptSearch(name: "Left", text: "is:archived ada"))) == [["Left", "Old Job"]])
        #expect(sections(.kept(KeptSearch(name: "Job", text: "job"))).isEmpty)
    }

    @Test func aNewItemThatFitsShowsAtOnceAndIsCounted() async {
        #expect(await count(search) == 2)
        let new = vault.add(CredentialDraft(title: "Chat", username: "ada", tags: ["work"]))
        #expect(sections(.kept(search)) == [["Work, no code", "Chat", "GitHub", "Router"]])
        #expect(await count(search) == 3)
        // The page stays when such an item was just saved, and gives way to another one.
        #expect(VaultFilter.kept(search).showing(new) == .kept(search))
        #expect(VaultFilter.kept(search).showing(vault.add(CredentialDraft(title: "Zoo"))) == .all)
    }

    @Test func thePageSaysWhyItIsEmpty() {
        let gone = KeptSearch(name: "Side", text: "tag:\"Side Job\" ada")
        #expect(sections(.kept(gone)).isEmpty)
        #expect(VaultFilter.kept(gone).emptyTitle(for: vault.items) == "No item has the tag “Side Job” any more")
        // An archived item still has the tag.
        let other = KeptSearch(name: "Other", text: "tag:work zebra")
        #expect(VaultFilter.kept(other).emptyTitle(for: vault.items) == "No item fits this search now")
    }

    @Test func aTagThatIsRemovedEmptiesThePageWithAReason() {
        #expect(!sections(.kept(search)).isEmpty)
        for item in vault.items {
            var draft = CredentialDraft(item)
            draft.tags = []
            _ = try? vault.update(item.id, to: draft)
        }
        #expect(sections(.kept(search)).isEmpty)
        #expect(VaultFilter.kept(search).emptyTitle(for: vault.items) == "No item has the tag “work” any more")
    }

    /// What is on screen is what is kept, whatever the filter was.
    @Test func aSearchWithinAFilterIsKeptWithTheFilter() throws {
        let filters: [VaultFilter] = [.all, .favorites, .kind(.note), .kind(.card), .archive, .tag("work"), .kept(search)]
        for (filter, typed) in zip(filters, ["ada", "router", "router", "visa", "job", "router", "ada"]) {
            let kept = KeptSearch(name: "Mine", text: filter.words(with: typed))
            let found = filter.shown(of: vault.items).filter { $0.matches(typed) }.map(\.title.value)
            #expect(!found.isEmpty)
            #expect(kept.items(among: vault.items).map(\.title.value) == found, "\(kept.text)")
        }
        #expect(VaultFilter.all.words(with: "tag:work -has:code") == "tag:work -has:code")
    }

    @Test func withTwentyKeptItSaysSoInsteadOfAskingForAName() {
        var state = KeptSearchState()
        let twenty = (1...20).map { KeptSearch(name: "\($0)", text: "a") }
        state.startKeeping("bank", beside: twenty)
        #expect(state.saysFull && state.sheet == nil && state.isOpen)
        state = KeptSearchState()
        state.startKeeping("bank", beside: Array(twenty.dropLast()))
        #expect(!state.saysFull && state.sheet?.id == "name")
    }
}
