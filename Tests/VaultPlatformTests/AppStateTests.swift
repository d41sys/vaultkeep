import Foundation
import Testing
@testable import VaultCore
@testable import VaultPlatform

/// What the app has to know while no window shows it.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct AppStateTests {
    let folder = TemporaryVaultFolder()

    private func unlocked() async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    @Test func choosingAShorterAutoLockTimeDoesNotLockAtOnce() async throws {
        let session = try await unlocked()
        session.autoLockInterval = nil
        try await Task.sleep(for: .milliseconds(300))

        session.chooseAutoLockInterval(.milliseconds(200))

        #expect(!session.lockIfIdle())
        #expect(session.vault != nil)
    }

    @Test func aDamagedFileThatWasSetAsideIsANoticeUntilDismissed() async throws {
        let session = try await unlocked()
        #expect(!session.hasSaveNotice)
        try Data("not a vault".utf8).write(to: folder.store.vaultURL)

        try session.reloadFromDisk()

        #expect(session.hasSaveNotice)
        session.dismissKeptDamagedCopy()
        #expect(!session.hasSaveNotice)
    }

    @Test func aBatchThatIsBeingSavedIsKnownEvenAfterALock() async throws {
        let session = try await unlocked()
        #expect(!session.isSavingBatch)

        let during = try await session.apply { _ in
            let saving = DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    session.lock()
                    return session.isSavingBatch
                }
            }
            return (LoginBatch(added: []), saving)
        }

        #expect(during?.result == true)
        #expect(!session.isSavingBatch)
    }
}
