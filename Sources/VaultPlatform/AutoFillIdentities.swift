import AuthenticationServices
import VaultCore

/// Publishes the vault's logins to the system AutoFill identity store, so QuickType and the password menu can
/// offer them before the extension is unlocked. Identities carry only host, username and record id; secrets
/// stay in the vault.
public enum AutoFillIdentities {
    /// One entry the identity store will hold. `recordIdentifier` is the credential's UUID string.
    public struct Entry: Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case password, oneTimeCode }
        public var kind: Kind
        /// Registrable host as normalised by `URLMatcher.site` (lowercased, no `www.`).
        public var host: String
        /// Username for passwords; for one-time codes, the username or else the title.
        public var label: String
        public var recordIdentifier: String
        public var rank: Int
    }

    /// One password entry per distinct (host, username) of each live credential with a password (excluding
    /// entries suppressed in `registry` whose password has not been updated since suppression), and one
    /// one-time-code entry per host of each credential whose TOTP secret parses. Credentials without a
    /// parseable URL produce nothing. Favourites rank above the rest.
    public static func entries(
        for credentials: [Credential],
        suppressing registry: UnusedCredentialRegistry = UnusedCredentialRegistry()
    ) -> [Entry] {
        var result: [Entry] = []
        var seen = Set<Entry>()
        for c in credentials where !c.deleted.value {
            let hosts = c.urls.value.compactMap { URLMatcher.site($0)?.host }
            let rank = c.favorite.value ? 1 : 0
            let id = c.id.uuidString
            let passwordModifiedAt = c.password.stamp.date
            func add(_ entry: Entry) { if seen.insert(entry).inserted { result.append(entry) } }
            for host in hosts {
                if !c.password.value.isEmpty,
                   !registry.isSuppressed(domain: host, username: c.username.value,
                                          passwordModifiedAt: passwordModifiedAt) {
                    add(Entry(kind: .password, host: host, label: c.username.value, recordIdentifier: id, rank: rank))
                }
                if TOTP(c.totpSecret.value) != nil {
                    let label = c.username.value.isEmpty ? c.title.value : c.username.value
                    add(Entry(kind: .oneTimeCode, host: host, label: label, recordIdentifier: id, rank: rank))
                }
            }
        }
        return result
    }

    public static func identity(_ entry: Entry) -> any ASCredentialIdentity {
        let service = ASCredentialServiceIdentifier(identifier: entry.host, type: .domain)
        switch entry.kind {
        case .password:
            let identity = ASPasswordCredentialIdentity(serviceIdentifier: service, user: entry.label,
                                                        recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        case .oneTimeCode:
            let identity = ASOneTimeCodeCredentialIdentity(serviceIdentifier: service, label: entry.label,
                                                           recordIdentifier: entry.recordIdentifier)
            identity.rank = entry.rank
            return identity
        }
    }

    /// Replaces every identity in the store with the vault's current ones, skipping suppressed password identities.
    /// Does nothing (and returns false) when the user has not enabled this app as an AutoFill provider.
    @discardableResult
    public static func rebuild(
        from credentials: [Credential],
        unusedStore: UnusedCredentialStore = .shared
    ) async throws -> Bool {
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return false }
        let registry = await unusedStore.pruneAutoRestored(for: credentials)
        try await store.replaceCredentialIdentities(entries(for: credentials, suppressing: registry).map(identity))
        return true
    }

    /// Incrementally removes matching `.password` identities for `(domain, userName)` from the system store
    /// without affecting `.oneTimeCode` identities or unlocking the vault. Returns `true` if any identities were removed.
    @discardableResult
    public static func removePasswordIdentities(forDomain domain: String, userName: String) async throws -> Bool {
        guard let key = UnusedCredentialKey(domain: domain, username: userName) else { return false }
        let store = ASCredentialIdentityStore.shared
        let state = await store.state()
        guard state.isEnabled, state.supportsIncrementalUpdates else { return false }

        let rawTrimmed = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        var serviceDomains = [key.domain]
        if !rawTrimmed.isEmpty && rawTrimmed != key.domain {
            serviceDomains.append(rawTrimmed)
        }

        struct IdentityDedupKey: Hashable {
            let service: String
            let user: String
            let recordIdentifier: String?
        }

        var matching: [any ASCredentialIdentity] = []
        var seen = Set<IdentityDedupKey>()
        for serviceDomain in serviceDomains {
            let service = ASCredentialServiceIdentifier(identifier: serviceDomain, type: .domain)
            let identities = await store.credentialIdentities(forService: service,
                                                              credentialIdentityTypes: .password)
            for item in identities {
                guard let passwordIdentity = item as? ASPasswordCredentialIdentity else { continue }
                let candidateUser = passwordIdentity.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard candidateUser == key.username else { continue }
                let dedupKey = IdentityDedupKey(service: passwordIdentity.serviceIdentifier.identifier,
                                                user: passwordIdentity.user,
                                                recordIdentifier: passwordIdentity.recordIdentifier)
                if seen.insert(dedupKey).inserted {
                    matching.append(passwordIdentity)
                }
            }
        }
        guard !matching.isEmpty else { return false }
        try await store.removeCredentialIdentities(matching)
        return true
    }

    /// Removes every identity, e.g. after the vault is deleted.
    public static func removeAll(unusedStore: UnusedCredentialStore = .shared) async throws {
        await unusedStore.clear()
        let store = ASCredentialIdentityStore.shared
        guard await store.state().isEnabled else { return }
        try await store.removeAllCredentialIdentities()
    }
}
