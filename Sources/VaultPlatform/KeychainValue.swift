import Foundation
import Security
import VaultCore

/// One Codable value kept in the data-protection Keychain: for small secrets the app needs without a
/// biometric prompt, such as sync pairing keys and browser association keys.
///
/// Accessible `AfterFirstUnlockThisDeviceOnly`: readable while the device stays unlocked once since boot,
/// never synced to iCloud and never included in backups.
public struct KeychainValue<Value: Codable>: Sendable {
    public enum Failure: Error, Equatable {
        case keychain(OSStatus)
        case corrupted
    }

    public var service: String
    public var account: String
    public var accessGroup: String?

    public init(service: String, account: String, accessGroup: String? = nil) {
        self.service = service; self.account = account; self.accessGroup = accessGroup
    }

    /// Nil when nothing is stored.
    public func load() throws(Failure) -> Value? {
        var data: Data?
        let status: OSStatus = autoreleasepool {
            var query = baseQuery
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let loaded = item as? Data {
                data = loaded
            }
            item = nil
            return status
        }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, var bytes = data else { throw .keychain(status) }
        data = nil
        defer { SecureMemory.zeroize(&bytes) }
        do { return try JSONDecoder().decode(Value.self, from: bytes) } catch { throw .corrupted }
    }

    public func save(_ value: Value) throws(Failure) {
        var data: Data
        do { data = try JSONEncoder().encode(value) } catch { throw .corrupted }
        defer { SecureMemory.zeroize(&data) }
        let status: OSStatus = autoreleasepool {
            let update = [kSecValueData: data] as CFDictionary
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, update)
            if updateStatus == errSecItemNotFound {
                var attributes = baseQuery
                attributes[kSecValueData] = data
                attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                return SecItemAdd(attributes as CFDictionary, nil)
            }
            return updateStatus
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// Idempotent.
    public func delete() throws(Failure) {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private var baseQuery: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }
}
