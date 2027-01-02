import AppKit
import Synchronization
import Testing
@testable import VaultCore
import VaultPlatform

// MARK: Fixtures

/// A vault folder of its own, empty at first and removed when the test ends.
final class TemporaryVaultFolder {
    static let password = "correct horse"
    static let kdf = KDFParams(memoryKiB: 8, iterations: 1, parallelism: 1, salt: Data(repeating: 1, count: 16))

    var store = VaultStore(directory: FileManager.default.temporaryDirectory
        .appending(path: "VaultPlatformTests-\(UUID().uuidString)", directoryHint: .isDirectory))
    /// For files outside the vault's folder. A test that needs it creates it.
    let downloads = FileManager.default.temporaryDirectory
        .appending(path: "VaultPlatformTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let settings = TemporaryDefaults()

    deinit {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: downloads)
    }

    /// While the folder cannot be written, the vault opens but every save fails.
    func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500],
                                              ofItemAtPath: store.directory.path(percentEncoded: false))
    }

    /// Puts a vault with one login, "Example", in the folder.
    func saveExampleVault() throws {
        let vault = try UnlockedVault.create(password: Self.password, kdf: Self.kdf)
        vault.add(CredentialDraft(title: "Example", username: "alice", password: "secret"))
        try store.save(vault)
    }

    /// A session as the app starts it, cut off from the system's AutoFill store and lock notifications.
    @MainActor
    func session(biometrics: any BiometricKeyStoring = InMemoryBiometricKeys(),
                 clipboard: ClipboardService = ClipboardService(),
                 observesSystemEvents: Bool = false) -> VaultSession {
        VaultSession(store: store, biometrics: biometrics, clipboard: clipboard, defaults: settings,
                     publishesAutoFillIdentities: false, observesSystemEvents: observesSystemEvents)
    }
}

/// App settings of its own, in memory. The real ones cannot stand in for a restarted app here: after many quick changes
/// macOS now and then goes on giving a process the value it replaced, while a new process reads the right one.
class TemporaryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
}

/// Gives the values it had at the start, whatever is set since, as macOS can do to a running process.
final class StaleDefaults: TemporaryDefaults, @unchecked Sendable {
    override func set(_ value: Any?, forKey key: String) {}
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

/// Starts `unlock`, runs `lock` while it is still working off the main actor, and returns how it ended.
/// The order is fixed: `lock` waits in the main actor's queue before `unlock` starts, so it runs as soon as
/// `unlock` leaves the main actor and before `unlock` can come back to finish.
@MainActor
func interrupt(_ unlock: @MainActor () async throws -> Void,
               with lock: @escaping @MainActor () -> Void) async -> Result<Void, any Error> {
    @MainActor final class Progress { var hasEnded = false }
    let progress = Progress()
    let locking = Task {
        #expect(!progress.hasEnded, "The unlock ended before the lock, so this test shows nothing.")
        lock()
    }
    let result: Result<Void, any Error>
    do { result = .success(try await unlock()) } catch { result = .failure(error) }
    progress.hasEnded = true
    await locking.value
    return result
}

// MARK: Saves from the browser

@MainActor
@Suite struct BrowserSaveTests {
    let folder = TemporaryVaultFolder()

    /// The user is in Chrome then, so the app has to come forward with its warning: for each login, not for each try.
    @Test func everyLoginThatCouldNotBeSavedIsCounted() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        let browser = BrowserCoordinator(session: session, keychainAccessGroup: nil, onChange: {})
        try folder.setWritable(false)

        for count in 1...2 {
            session.vault?.add(CredentialDraft(title: "From Chrome \(count)"))
            #expect(throws: (any Error).self) { try browser.vaultDidChange() }
            #expect(throws: (any Error).self) { try browser.vaultDidChange() }
            #expect(browser.failedSaveCount == count)
        }

        try folder.setWritable(true)
        try browser.vaultDidChange()
        #expect(browser.failedSaveCount == 2)
        #expect(session.failedSave == nil)
    }
}

// MARK: A lock during an unlock

@MainActor
@Suite struct LockDuringUnlockTests {
    let folder = TemporaryVaultFolder()

    @Test func lockWinsOverAPasswordUnlock() async throws {
        try folder.saveExampleVault()
        let session = folder.session()

        let result = await interrupt({ try await session.unlock(password: TemporaryVaultFolder.password) },
                                     with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }

    @Test func lockWinsOverCreatingAVault() async throws {
        let session = folder.session()

        let result = await interrupt({
            try await session.createVault(password: TemporaryVaultFolder.password, enableBiometrics: false,
                                          kdf: TemporaryVaultFolder.kdf)
        }, with: { session.lock() })

        // The vault the user asked for exists, but it takes the master password to open it.
        #expect(throws: Never.self) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)

        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.credentials.isEmpty == true)
    }

    @Test func lockWhileCreatingAVaultStoresNoBiometricKey() async throws {
        let keys = InMemoryBiometricKeys()
        let session = folder.session(biometrics: keys)

        let result = await interrupt({
            try await session.createVault(password: TemporaryVaultFolder.password, enableBiometrics: true,
                                          kdf: TemporaryVaultFolder.kdf)
        }, with: { session.lock() })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(keys.isEmpty)
    }

    @Test func lockWinsOverABiometricUnlock() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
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
        let inviter = try UnlockedVault.create(password: TemporaryVaultFolder.password, kdf: TemporaryVaultFolder.kdf)
        let session = folder.session()

        let lockCountAtStart = session.lockCount
        session.lock()
        weak var replica: UnlockedVault?
        do {
            let joined = UnlockedVault.join(inviter.identity)
            replica = joined
            try session.adoptJoinedVault(joined, lockCountAtStart: lockCountAtStart)
        }

        #expect(session.isLocked)
        #expect(replica == nil, "The session still holds the vault and its key.")

        try await session.unlock(password: TemporaryVaultFolder.password)
        #expect(session.vault?.vaultID == inviter.vaultID)
    }

    @Test func sleepWinsOverAPasswordUnlock() async throws {
        try folder.saveExampleVault()
        let session = folder.session(observesSystemEvents: true)

        let result = await interrupt({ try await session.unlock(password: TemporaryVaultFolder.password) }, with: {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        })

        #expect(throws: VaultSession.SessionError.locked) { try result.get() }
        #expect(session.isLocked)
        #expect(session.vault == nil)
    }

    /// The menu bar and the main window can both be unlocking. A failed save leaves a change only in memory.
    @Test func aSecondUnlockKeepsChangesNotYetOnDisk() async throws {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        session.vault?.add(CredentialDraft(title: "Not on disk", username: "bob", password: "secret"))

        try await session.unlock(password: TemporaryVaultFolder.password)

        #expect(session.vault?.credentials.map(\.title.value) == ["Example", "Not on disk"])
    }

    @Test func anInterruptedUnlockDoesNotDisturbALaterOne() async throws {
        try folder.saveExampleVault()
        let session = folder.session()

        // The user locks and unlocks again before the first unlock ends.
        var second: Task<Void, any Error>?
        let first = await interrupt({ try await session.unlock(password: TemporaryVaultFolder.password) }, with: {
            session.lock()
            second = Task { try await session.unlock(password: TemporaryVaultFolder.password) }
        })
        try await second?.value

        #expect(throws: VaultSession.SessionError.locked) { try first.get() }
        #expect(session.vault?.credentials.map(\.title.value) == ["Example"])
    }
}
