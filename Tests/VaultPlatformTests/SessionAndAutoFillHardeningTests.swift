import CryptoKit
import Foundation
import Security
import Testing
@testable import VaultCore
@testable import VaultPlatform

private func fastKDF() -> KDFParams {
    KDFParams(memoryKiB: 8 * 1024, iterations: 1, parallelism: 1, salt: randomBytes(16))
}

@MainActor
private func withTempStore(_ body: @MainActor (VaultStore) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "vaultkeep-platform-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(VaultStore(directory: dir))
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        signaled = true
        toResume = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in toResume {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

private final class MockBiometricKeyStore: BiometricKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [UUID: Data] = [:]
    private var deletedIDs: [UUID] = []
    private var loadResultOverride: Result<Data, BiometricError>?
    private var loadHook: (@Sendable (UUID, String) async -> Result<Data, BiometricError>)?

    func setKey(_ key: Data, for vaultID: UUID) {
        lock.lock()
        keys[vaultID] = key
        lock.unlock()
    }

    func setLoadError(_ error: BiometricError?) {
        lock.lock()
        loadResultOverride = error.map(Result.failure)
        lock.unlock()
    }

    func setLoadHook(_ hook: (@Sendable (UUID, String) async -> Result<Data, BiometricError>)?) {
        lock.lock()
        loadHook = hook
        lock.unlock()
    }

    var deleteCalls: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return deletedIDs
    }

    func hasKey(for vaultID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys[vaultID] != nil
    }

    func store(_ key: Data, for vaultID: UUID) throws(BiometricError) {
        guard key.count == 32 else { throw .keychain(errSecParam) }
        lock.lock()
        keys[vaultID] = key
        lock.unlock()
    }

    func load(for vaultID: UUID, reason: String) async throws(BiometricError) -> Data {
        let hook = lock.withLock { loadHook }
        if let hook {
            return try await hook(vaultID, reason).get()
        }

        let result: Result<Data, BiometricError> = lock.withLock {
            if let override = loadResultOverride {
                return override
            } else if let key = keys[vaultID] {
                return .success(key)
            } else {
                return .failure(.keyInvalidated)
            }
        }
        return try result.get()
    }

    func delete(for vaultID: UUID) throws(BiometricError) {
        lock.lock()
        keys.removeValue(forKey: vaultID)
        deletedIDs.append(vaultID)
        lock.unlock()
    }
}

@Suite struct BiometricKeyStoreHardeningTests {
    @Test func storeRejectsNon32ByteKeysBeforeAvailabilityCheck() {
        let store = BiometricKeyStore(service: "app.vaultkeep.test-key")
        let id = UUID()

        #expect(throws: BiometricError.keychain(errSecParam)) {
            try store.store(Data(), for: id)
        }
        #expect(throws: BiometricError.keychain(errSecParam)) {
            try store.store(Data(repeating: 0x11, count: 31), for: id)
        }
        #expect(throws: BiometricError.keychain(errSecParam)) {
            try store.store(Data(repeating: 0x22, count: 33), for: id)
        }
    }
}

@Suite @MainActor struct VaultSessionHardeningTests {
    @Test func unlockWithPasswordRaceAgainstLockStaysLocked() async throws {
        try await withTempStore { store in
            let created = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
            try store.save(created)

            let mockBiometrics = MockBiometricKeyStore()
            let entered = AsyncGate()
            let release = AsyncGate()
            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false,
                openWithPassword: { data, password in
                    entered.signal()
                    await release.wait()
                    return try UnlockedVault.open(data, password: password)
                }
            )

            let unlockTask = Task {
                try await session.unlock(password: "correct horse")
            }

            await entered.wait()
            session.lock()
            release.signal()

            await #expect(throws: VaultSession.SessionError.locked) {
                try await unlockTask.value
            }
            #expect(session.vault == nil)
            if case .locked = session.state {
                // Expected.
            } else {
                Issue.record("Expected session state to remain .locked after lock() raced unlock(password:)")
            }
        }
    }

    @Test func unlockWithBiometricsRaceAgainstLockStaysLockedWithoutDeletingValidKey() async throws {
        try await withTempStore { store in
            let created = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
            try store.save(created)

            let mockBiometrics = MockBiometricKeyStore()
            let vaultKey = created.vaultKeyData
            let vaultID = created.vaultID
            mockBiometrics.setKey(vaultKey, for: vaultID)

            let entered = AsyncGate()
            let release = AsyncGate()
            mockBiometrics.setLoadHook { _, _ in
                entered.signal()
                await release.wait()
                return .success(vaultKey)
            }

            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )
            #expect(session.isBiometricUnlockEnabled == true)

            let unlockTask = Task {
                try await session.unlockWithBiometrics(reason: "Test unlock")
            }

            await entered.wait()
            session.lock()
            release.signal()

            await #expect(throws: VaultSession.SessionError.locked) {
                try await unlockTask.value
            }
            #expect(session.vault == nil)
            #expect(mockBiometrics.hasKey(for: vaultID) == true)
            #expect(mockBiometrics.deleteCalls.isEmpty)
            #expect(session.isBiometricUnlockEnabled == true)
        }
    }

    @Test func unlockWithBiometricsDeletesMalformedKeyLength() async throws {
        try await withTempStore { store in
            let created = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
            try store.save(created)

            let mockBiometrics = MockBiometricKeyStore()
            let vaultID = created.vaultID
            mockBiometrics.setKey(Data(repeating: 0xAB, count: 16), for: vaultID)

            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )
            #expect(session.isBiometricUnlockEnabled == true)

            await #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try await session.unlockWithBiometrics(reason: "Test unlock")
            }

            #expect(session.vault == nil)
            #expect(session.isBiometricUnlockEnabled == false)
            #expect(mockBiometrics.hasKey(for: vaultID) == false)
            #expect(mockBiometrics.deleteCalls == [vaultID])
        }
    }

    @Test func unlockWithBiometricsDeletesStaleWrongKey() async throws {
        try await withTempStore { store in
            let created = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
            try store.save(created)

            let mockBiometrics = MockBiometricKeyStore()
            let vaultID = created.vaultID
            let wrongKey = SymmetricKey(size: .bits256).rawData
            #expect(wrongKey != created.vaultKeyData)
            mockBiometrics.setKey(wrongKey, for: vaultID)

            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )
            #expect(session.isBiometricUnlockEnabled == true)

            await #expect(throws: VaultError.wrongPasswordOrCorrupted) {
                try await session.unlockWithBiometrics(reason: "Test unlock")
            }

            #expect(session.vault == nil)
            #expect(session.isBiometricUnlockEnabled == false)
            #expect(mockBiometrics.hasKey(for: vaultID) == false)
            #expect(mockBiometrics.deleteCalls == [vaultID])
        }
    }

    @Test func unlockWithBiometricsDeletesInvalidatedKey() async throws {
        try await withTempStore { store in
            let created = try UnlockedVault.create(password: "correct horse", kdf: fastKDF())
            try store.save(created)

            let mockBiometrics = MockBiometricKeyStore()
            let vaultID = created.vaultID
            mockBiometrics.setKey(created.vaultKeyData, for: vaultID)
            mockBiometrics.setLoadError(.keyInvalidated)

            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )
            #expect(session.isBiometricUnlockEnabled == true)

            await #expect(throws: BiometricError.keyInvalidated) {
                try await session.unlockWithBiometrics(reason: "Test unlock")
            }

            #expect(session.vault == nil)
            #expect(session.isBiometricUnlockEnabled == false)
            #expect(mockBiometrics.hasKey(for: vaultID) == false)
            #expect(mockBiometrics.deleteCalls == [vaultID])
        }
    }

    @Test func enableDisableAndUnlockWithBiometricsRoutesThroughBiometricStore() async throws {
        try await withTempStore { store in
            let mockBiometrics = MockBiometricKeyStore()
            let session = VaultSession(
                store: store,
                biometricStore: mockBiometrics,
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )

            try await session.createVault(password: "correct horse", enableBiometrics: true, kdf: fastKDF())
            let vaultID = try #require(session.vault?.vaultID)
            #expect(session.isBiometricUnlockEnabled == true)
            #expect(mockBiometrics.hasKey(for: vaultID) == true)

            session.lock()
            #expect(session.vault == nil)

            try await session.unlockWithBiometrics(reason: "Test unlock")
            #expect(session.vault?.vaultID == vaultID)
            #expect(session.isBiometricUnlockEnabled == true)

            try session.disableBiometrics()
            #expect(session.isBiometricUnlockEnabled == false)
            #expect(mockBiometrics.hasKey(for: vaultID) == false)

            session.lock()
            try mockBiometrics.setKey(createdKeyData(from: store, password: "correct horse"), for: vaultID)
            try session.reloadFromDisk()
            #expect(session.isBiometricUnlockEnabled == true)

            try mockBiometrics.delete(for: vaultID)
            try session.reloadFromDisk()
            #expect(session.isBiometricUnlockEnabled == false)
        }
    }

    @Test func createVaultThrowsWhenVaultAlreadyExists() async throws {
        try await withTempStore { store in
            let existing = try UnlockedVault.create(password: "pw", kdf: fastKDF())
            try store.save(existing)

            let session = VaultSession(
                store: store,
                biometricStore: MockBiometricKeyStore(),
                autoLockInterval: nil,
                publishesAutoFillIdentities: false,
                observesSystemEvents: false
            )

            await #expect(throws: VaultSession.SessionError.vaultExists) {
                try await session.createVault(password: "pw2", enableBiometrics: false, kdf: fastKDF())
            }
            #expect(session.vault == nil)
        }
    }

    private func createdKeyData(from store: VaultStore, password: String) throws -> Data {
        try UnlockedVault.open(store.load(), password: password).vaultKeyData
    }
}

@Suite struct AutoFillIdentitiesDiffTests {
    private func entry(kind: AutoFillIdentities.Entry.Kind = .password, host: String, label: String,
                       id: String, rank: Int = 0) -> AutoFillIdentities.Entry {
        AutoFillIdentities.Entry(kind: kind, host: host, label: label, recordIdentifier: id, rank: rank)
    }

    @Test func diffHandlesNoOpAddRemoveUpdateAndRankChanges() {
        let a = entry(host: "github.com", label: "alice", id: "1", rank: 0)
        let b = entry(host: "example.com", label: "bob", id: "2", rank: 0)
        let c = entry(kind: .oneTimeCode, host: "github.com", label: "alice", id: "1", rank: 0)

        let empty = AutoFillIdentities.diff(from: [], to: [])
        #expect(empty.isEmpty)

        let noOp = AutoFillIdentities.diff(from: [a, b], to: [a, b])
        #expect(noOp.isEmpty)
        #expect(noOp.added.isEmpty)
        #expect(noOp.removed.isEmpty)

        let addedOnly = AutoFillIdentities.diff(from: [a], to: [a, b, c])
        #expect(!addedOnly.isEmpty)
        #expect(addedOnly.removed.isEmpty)
        #expect(addedOnly.added == [b, c])

        let removedOnly = AutoFillIdentities.diff(from: [a, b, c], to: [b])
        #expect(!removedOnly.isEmpty)
        #expect(removedOnly.added.isEmpty)
        #expect(removedOnly.removed == [a, c])

        let bRenamed = entry(host: "example.com", label: "robert", id: "2", rank: 0)
        let updated = AutoFillIdentities.diff(from: [a, b], to: [a, bRenamed])
        #expect(updated.removed == [b])
        #expect(updated.added == [bRenamed])

        let aFavorite = entry(host: "github.com", label: "alice", id: "1", rank: 1)
        let rankChanged = AutoFillIdentities.diff(from: [a, b], to: [aFavorite, b])
        #expect(rankChanged.removed == [a])
        #expect(rankChanged.added == [aFavorite])
    }

    @Test func diffDeduplicatesAndPreservesInputOrder() {
        let a = entry(host: "a.example", label: "u1", id: "1")
        let b = entry(host: "b.example", label: "u2", id: "2")
        let c = entry(host: "c.example", label: "u3", id: "3")
        let d = entry(host: "d.example", label: "u4", id: "4")

        let delta = AutoFillIdentities.diff(from: [a, b, a, c], to: [c, d, b, d])
        #expect(delta.removed == [a])
        #expect(delta.added == [d])
    }

    @Test func diffWithCredentialEntriesReflectsFavoriteAndTotpChanges() throws {
        let vault = try UnlockedVault.create(password: "pw", kdf: fastKDF())
        let cred = vault.add(CredentialDraft(
            title: "GitHub",
            urls: ["https://github.com/login"],
            username: "dev",
            password: "secret"
        ))
        let before = AutoFillIdentities.entries(for: vault.credentials)
        #expect(before.count == 1)

        var draft = CredentialDraft(cred)
        draft.favorite = true
        draft.totpSecret = "JBSWY3DPEHPK3PXP"
        try vault.update(cred.id, to: draft)
        let after = AutoFillIdentities.entries(for: vault.credentials)

        let delta = AutoFillIdentities.diff(from: before, to: after)
        #expect(delta.removed.count == 1)
        #expect(delta.removed[0].rank == 0)
        #expect(delta.added.count == 2)
        #expect(delta.added.allSatisfy { $0.rank == 1 })
        #expect(delta.added.contains { $0.kind == .password })
        #expect(delta.added.contains { $0.kind == .oneTimeCode })
    }
}
