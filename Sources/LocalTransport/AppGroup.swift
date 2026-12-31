import Foundation
#if os(macOS)
import Security
#endif

/// The app group whose folder a program shares with the app of its own kind. A signed build has one, named after the
/// team that signed it; a source build has none and keeps to Application Support.
public enum AppGroup {
    /// This process's group, or nil. `bundleName` is the one its bundle names (`VaultKeepAppGroup`); the browser host
    /// and the `vaultkeep` command name none and have only their signature.
    public static func current(bundleName: String? = nil) -> String? {
        #if os(macOS)
        // macOS hands out a group's folder to anyone, so the signature is what counts.
        let signed = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "com.apple.security.application-groups" as CFString, nil) as? [String]
        } ?? []
        return choose(signed: signed, named: bundleName)
        #else
        // iOS does not let a program read its own signature, and enforces it.
        return choose(signed: nil, named: bundleName)
        #endif
    }

    /// - Parameter signed: the groups the signature grants; nil where it cannot be read.
    static func choose(signed: [String]?, named: String?) -> String? {
        // With an empty team identifier a build is left with a name that starts at the dot.
        func isGroup(_ name: String) -> Bool { !name.isEmpty && !name.hasPrefix(".") }
        let named = named.flatMap { isGroup($0) ? $0 : nil }
        guard let signed else { return named }
        if let named, signed.contains(named) { return named }
        return signed.first(where: isGroup)
    }
}
