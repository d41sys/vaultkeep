import Foundation
import Testing
import VaultCore
@testable import VaultPlatform

@MainActor
struct RecentItemsTests {
    let folder = TemporaryVaultFolder()
    let defaults = UserDefaults(suiteName: "vaultkeep-tests-\(UUID().uuidString)")!
    let session: VaultSession
    let recent: RecentItems

    init() async throws {
        try folder.saveExampleVault()
        session = folder.session()
        recent = RecentItems(session: session, defaults: defaults)
        try await session.unlock(password: TemporaryVaultFolder.password)
    }

    private func add(_ title: String) throws -> UUID {
        try session.add(CredentialDraft(title: title, password: "blue-Kettle-7")).id
    }

    @Test func theLastUsedComesFirstAndOnce() throws {
        let mail = try add("Mail"), bank = try add("Bank")
        recent.noteUse(of: mail)
        recent.noteUse(of: bank)
        recent.noteUse(of: mail)
        #expect(recent.ids == [mail, bank])
    }

    @Test func theListSurvivesARestartAndIsReadableOnlyWhileUnlocked() async throws {
        let mail = try add("Mail")
        recent.noteUse(of: mail)
        session.lock()
        #expect(recent.ids.isEmpty)

        let next = folder.session()
        let after = RecentItems(session: next, defaults: defaults)
        #expect(after.ids.isEmpty)
        try await next.unlock(password: TemporaryVaultFolder.password)
        #expect(after.ids == [mail])

        let kept = try #require(defaults.data(forKey: "VaultKeepRecentItems"))
        #expect(kept.range(of: Data(mail.uuidString.utf8)) == nil)
    }

    @Test func aListOfAnotherVaultIsNoneHere() async throws {
        let other = TemporaryVaultFolder()
        let another = other.session()
        try await another.createVault(password: "another", enableBiometrics: false, kdf: TemporaryVaultFolder.kdf)
        recent.noteUse(of: try add("Mail"))
        #expect(RecentItems(session: another, defaults: defaults).ids.isEmpty)
    }

    @Test func offForgetsTheListAndKeepsNothing() throws {
        let mail = try add("Mail")
        recent.noteUse(of: mail)
        recent.isOn = false
        #expect(recent.ids.isEmpty)
        recent.noteUse(of: mail)
        #expect(defaults.data(forKey: "VaultKeepRecentItems") == nil)
        #expect(!RecentItems(session: session, defaults: defaults).isOn)
        recent.isOn = true
        #expect(recent.ids.isEmpty)
    }

    @Test func clearForgetsTheListAndGoesOn() throws {
        let mail = try add("Mail"), bank = try add("Bank")
        recent.noteUse(of: mail)
        recent.clear()
        #expect(recent.ids.isEmpty)
        recent.noteUse(of: bank)
        #expect(recent.ids == [bank])
    }

    @Test func onlyLoginsInUseAreNoted() throws {
        let gone = try add("Gone")
        try session.delete(gone)
        recent.noteUse(of: gone)
        recent.noteUse(of: UUID())
        #expect(recent.ids.isEmpty)
    }
}
