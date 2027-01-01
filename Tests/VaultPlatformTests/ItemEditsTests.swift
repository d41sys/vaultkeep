import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

/// One change to several items: one save, one undo.
@MainActor
@Suite struct ItemEditsTests {
    let folder = TemporaryVaultFolder()

    /// An open vault with these items, saved.
    private func session(with drafts: [CredentialDraft]) async throws -> (VaultSession, [UUID]) {
        let vault = try UnlockedVault.create(password: TemporaryVaultFolder.password, kdf: TemporaryVaultFolder.kdf)
        let ids = drafts.map { vault.add($0).id }
        try folder.store.save(vault)
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return (session, ids)
    }

    /// The vault as its file holds it.
    private func saved() throws -> UnlockedVault {
        try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
    }

    private func logins(_ count: Int) -> [CredentialDraft] {
        (1...count).map { CredentialDraft(title: "Login \($0)", username: "u", password: "p\($0)") }
    }

    @Test func tenItemsAreArchivedInOneSaveAndOneUndoTakesThemAllBack() async throws {
        let (session, ids) = try await session(with: logins(12))
        let ten = Array(ids.prefix(10)), revision = session.revision
        let made = try await session.make(ItemEdits(.setArchived(true), of: ten))
        #expect(session.revision == revision + 1)
        #expect(made.ids == ten)
        #expect(Set(try saved().items.filter(\.archived.value).map(\.id)) == Set(ten))
        try await session.make(made.undo)
        #expect(session.revision == revision + 2)
        #expect(try saved().items.filter(\.archived.value).isEmpty)
        #expect(session.vault?.hasUnsavedChanges == false)
    }

    @Test func undoLeavesAnItemThatWasAsWantedBefore() async throws {
        var drafts = logins(3)
        drafts[1].favorite = true
        let (session, ids) = try await session(with: drafts)
        let made = try await session.make(ItemEdits(.setFavorite(true), of: ids))
        #expect(made.ids == [ids[0], ids[2]])
        try await session.make(made.undo)
        #expect(session.vault?.items.filter(\.favorite.value).map(\.id) == [ids[1]])
    }

    @Test func aRemovedTagGoesBackToItsPlaceInTheItemsThatHadIt() async throws {
        var drafts = logins(3)
        drafts[0].tags = ["a", "work", "z"]
        drafts[1].tags = ["work", "z"]
        drafts[2].tags = ["z"]
        let (session, ids) = try await session(with: drafts)
        let made = try await session.make(ItemEdits(.removeTag("work"), of: ids))
        #expect(ids.map { session.vault?[$0]?.tags.value } == [["a", "z"], ["z"], ["z"]])
        try await session.make(made.undo)
        #expect(ids.map { session.vault?[$0]?.tags.value } == [["a", "work", "z"], ["work", "z"], ["z"]])
    }

    @Test func undoOfAnAddedTagLeavesItWhereItWas() async throws {
        var drafts = logins(2)
        drafts[0].tags = ["work", "a"]
        let (session, ids) = try await session(with: drafts)
        let made = try await session.make(ItemEdits(.addTag("work"), of: ids))
        #expect(ids.map { session.vault?[$0]?.tags.value } == [["work", "a"], ["work"]])
        try await session.make(made.undo)
        #expect(ids.map { session.vault?[$0]?.tags.value } == [["work", "a"], []])
    }

    @Test func deletedItemsComeBackWhole() async throws {
        let (session, ids) = try await session(with: logins(3))
        let made = try await session.make(ItemEdits(.setDeleted(true), of: [ids[0], ids[1]]))
        #expect(try saved().recentlyDeleted.count == 2)
        #expect(try saved().items.map(\.id) == [ids[2]])
        // One of them was put back before the undo.
        try session.restore(ids[0])
        #expect(try await session.make(made.undo).ids == [ids[1]])
        #expect(try saved().items.count == 3)
        #expect(session.vault?[ids[1]]?.password.value == "p2")
    }

    @Test func undoKeepsWhatChangedSince() async throws {
        let (session, ids) = try await session(with: logins(2))
        let made = try await session.make(ItemEdits(.setArchived(true), of: ids))
        var draft = CredentialDraft(try #require(session.vault?[ids[0]]))
        draft.password = "new"
        try session.update(ids[0], to: draft)
        try await session.make(made.undo)
        #expect(session.vault?[ids[0]]?.password.value == "new")
        #expect(session.vault?[ids[0]]?.archived.value == false)
    }

    @Test(arguments: [ItemEdits.Change.setArchived(true), .setFavorite(true), .setDeleted(true), .addTag("x"),
                     .renameTag("t", to: "x")])
    func aFailedSaveLeavesEveryItemAsItWas(change: ItemEdits.Change) async throws {
        var drafts = logins(3)
        for index in drafts.indices { drafts[index].tags = ["t"] }
        let (session, ids) = try await session(with: drafts)
        let before = session.vault?.items
        try folder.setWritable(false)
        await #expect(throws: (any Error).self) { try await session.make(ItemEdits(change, of: ids)) }
        #expect(session.vault?.items == before)
        #expect(session.vault?.hasUnsavedChanges == false)
        try folder.setWritable(true)
        #expect(try saved().items == before)
    }

    @Test func aChangeMakesNoBackupOfItsOwn() async throws {
        let (session, ids) = try await session(with: logins(2))
        let before = try folder.store.backups().count
        for value in [true, false, true] { _ = try await session.make(ItemEdits(.setFavorite(value), of: ids)) }
        #expect(try folder.store.backups().count <= before + 1)
    }

    // MARK: A tag with another name

    private func tags(_ session: VaultSession, _ ids: [UUID]) -> [[String]] {
        ids.map { id in
            (session.vault?[id] ?? session.vault?.recentlyDeleted.first { $0.id == id })?.tags.value ?? ["gone"]
        }
    }

    @Test func aRenamedTagChangesEveryItemThatHasItAndNothingElse() async throws {
        var drafts = logins(4)
        drafts[0].tags = ["a", "work", "z"]
        drafts[1].tags = ["work", "job"]
        drafts[2].tags = ["z"]
        drafts[3].tags = ["job", "work"]
        drafts[3].archived = true
        let (session, ids) = try await session(with: drafts), before = session.vault?.items
        let made = try await session.make(ItemEdits(.renameTag("work", to: "job"), of: ids))

        #expect(made.ids == [ids[0], ids[1], ids[3]])
        #expect(tags(session, ids) == [["a", "job", "z"], ["job"], ["z"], ["job"]])
        #expect(try saved().items.map(\.password.value) == before?.map(\.password.value))

        try await session.make(made.undo)
        #expect(tags(session, ids) == drafts.map(\.tags))
    }

    /// A tag added and a tag removed since the change stay so.
    @Test func undoOfARenamedTagKeepsWhatChangedSince() async throws {
        var drafts = logins(2)
        drafts[0].tags = ["work"]
        drafts[1].tags = ["work"]
        let (session, ids) = try await session(with: drafts)
        let made = try await session.make(ItemEdits(.renameTag("work", to: "job"), of: ids))
        for (id, tags) in [(ids[0], ["new", "job"]), (ids[1], [])] {
            var draft = CredentialDraft(try #require(session.vault?[id]))
            draft.tags = tags
            try session.update(id, to: draft)
        }
        try await session.make(made.undo)
        #expect(tags(session, ids) == [["new", "work"], []])
    }

    @Test func aTagChangesInRecentlyDeletedWithoutPuttingTheItemBackOrKeepingItLonger() async throws {
        var drafts = logins(2)
        drafts[0].tags = ["work", "x"]
        let (session, ids) = try await session(with: drafts)
        // An older copy of the vault on another device.
        let other = try saved()
        try session.delete(ids[0])
        let day = try #require(session.vault?.recentlyDeleted.first).removalDate

        let made = try await session.make(ItemEdits(.renameTag("work", to: "job"), of: ids))
        #expect(tags(session, [ids[0]]) == [["job", "x"]])
        #expect(session.vault?.items.map(\.id) == [ids[1]])
        #expect(session.vault?.recentlyDeleted.map(\.removalDate) == [day])
        // The other device gets both, in whatever order it hears of them.
        _ = try other.absorb(folder.store.load())
        #expect(other.recentlyDeleted.map(\.tags.value) == [["job", "x"]])

        try await session.make(made.undo)
        #expect(tags(session, [ids[0]]) == [["work", "x"]])
        #expect(session.vault?.recentlyDeleted.map(\.removalDate) == [day])
        _ = try other.absorb(folder.store.load())
        #expect(other.recentlyDeleted.map(\.tags.value) == [["work", "x"]])

        try session.restore(ids[0])
        #expect(tags(session, [ids[0]]) == [["work", "x"]] && session.vault?.items.count == 2)
    }
}
