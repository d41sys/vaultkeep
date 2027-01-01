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

    @Test(arguments: [ItemEdits.Change.setArchived(true), .setFavorite(true), .setDeleted(true), .addTag("x")])
    func aFailedSaveLeavesEveryItemAsItWas(change: ItemEdits.Change) async throws {
        let (session, ids) = try await session(with: logins(3))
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
}
