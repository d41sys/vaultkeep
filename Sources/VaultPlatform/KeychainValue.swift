import Foundation
import Security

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
        var query = baseQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw .keychain(status) }
        do { return try JSONDecoder().decode(Value.self, from: data) } catch { throw .corrupted }
    }

    public func save(_ value: Value) throws(Failure) {
        let data: Data
        do { data = try JSONEncoder().encode(value) } catch { throw .corrupted }
        let update = [kSecValueData: data] as CFDictionary
        var status = SecItemUpdate(baseQuery as CFDictionary, update)
        if status == errSecItemNotFound {
            var attributes = baseQuery
            attributes[kSecValueData] = data
            attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw .keychain(status) }
    }

    /// False when the build is not signed for the data-protection Keychain. Reading does not tell: it reports that
    /// nothing is stored. This asks with a write that leaves a stored value as it is.
    public var canStore: Bool {
        let update = [kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary
        return SecItemUpdate(baseQuery as CFDictionary, update) != errSecMissingEntitlement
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
