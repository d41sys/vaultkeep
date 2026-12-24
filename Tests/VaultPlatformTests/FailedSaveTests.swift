import Foundation
import Testing
@testable import VaultCore
import VaultPlatform

@MainActor
@Suite struct FailedSaveTests {
    let folder = TemporaryVaultFolder()

    /// An open vault with a login, "Not on disk", that could not be saved because the folder cannot be written.
    private func sessionWithAFailedSave() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        try folder.setWritable(false)
        try session.add(CredentialDraft(title: "Not on disk", username: "bob", password: "secret"))
        return session
    }

    private func titlesOnDisk() throws -> [String] {
        try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password).credentials.map(\.title.value)
    }

    // MARK: The warning

    @Test func theWarningStaysUntilASaveSucceeds() async throws {
        let start = Date()
        let session = try await sessionWithAFailedSave()
        let since = try #require(session.failedSave?.since)
        #expect(since >= start && since <= Date())
        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "Not on disk"])

        // A second change and a failed retry do not hide it, and it still counts from the first change at risk.
        try session.add(CredentialDraft(title: "Second", username: "carol", password: "secret"))
        #expect(throws: (any Error).self) { try session.save() }
        #expect(session.failedSave?.since == since)
        #expect(try titlesOnDisk() == ["Example"])

        try folder.setWritable(true)
        #expect(session.failedSave != nil)
        try session.save()
        #expect(session.failedSave == nil)
        #expect(try titlesOnDisk() == ["Example", "Not on disk", "Second"])
    }

    @Test func aGeneratedPasswordThatCannotBeStoredIsNotAChangeAtRisk() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let browser = BrowserCoordinator(session: session, keychainAccessGroup: nil, onChange: {})
        try browser.keepGeneratedPassword("stored", site: "https://example.com")
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try browser.keepGeneratedPassword("lost", site: "") }

        #expect(session.failedSave == nil)
        #expect(session.vault?.generatedPasswords.map(\.password) == ["stored"])
        session.lock()
        #expect(session.lostChanges == nil)
        #expect(try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
            .generatedPasswords.map(\.password) == ["stored"])
    }

    /// Another process, e.g. a second copy of the app, can add to the list while this one is open.
    @Test func aPasswordGeneratedElsewhereShowsAfterReloading() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        try folder.store.save(other, adding: other.newGeneratedPassword("elsewhere", site: ""))
        let revision = session.revision

        try session.reloadFromDisk()

        #expect(session.revision > revision)
        #expect(session.vault?.generatedPasswords.map(\.password) == ["elsewhere"])
    }

    /// Views re-render on `revision`, so a change that is only in memory must not look as if it was dropped.
    @Test func everyChangeInMemoryIsShownButAFailedRetryIsNotAChange() async throws {
        let session = try await sessionWithAFailedSave()

        var revision = session.revision
        try session.add(CredentialDraft(title: "Second", username: "carol", password: "secret"))
        #expect(session.revision > revision)

        // Sync retries on every revision: counting its failures would make it retry without a pause.
        revision = session.revision
        #expect(throws: (any Error).self) { try session.save() }
        #expect(session.revision == revision)
    }

    @Test func aFailedSaveWithNothingAtRiskIsNoWarning() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        try folder.setWritable(false)

        #expect(throws: (any Error).self) { try session.save() }

        #expect(session.failedSave == nil)
        session.lock()
        #expect(session.lostChanges == nil)
    }

    @Test func loginsReadFromTheFileAreNotAtRisk() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        for i in 0..<5 { other.add(CredentialDraft(title: "From the extension \(i)")) }
        try folder.store.save(other)

        try session.reloadFromDisk()
        try folder.setWritable(false)
        session.lock()

        #expect(session.lostChanges == nil)
    }

    @Test func theWarningGoesAwayWhenAnotherProcessReplacedTheChange() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let example = try #require(session.vault?.credentials.first)
        try folder.setWritable(false)
        var draft = CredentialDraft(example)
        draft.username = "from the app"
        try session.update(example.id, to: draft)
        #expect(session.failedSave != nil)

        try folder.setWritable(true)
        let other = try UnlockedVault.open(folder.store.load(), password: TemporaryVaultFolder.password)
        for name in ["first", "second"] {
            draft.username = name
            try other.update(example.id, to: draft)
        }
        try folder.store.save(other)
        try session.reloadFromDisk()

        #expect(session.vault?.credentials.map(\.username.value) == ["second"])
        #expect(session.failedSave == nil)
        session.lock()
        #expect(session.lostChanges == nil)
    }

    // MARK: Locking

    @Test(arguments: Lock.allCases) func everyLockTriesToSaveAgain(_ lock: Lock) async throws {
        let session = try await sessionWithAFailedSave()
        try folder.setWritable(true)

        try lock.perform(on: session)

        #expect(session.isLocked)
        #expect(session.failedSave == nil)
        #expect(session.lostChanges == nil)
        #expect(try titlesOnDisk() == ["Example", "Not on disk"])
    }

    @Test func theUserIsAskedBeforeALockThatLosesChanges() async throws {
        let session = try await sessionWithAFailedSave()

        #expect(throws: (any Error).self) { try session.lockAfterSaving() }

        // The user cancels: nothing happened, and the change can still be saved.
        #expect(session.failedSave != nil)
        try folder.setWritable(true)
        try session.lockAfterSaving()
        #expect(session.isLocked)
        #expect(try titlesOnDisk() == ["Example", "Not on disk"])
    }

    @Test func aLockTheUserConfirmedIsNotReportedAgain() async throws {
        let session = try await sessionWithAFailedSave()

        session.lockDiscardingChanges()

        #expect(session.isLocked)
        #expect(session.failedSave == nil)
        #expect(session.lostChanges == nil)
        #expect(try titlesOnDisk() == ["Example"])
    }

    /// A lock during an unlock has nothing to save and must still win.
    @Test func theUsersLockWinsOverAnUnlock() async throws {
        try folder.saveExampleVault()
        let session = folder.session()

        let result = await interrupt({ try await session.unlock(password: TemporaryVaultFolder.password) },
                                     with: { try? session.lockAfterSaving() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
    }

    // MARK: Lost changes

    @Test(arguments: [Lock.automatic, .idle])
    func anAutomaticLockStillLocksAndReportsWhatWasLost(_ lock: Lock) async throws {
        let session = try await sessionWithAFailedSave()
        let since = try #require(session.failedSave?.since)

        try lock.perform(on: session)

        #expect(session.isLocked)
        #expect(session.failedSave == nil)
        let lost = try #require(session.lostChanges)
        #expect(lost.since == since)
        #expect(lost.until >= since && lost.until <= Date())
    }

    @Test func lostChangesAreReportedUntilTheUserDismissesThem() async throws {
        let session = try await sessionWithAFailedSave()
        session.lock()
        let lost = try #require(session.lostChanges)

        // Neither locking again, unlocking, a successful save nor a restart of the app takes the message away.
        session.lock()
        try folder.setWritable(true)
        try await session.unlock(password: TemporaryVaultFolder.password)
        try session.save()
        #expect(session.lostChanges == lost)
        #expect(folder.session().lostChanges == lost)

        session.dismissLostChanges()
        #expect(session.lostChanges == nil)
        #expect(folder.session().lostChanges == nil)
    }

    @Test func aSecondLossIsAddedToTheFirst() async throws {
        let session = try await sessionWithAFailedSave()
        session.lock()
        let first = try #require(session.lostChanges)

        try await session.unlock(password: TemporaryVaultFolder.password)
        try session.add(CredentialDraft(title: "Lost too"))
        session.lock()

        #expect(session.lostChanges?.since == first.since)
        #expect(try #require(session.lostChanges).until > first.until)
    }
}

/// The ways a vault that is open gets locked.
enum Lock: CaseIterable {
    /// `automatic` is what sleep, the lock screen and a session switch call.
    case byTheUser, confirmedByTheUser, automatic, idle

    @MainActor func perform(on session: VaultSession) throws {
        switch self {
        case .byTheUser: try session.lockAfterSaving()
        case .confirmedByTheUser: session.lockDiscardingChanges()
        case .automatic: session.lock()
        case .idle:
            session.autoLockInterval = .zero
            session.lockIfIdle()
        }
    }
}
