import Foundation
import Security
import VaultCore

public enum DuressStoreError: Error, Equatable, Sendable {
    case missingEntitlement
    case corrupted
    case keychain(OSStatus)
}

/// Stores a vault's optional `DuressConfig` exclusively in the data-protection Keychain with
/// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Never synced to iCloud, never included in
/// backups, and never written to disk.
public struct DuressStore: Sendable {
    public var service: String
    public var accessGroup: String?

    public init(service: String = "app.vaultkeep.duress-policy", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    /// True only when the current process holds a data-protection Keychain entitlement.
    public static var isSupported: Bool {
        BiometricKeyStore.hasKeychainEntitlement
    }

    /// Returns whether a duress policy exists for `vaultID` without reading its payload.
    public func hasConfig(for vaultID: UUID) -> Bool {
        guard Self.isSupported else { return false }
        let status = SecItemCopyMatching(baseQuery(vaultID) as CFDictionary, nil)
        return status == errSecSuccess
    }

    /// Loads the duress policy for `vaultID`, or `nil` if unsupported or absent.
    public func load(for vaultID: UUID) throws(DuressStoreError) -> DuressConfig? {
        guard Self.isSupported else { return nil }
        var query = baseQuery(vaultID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, var data = item as? Data else {
            throw status == errSecMissingEntitlement ? .missingEntitlement : .keychain(status)
        }
        defer { Self.zeroize(&data) }
        do {
            let config = try JSONDecoder().decode(DuressConfig.self, from: data)
            guard config.vaultID == vaultID else { throw DuressStoreError.corrupted }
            return config
        } catch let error as DuressStoreError {
            throw error
        } catch {
            throw .corrupted
        }
    }

    /// Saves or replaces `config` in the Keychain under `WhenUnlockedThisDeviceOnly`.
    public func save(_ config: DuressConfig) throws(DuressStoreError) {
        guard Self.isSupported else { throw .missingEntitlement }
        var data: Data
        do {
            data = try JSONEncoder().encode(config)
        } catch {
            throw .corrupted
        }
        defer { Self.zeroize(&data) }

        let query = baseQuery(config.vaultID)
        let update: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel: "VaultKeep duress policy",
        ]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData] = data
            attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            attributes[kSecAttrLabel] = "VaultKeep duress policy"
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw status == errSecMissingEntitlement ? .missingEntitlement : .keychain(status)
        }
    }

    /// Deletes the duress policy for `vaultID` (idempotent).
    public func delete(for vaultID: UUID) throws(DuressStoreError) {
        guard Self.isSupported else { return }
        let status = SecItemDelete(baseQuery(vaultID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw status == errSecMissingEntitlement ? .missingEntitlement : .keychain(status)
        }
    }

    private func baseQuery(_ vaultID: UUID) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrAccount: vaultID.uuidString,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }

    private static func zeroize(_ data: inout Data) {
        data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
            if let base = buf.baseAddress {
                _ = memset_s(base, buf.count, 0, buf.count)
            }
        }
    }
}
