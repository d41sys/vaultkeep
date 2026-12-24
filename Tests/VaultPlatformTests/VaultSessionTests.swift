import AppKit
import Synchronization
import Testing
@testable import VaultCore
import VaultPlatform

// MARK: Fixtures

/// A vault folder of its own, removed when the test ends.
final class TemporaryVault {
    static let password = "correct horse"
    static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))

    let store = VaultStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "VaultPlatformTests-\(UUID().uuidString)", directoryHint: .isDirectory))

    deinit { try? FileManager.default.removeItem(at: store.directory) }

    /// Puts a vault with one login, "Example", in the folder.
    func save() throws {
        let vault = try UnlockedVault.create(password: Self.password, kdf: Self.kdf)
        vault.add(CredentialDraft(title: "Example", username: "alice", password: "secret"))
        try store.save(vault)
    }

    /// A session as the app starts it, cut off from the system's AutoFill store and lock notifications.
    @MainActor
    func session(biometrics: InMemoryBiometricKeys = InMemoryBiometricKeys(),
                 observesSystemEvents: Bool = false) -> VaultSession {
        VaultSession(store: store, biometrics: biometrics, publishesAutoFillIdentities: false,
                     observesSystemEvents: observesSystemEvents)
    }
}

/// Stands in for the Keychain and the Touch ID prompt, with a user who always confirms.
final class InMemoryBiometricKeys: BiometricKeyStoring {
    private let keys = Mutex<[UUID: Data]>([:])

    func store(_ key: Data, for vaultID: UUID) { keys.withLock { $0[vaultID] = key } }
    func hasKey(for vaultID: UUID) -> Bool { keys.withLock { $0[vaultID] != nil } }
    func delete(for vaultID: UUID) { keys.withLock { $0[vaultID] = nil } }
    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data {
        guard let key = keys.withLock({ $0[vaultID] }) else { throw .keyInvalidated }
        return key
    }

    var isEmpty: Bool { keys.withLock(\.isEmpty) }
}

extension VaultSession {
    var isLocked: Bool {
        if case .locked = state { true } else { false }
    }
}

/// Starts `opening`, runs `lock` while it is still working off the main actor, and returns how it ended.
/// The order is fixed: `lock` waits in the main actor's queue before `opening` starts, so it runs as soon as
/// `opening` leaves the main actor and before `opening` can come back to finish.
@MainActor
func interrupt(_ opening: @MainActor () async throws -> Void,
               with lock: @escaping @MainActor () -> Void) async -> Result<Void, any Error> {
    @MainActor final class Progress { var hasEnded = false }
    let progress = Progress()
    let locking = Task {
        #expect(!progress.hasEnded, "The opening ended before the lock, so this test shows nothing.")
        lock()
    }
    let result: Result<Void, any Error>
    do { result = .success(try await opening()) } catch { result = .failure(error) }
    progress.hasEnded = true
    await locking.value
    return result
}

// MARK: A lock during an unlock

@MainActor
@Suite struct LockDuringUnlockTests {
    let folder = TemporaryVault()

    @Test func lockWinsOverAPasswordUnlock() async throws {
        try folder.save()
        let session = folder.session()

        let result = await interrupt({ try await session.unlock(password: TemporaryVault.password) },
                                     with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlock(password: TemporaryVault.password)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }

    @Test func lockWinsOverCreatingAVault() async throws {
        let session = folder.session()

        let result = await interrupt({
            try await session.createVault(password: TemporaryVault.password, enableBiometrics: false,
                                          kdf: TemporaryVault.kdf)
        }, with: { session.lock() })

        // The vault the user asked for exists, but it takes the master password to open it.
        #expect(throws: Never.self) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlock(password: TemporaryVault.password)
        #expect(session.vault?.credentials.isEmpty == true)
    }

    @Test func lockWhileCreatingAVaultStoresNoBiometricKey() async throws {
        let keys = InMemoryBiometricKeys()
        let session = folder.session(biometrics: keys)

        let result = await interrupt({
            try await session.createVault(password: TemporaryVault.password, enableBiometrics: true,
                                          kdf: TemporaryVault.kdf)
        }, with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(keys.isEmpty)
    }

    @Test func lockWinsOverABiometricUnlock() async throws {
        try folder.save()
        let session = folder.session()
        try await session.unlock(password: TemporaryVault.password)
        try session.enableBiometrics()
        session.lock()

        let result = await interrupt({ try await session.unlockWithBiometrics(reason: "Test") },
                                     with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlockWithBiometrics(reason: "Test")
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }

    @Test func lockWinsOverJoiningAVault() async throws {
        let inviter = try UnlockedVault.create(password: TemporaryVault.password, kdf: TemporaryVault.kdf)
        let session = folder.session()

        let started = session.lockCount
        session.lock()
        try session.adoptJoinedVault(UnlockedVault.join(inviter.identity), startedAt: started)

        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlock(password: TemporaryVault.password)
        #expect(session.vault?.vaultID == inviter.vaultID)
    }

    @Test func sleepWinsOverAPasswordUnlock() async throws {
        try folder.save()
        let session = folder.session(observesSystemEvents: true)

        let result = await interrupt({ try await session.unlock(password: TemporaryVault.password) }, with: {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)
    }

    @Test func anInterruptedUnlockDoesNotDisturbALaterOne() async throws {
        try folder.save()
        let session = folder.session()

        // The user locks and unlocks again before the first unlock ends.
        var second: Task<Void, any Error>?
        let first = await interrupt({ try await session.unlock(password: TemporaryVault.password) }, with: {
            session.lock()
            second = Task { try await session.unlock(password: TemporaryVault.password) }
        })
        try await second?.value

        #expect(throws: VaultSession.SessionError.locked) { try first.get() }
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }
}
