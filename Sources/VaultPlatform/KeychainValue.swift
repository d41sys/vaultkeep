import Foundation
import Security
#if canImport(Darwin)
import Darwin
#endif

/// Keychain accessibility levels supported by ``KeychainValue``.
///
/// Both options keep secrets restricted to this device (`ThisDeviceOnly`), never synced to iCloud
/// and never included in backups.
public enum KeychainAccessibility: Equatable, Sendable {
    /// Readable while the device has been unlocked at least once since boot.
    case afterFirstUnlockThisDeviceOnly
    /// Readable only while the device is currently unlocked.
    case whenUnlockedThisDeviceOnly

    internal var secAttr: CFString {
        switch self {
        case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
    }
}

internal protocol KeychainBackend: Sendable {
    func copyMatching(_ query: [CFString: Any]) -> (OSStatus, CFTypeRef?)
    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus
    func add(_ attributes: [CFString: Any]) -> OSStatus
    func delete(_ query: [CFString: Any]) -> OSStatus
}

private struct SystemKeychainBackend: KeychainBackend {
    func copyMatching(_ query: [CFString: Any]) -> (OSStatus, CFTypeRef?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func update(_ query: [CFString: Any], attributes: [CFString: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// One Codable value kept in the data-protection Keychain: for small secrets the app needs without a
/// biometric prompt, such as sync pairing keys and browser association keys.
///
/// Defaults to `AfterFirstUnlockThisDeviceOnly`: readable while the device stays unlocked once since boot,
/// never synced to iCloud (`kSecAttrSynchronizable = false`) and never included in backups.
public struct KeychainValue<Value: Codable>: Sendable {
    public typealias Accessibility = KeychainAccessibility

    /// Default upper bound for JSON-encoded payloads (256 KiB).
    public static var defaultMaxEncodedBytes: Int { 256 * 1024 }

    public enum Failure: Error, Equatable, Sendable {
        case keychain(OSStatus)
        case corrupted
        case tooLarge(Int)
        case invalidIdentifier
    }

    public var service: String
    public var account: String
    public var accessGroup: String?
    public var accessibility: KeychainAccessibility
    public var maxEncodedBytes: Int

    private let backend: any KeychainBackend

    public init(
        service: String,
        account: String,
        accessGroup: String? = nil,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        maxEncodedBytes: Int = 256 * 1024
    ) {
        self.init(
            service: service,
            account: account,
            accessGroup: accessGroup,
            accessibility: accessibility,
            maxEncodedBytes: maxEncodedBytes,
            backend: SystemKeychainBackend()
        )
    }

    internal init(
        service: String,
        account: String,
        accessGroup: String? = nil,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        maxEncodedBytes: Int = 256 * 1024,
        backend: any KeychainBackend
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.accessibility = accessibility
        self.maxEncodedBytes = maxEncodedBytes
        self.backend = backend
    }

    /// Nil when nothing is stored.
    public func load() throws(Failure) -> Value? {
        try validateIdentifiers()
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        let status: OSStatus
        var item: CFTypeRef?
        (status, item) = backend.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw .keychain(status) }
        guard var data = item as? Data else { throw .corrupted }
        item = nil
        defer { Self.wipe(&data) }
        let limit = max(1, maxEncodedBytes)
        guard data.count <= limit else { throw .tooLarge(data.count) }
        do { return try JSONDecoder().decode(Value.self, from: data) } catch { throw .corrupted }
    }

    public func save(_ value: Value) throws(Failure) {
        try validateIdentifiers()
        var data: Data
        do { data = try JSONEncoder().encode(value) } catch { throw .corrupted }
        defer { Self.wipe(&data) }
        let limit = max(1, maxEncodedBytes)
        guard data.count <= limit else { throw .tooLarge(data.count) }
        let status: OSStatus
        do {
            let query = baseQuery
            let update: [CFString: Any] = [
                kSecValueData: data,
                kSecAttrAccessible: accessibility.secAttr,
            ]
            var opStatus = backend.update(query, attributes: update)
            if opStatus == errSecItemNotFound {
                var attributes = query
                attributes[kSecValueData] = data
                attributes[kSecAttrAccessible] = accessibility.secAttr
                opStatus = backend.add(attributes)
                if opStatus == errSecDuplicateItem {
                    opStatus = backend.update(query, attributes: update)
                }
            }
            status = opStatus
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// Idempotent.
    public func delete() throws(Failure) {
        try validateIdentifiers()
        let status = backend.delete(baseQuery)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private func validateIdentifiers() throws(Failure) {
        guard !service.isEmpty, !account.isEmpty,
              !service.utf8.contains(0), !account.utf8.contains(0) else {
            throw .invalidIdentifier
        }
        if let accessGroup {
            guard !accessGroup.isEmpty, !accessGroup.utf8.contains(0) else {
                throw .invalidIdentifier
            }
        }
    }

    /// Best-effort zeroing of Swift-owned `Data` storage.
    ///
    /// Security.framework returns an immutable `CFData` on `load()`, so wiping is best-effort
    /// on Swift-owned buffers.
    private static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress, ptr.count > 0 else { return }
            #if canImport(Darwin)
            _ = memset_s(base, ptr.count, 0, ptr.count)
            #else
            for i in 0..<ptr.count { ptr[i] = 0 }
            #endif
        }
    }

    private var baseQuery: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }
}
