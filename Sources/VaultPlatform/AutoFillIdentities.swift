import AuthenticationServices
import Foundation
import VaultCore

/// Publishes the vault's logins to the system AutoFill identity store, so QuickType and the password menu can
/// offer them before the extension is unlocked. Identities carry only host, username and record id; secrets
/// stay in the vault.
public enum AutoFillIdentities {
    /// One entry the identity store will hold. `recordIdentifier` is the credential's UUID string.
    public struct Entry: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case password
            case oneTimeCode
            case passkey(credentialID: Data, userHandle: Data)
        }
        public var kind: Kind
        /// Registrable host as normalised by `URLMatcher.site` (lowercased, no `www.`), or RP ID for passkeys.
        public var host: String
        /// Username for passwords/passkeys; for one-time codes, the username or else the title.
        public var label: String
        public var recordIdentifier: String
        public var rank: Int
    }

    /// One password entry per distinct (host, username) of each live credential with a password, one
    /// one-time-code entry per host of each credential whose TOTP secret parses, and one passkey entry
    /// for each credential with a passkey (independent of saved web URLs). Favourites rank above the rest.
    public static func entries(for credentials: [Credential]) -> [Entry] {
        var result: [Entry] = []
        var seen = Set<Entry>()
        for c in credentials where !c.deleted.value {
            let hosts = c.urls.value.compactMap { URLMatcher.site($0)?.host }
            let rank = c.favorite.value ? 1 : 0
            let id = c.id.uuidString
            func add(_ entry: Entry) { if seen.insert(entry).inserted { result.append(entry) } }
            for host in hosts {
                if !c.password.value.isEmpty {
                    add(Entry(kind: .password, host: host, label: c.username.value, recordIdentifier: id, rank: rank))
                }
                if TOTP(c.totpSecret.value) != nil {
                    let label = c.username.value.isEmpty ? c.title.value : c.username.value
                    add(Entry(kind: .oneTimeCode, host: host, label: label, recordIdentifier: id, rank: rank))
                }
            }
            if let passkey = c.passkey.value {
                let label = passkey.userName.isEmpty ? c.username.value : passkey.userName
                add(Entry(kind: .passkey(credentialID: passkey.credentialID, userHandle: passkey.userHandle),
                          host: passkey.relyingPartyID, label: label, recordIdentifier: id, rank: rank))
            }
        }
        return result
    }

    public static func identity(_ entry: Entry) -> any ASCredentialIdentity {
        switch entry.kind {
        case .password:
            let service = ASCredentialServiceIdentifier(identifier: entry.host, type: .domain)
            let identity = ASPasswordCredentialIdentity(serviceIdentifier: service, user: entry.label,
                                                        recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        case .oneTimeCode:
            let service = ASCredentialServiceIdentifier(identifier: entry.host, type: .domain)
            let identity = ASOneTimeCodeCredentialIdentity(serviceIdentifier: service, label: entry.label,
                                                           recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        case let .passkey(credentialID, userHandle):
            let identity = ASPasskeyCredentialIdentity(relyingPartyIdentifier: entry.host,
                                                       userName: entry.label,
                                                       credentialID: credentialID,
                                                       userHandle: userHandle,
                                                       recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        }
    }

    /// Replaces every identity in the store with the vault's current ones. Does nothing (and returns false)
    /// when the user has not enabled this app as an AutoFill provider.
    @discardableResult
    public static func rebuild(from credentials: [Credential]) async throws -> Bool {
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return false }
        try await store.replaceCredentialIdentities(entries(for: credentials).map(identity))
        return true
    }

    /// Removes every identity, e.g. after the vault is deleted.
    public static func removeAll() async throws {
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return }
        try await store.removeAllCredentialIdentities()
    }
}
