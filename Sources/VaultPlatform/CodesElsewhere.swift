import Foundation

extension UserDefaults {
    /// Logins that Password Check does not list for two-factor sign-in: the user keeps their codes elsewhere.
    public var codesElsewhere: Set<UUID> {
        get { Set((stringArray(forKey: "VaultKeepCodesElsewhere") ?? []).compactMap(UUID.init)) }
        set { set(newValue.map(\.uuidString).sorted(), forKey: "VaultKeepCodesElsewhere") }
    }
}
