import Foundation
import Security
import Synchronization
import Testing
@testable import VaultPlatform

// MARK: - Test Fixtures & Mock Backend

private struct SecretPayload: Codable, Equatable, Sendable {
    var key: String
    var version: Int
}

private struct KeychainQuerySnapshot: Sendable, Equatable {
    var itemClass: String?
    var useDataProtection: Bool?
    var synchronizable: Bool?
    var service: String?
    var account: String?
    var hasAccessGroupKey: Bool
    var accessGroup: String?
    var returnData: Bool?
    var matchLimit: String?
    var accessible: String?
    var valueData: Data?

    init(_ dict: [CFString: Any]) {
        itemClass = dict[kSecClass] as? String
        useDataProtection = dict[kSecUseDataProtectionKeychain] as? Bool
        synchronizable = dict[kSecAttrSynchronizable] as? Bool
        service = dict[kSecAttrService] as? String
        account = dict[kSecAttrAccount] as? String
        hasAccessGroupKey = dict[kSecAttrAccessGroup] != nil
        accessGroup = dict[kSecAttrAccessGroup] as? String
        returnData = dict[kSecReturnData] as? Bool
        matchLimit = dict[kSecMatchLimit] as? String
        accessible = dict[kSecAttrAccessible] as? String
        valueData = dict[kSecValueData] as? Data
    }
}

private enum MockOperation: Sendable, Equatable {
    case copyMatching(KeychainQuerySnapshot)
    case update(query: KeychainQuerySnapshot, attributes: KeychainQuerySnapshot)
    case add(KeychainQuerySnapshot)
    case delete(KeychainQuerySnapshot)
}

private enum MockCopyBehavior: Sendable {
    case useStore
    case status(OSStatus)
    case nonDataSuccess
    case rawData(Data)
}

private final class MockKeychainBackend: KeychainBackend {
    private struct State: Sendable {
        var storedData: Data?
        var storedAccessible: String?
        var operations: [MockOperation] = []
        var copyBehavior: MockCopyBehavior = .useStore
        var updateStatuses: [OSStatus] = []
        var addStatuses: [OSStatus] = []
        var deleteStatuses: [OSStatus] = []
    }

    private let state = Mutex(State())

    var operations: [MockOperation] {
        state.withLock { $0.operations }
    }

    var storedAccessible: String? {
        state.withLock { $0.storedAccessible }
    }

    func resetOperations() {
        state.withLock { $0.operations.removeAll() }
    }

    func setCopyBehavior(_ behavior: MockCopyBehavior) {
        state.withLock { $0.copyBehavior = behavior }
    }

    func enqueueUpdateStatuses(_ statuses: [OSStatus]) {
        state.withLock { $0.updateStatuses = statuses }
    }

    func enqueueAddStatuses(_ statuses: [OSStatus]) {
        state.withLock { $0.addStatuses = statuses }
    }

    func enqueueDeleteStatuses(_ statuses: [OSStatus]) {
        state.withLock { $0.deleteStatuses = statuses }
    }

    func copyMatching(_ query: [CFString: Any]) -> (OSStatus, CFTypeRef?) {
        let snapshot = KeychainQuerySnapshot(query)
        let outcome: (OSStatus, Data?, Bool) = state.withLock { s in
            s.operations.append(.copyMatching(snapshot))
            switch s.copyBehavior {
            case .useStore:
                if let data = s.storedData {
                    return (errSecSuccess, data, false)
                }
                return (errSecItemNotFound, nil, false)
            case let .status(code):
                return (code, nil, false)
            case .nonDataSuccess:
                return (errSecSuccess, nil, true)
            case let .rawData(data):
                return (errSecSuccess, data, false)
            }
        }
        if outcome.2 {
            return (outcome.0, "not-data" as CFString)
        }
        if let data = outcome.1 {
            return (outcome.0, data as CFData)
        }
        return (outcome.0, nil)
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        let querySnapshot = KeychainQuerySnapshot(query)
        let attrSnapshot = KeychainQuerySnapshot(attributes)
        return state.withLock { s in
            s.operations.append(.update(query: querySnapshot, attributes: attrSnapshot))
            if !s.updateStatuses.isEmpty {
                let status = s.updateStatuses.removeFirst()
                if status == errSecSuccess {
                    if let data = attrSnapshot.valueData { s.storedData = data }
                    if let accessible = attrSnapshot.accessible { s.storedAccessible = accessible }
                }
                return status
            }
            guard s.storedData != nil else { return errSecItemNotFound }
            if let data = attrSnapshot.valueData { s.storedData = data }
            if let accessible = attrSnapshot.accessible { s.storedAccessible = accessible }
            return errSecSuccess
        }
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        let attrSnapshot = KeychainQuerySnapshot(attributes)
        return state.withLock { s in
            s.operations.append(.add(attrSnapshot))
            if !s.addStatuses.isEmpty {
                let status = s.addStatuses.removeFirst()
                if status == errSecSuccess {
                    s.storedData = attrSnapshot.valueData
                    s.storedAccessible = attrSnapshot.accessible
                }
                return status
            }
            guard s.storedData == nil else { return errSecDuplicateItem }
            s.storedData = attrSnapshot.valueData
            s.storedAccessible = attrSnapshot.accessible
            return errSecSuccess
        }
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        let snapshot = KeychainQuerySnapshot(query)
        return state.withLock { s in
            s.operations.append(.delete(snapshot))
            if !s.deleteStatuses.isEmpty {
                let status = s.deleteStatuses.removeFirst()
                if status == errSecSuccess {
                    s.storedData = nil
                    s.storedAccessible = nil
                }
                return status
            }
            guard s.storedData != nil else { return errSecItemNotFound }
            s.storedData = nil
            s.storedAccessible = nil
            return errSecSuccess
        }
    }
}

// MARK: - Hardening Tests

@Suite struct KeychainValueHardeningTests {
    @Test func roundTripSaveLoadUpdateDeleteAndSecurityFlags() throws {
        let backend = MockKeychainBackend()
        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "primary",
            backend: backend
        )

        #expect(try store.load() == nil)

        let first = SecretPayload(key: "alpha", version: 1)
        try store.save(first)
        #expect(try store.load() == first)

        let second = SecretPayload(key: "beta", version: 2)
        try store.save(second)
        #expect(try store.load() == second)

        try store.delete()
        #expect(try store.load() == nil)
        // Second delete must be idempotent when item is already absent.
        try store.delete()

        let ops = backend.operations
        #expect(ops.count == 9)

        for op in ops {
            let query: KeychainQuerySnapshot
            switch op {
            case let .copyMatching(q):
                query = q
                #expect(q.returnData == true)
                #expect(q.matchLimit == (kSecMatchLimitOne as String))
            case let .update(q, _):
                query = q
            case let .add(a):
                query = a
            case let .delete(q):
                query = q
            }
            #expect(query.itemClass == (kSecClassGenericPassword as String))
            #expect(query.useDataProtection == true)
            #expect(query.synchronizable == false)
            #expect(query.service == "app.vaultkeep.test")
            #expect(query.account == "primary")
        }
    }

    @Test func accessGroupOmittedWhenNilAndPresentWhenNonNil() throws {
        let nilBackend = MockKeychainBackend()
        let withoutGroup = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "no-group",
            accessGroup: nil,
            backend: nilBackend
        )
        try withoutGroup.save(SecretPayload(key: "k1", version: 1))
        _ = try withoutGroup.load()
        try withoutGroup.delete()

        #expect(!nilBackend.operations.isEmpty)
        for op in nilBackend.operations {
            let query: KeychainQuerySnapshot
            switch op {
            case let .copyMatching(q): query = q
            case let .update(q, _): query = q
            case let .add(a): query = a
            case let .delete(q): query = q
            }
            #expect(query.hasAccessGroupKey == false)
            #expect(query.accessGroup == nil)
        }

        let groupBackend = MockKeychainBackend()
        let withGroup = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "with-group",
            accessGroup: "TEAMID.app.vaultkeep.shared",
            backend: groupBackend
        )
        try withGroup.save(SecretPayload(key: "k2", version: 2))
        _ = try withGroup.load()
        try withGroup.delete()

        #expect(!groupBackend.operations.isEmpty)
        for op in groupBackend.operations {
            let query: KeychainQuerySnapshot
            switch op {
            case let .copyMatching(q): query = q
            case let .update(q, _): query = q
            case let .add(a): query = a
            case let .delete(q): query = q
            }
            #expect(query.hasAccessGroupKey == true)
            #expect(query.accessGroup == "TEAMID.app.vaultkeep.shared")
        }
    }

    @Test func accessibilityDefaultAndWhenUnlockedAndUpdateMigratesAttribute() throws {
        let backend = MockKeychainBackend()
        let defaultStore = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "acct",
            backend: backend
        )
        #expect(defaultStore.accessibility == .afterFirstUnlockThisDeviceOnly)

        try defaultStore.save(SecretPayload(key: "k1", version: 1))
        #expect(backend.storedAccessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))

        // Tighten accessibility on the same item; SecItemUpdate must update kSecAttrAccessible.
        backend.resetOperations()
        let stricterStore = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "acct",
            accessibility: KeychainValue<SecretPayload>.Accessibility.whenUnlockedThisDeviceOnly,
            backend: backend
        )
        try stricterStore.save(SecretPayload(key: "k2", version: 2))
        #expect(backend.storedAccessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))

        guard case let .update(_, attrs)? = backend.operations.first, backend.operations.count == 1 else {
            Issue.record("Expected single update operation, got \(backend.operations)")
            return
        }
        #expect(attrs.accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))

        // Fresh add with .whenUnlockedThisDeviceOnly sets kSecAttrAccessible on SecItemAdd.
        let freshBackend = MockKeychainBackend()
        let freshStore = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "fresh",
            accessibility: .whenUnlockedThisDeviceOnly,
            backend: freshBackend
        )
        try freshStore.save(SecretPayload(key: "k3", version: 3))
        #expect(freshBackend.storedAccessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
        let addOps = freshBackend.operations.compactMap { op -> KeychainQuerySnapshot? in
            if case let .add(a) = op { return a }
            return nil
        }
        #expect(addOps.count == 1)
        #expect(addOps[0].accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
    }

    @Test func toctouDuplicateItemRetriesUpdateAndSucceeds() throws {
        let backend = MockKeychainBackend()
        backend.enqueueUpdateStatuses([errSecItemNotFound, errSecSuccess])
        backend.enqueueAddStatuses([errSecDuplicateItem])

        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "race",
            accessibility: .whenUnlockedThisDeviceOnly,
            backend: backend
        )

        let payload = SecretPayload(key: "concurrent", version: 7)
        try store.save(payload)

        let ops = backend.operations
        #expect(ops.count == 3)
        if case .update = ops[0], case .add = ops[1], case let .update(_, retryAttrs) = ops[2] {
            #expect(retryAttrs.accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
            #expect(retryAttrs.valueData != nil)
        } else {
            Issue.record("Expected [.update, .add, .update], got \(ops)")
        }
        #expect(try store.load() == payload)
    }

    @Test func toctouDuplicateItemRetryFailurePropagatesOSStatus() {
        let backend = MockKeychainBackend()
        backend.enqueueUpdateStatuses([errSecItemNotFound, errSecInteractionNotAllowed])
        backend.enqueueAddStatuses([errSecDuplicateItem])

        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "race-fail",
            backend: backend
        )

        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecInteractionNotAllowed)) {
            try store.save(SecretPayload(key: "concurrent", version: 8))
        }
        #expect(backend.operations.count == 3)
    }

    @Test func loadNonDataSuccessThrowsCorruptedNotKeychainZero() {
        let backend = MockKeychainBackend()
        backend.setCopyBehavior(.nonDataSuccess)

        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "non-data",
            backend: backend
        )

        do {
            _ = try store.load()
            Issue.record("Expected .corrupted error")
        } catch let failure {
            #expect(failure == .corrupted)
            #expect(failure != .keychain(errSecSuccess))
        }
    }

    @Test func loadInvalidJSONThrowsCorrupted() {
        let backend = MockKeychainBackend()
        backend.setCopyBehavior(.rawData(Data("{not-json".utf8)))

        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "bad-json",
            backend: backend
        )

        #expect(throws: KeychainValue<SecretPayload>.Failure.corrupted) {
            _ = try store.load()
        }
    }

    @Test func sizeBoundsEnforcedOnSaveAndLoadAndClampedWhenNonPositive() throws {
        #expect(KeychainValue<String>.defaultMaxEncodedBytes == 256 * 1024)

        // Save: reject oversized with 0 backend calls, accept exact boundary.
        let saveBackend = MockKeychainBackend()
        let limitedSave = KeychainValue<String>(
            service: "app.vaultkeep.test",
            account: "size-save",
            maxEncodedBytes: 10,
            backend: saveBackend
        )
        // JSON encoding of "abcdefghij" is "\"abcdefghij\"" (12 bytes).
        #expect(throws: KeychainValue<String>.Failure.tooLarge(12)) {
            try limitedSave.save("abcdefghij")
        }
        #expect(saveBackend.operations.isEmpty)

        // JSON encoding of "abcdefgh" is "\"abcdefgh\"" (10 bytes — exact limit).
        try limitedSave.save("abcdefgh")
        #expect(try limitedSave.load() == "abcdefgh")

        // Load: reject oversized BEFORE JSON decoding (corrupt oversized bytes must throw .tooLarge, not .corrupted).
        let loadBackend = MockKeychainBackend()
        loadBackend.setCopyBehavior(.rawData(Data(repeating: 0xFF, count: 32)))
        let limitedLoad = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "size-load",
            maxEncodedBytes: 16,
            backend: loadBackend
        )
        #expect(throws: KeychainValue<SecretPayload>.Failure.tooLarge(32)) {
            _ = try limitedLoad.load()
        }

        // Clamping: maxEncodedBytes <= 0 clamps to 1 byte.
        for nonPositiveLimit in [0, -1, -256] {
            let clampBackend = MockKeychainBackend()
            let clamped = KeychainValue<Int>(
                service: "app.vaultkeep.test",
                account: "clamp-\(nonPositiveLimit)",
                maxEncodedBytes: nonPositiveLimit,
                backend: clampBackend
            )
            // JSON encoding of 7 is "7" (1 byte) -> allowed.
            try clamped.save(7)
            #expect(try clamped.load() == 7)

            // JSON encoding of 12 is "12" (2 bytes) -> rejected with 0 additional backend calls.
            clampBackend.resetOperations()
            #expect(throws: KeychainValue<Int>.Failure.tooLarge(2)) {
                try clamped.save(12)
            }
            #expect(clampBackend.operations.isEmpty)

            // Raw 2-byte data on load -> rejected with .tooLarge(2).
            clampBackend.setCopyBehavior(.rawData(Data("12".utf8)))
            #expect(throws: KeychainValue<Int>.Failure.tooLarge(2)) {
                _ = try clamped.load()
            }
        }
    }

    @Test func invalidIdentifiersRejectedWithZeroBackendCalls() {
        let invalidConfigs: [(String, String, String?)] = [
            ("", "account", nil),
            ("service", "", nil),
            ("service", "account", ""),
            ("svc\0null", "account", nil),
            ("service", "acct\0null", nil),
            ("service", "account", "grp\0null"),
        ]

        for (service, account, accessGroup) in invalidConfigs {
            let backend = MockKeychainBackend()
            let store = KeychainValue<SecretPayload>(
                service: service,
                account: account,
                accessGroup: accessGroup,
                backend: backend
            )

            #expect(throws: KeychainValue<SecretPayload>.Failure.invalidIdentifier) {
                _ = try store.load()
            }
            #expect(throws: KeychainValue<SecretPayload>.Failure.invalidIdentifier) {
                try store.save(SecretPayload(key: "secret", version: 1))
            }
            #expect(throws: KeychainValue<SecretPayload>.Failure.invalidIdentifier) {
                try store.delete()
            }
            #expect(backend.operations.isEmpty)
        }
    }

    @Test func osStatusErrorsPassThrough() {
        let backend = MockKeychainBackend()
        let store = KeychainValue<SecretPayload>(
            service: "app.vaultkeep.test",
            account: "errors",
            backend: backend
        )

        backend.setCopyBehavior(.status(errSecMissingEntitlement))
        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecMissingEntitlement)) {
            _ = try store.load()
        }

        backend.setCopyBehavior(.status(errSecInteractionNotAllowed))
        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecInteractionNotAllowed)) {
            _ = try store.load()
        }

        backend.enqueueUpdateStatuses([errSecAuthFailed])
        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecAuthFailed)) {
            try store.save(SecretPayload(key: "k", version: 1))
        }

        backend.enqueueUpdateStatuses([errSecItemNotFound])
        backend.enqueueAddStatuses([errSecMissingEntitlement])
        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecMissingEntitlement)) {
            try store.save(SecretPayload(key: "k", version: 1))
        }

        backend.enqueueDeleteStatuses([errSecInteractionNotAllowed])
        #expect(throws: KeychainValue<SecretPayload>.Failure.keychain(errSecInteractionNotAllowed)) {
            try store.delete()
        }
    }
}
